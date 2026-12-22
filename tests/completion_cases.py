"""Real terminal completion, including two scans deliberately returned in reverse order."""
import contextlib
import os
import select
import signal
import socket
from contract import CASES,Server,stream
from instruction_cases import put
from resource_cases import skill
from terminal_cases import READY,terminal
from paste_cases import paste,sent


@contextlib.contextmanager
def replay_completion(case,*args,script,pass_fds=()):
    # Seeing a redraw or a worker retire does not imply that typeahead has been drained.
    original=case.env
    done,w=socket.socketpair()
    with done,w:
        done.settimeout(4);case.env=dict(original,RHO_TEST_COMPLETION_DRAIN_FD=str(w.fileno()))
        try:
            with terminal(case,*args,script=script,pass_fds=(*pass_fds,w.fileno())) as t:
                w.close();t.drained=done;yield t
        finally:case.env=original


def displayed(screen,marker):
    screen.until(READY+marker)
    if hasattr(screen,'drained'):assert screen.drained.recv(1)==b'.'


class CompletionCases:
    def test_pty_completion_slash_and_history_keys_never_submit_the_picker(self):
        home=self.resource_home();put(home/'prompts'/'public.md','chosen $1');skill(home/'skills'/'probe','instructions')
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]]*3)) as t:
            t.until(READY);t.send(b'first\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'/he\t');t.until(b'[1/1] /help');t.send(b'\x10');displayed(t,b'first');t.send(b'\x0e');t.until(READY+b'/he')
            t.send(b'\t');t.until(b'[1/1] /help');t.send(b'\x1b');displayed(t,b'/he')
            t.send(b'\x15/pu\t');t.until(b'[1/1] /public');t.send(b'\r');displayed(t,b'/public ')
            # Ctrl+U immediately following the expired Escape may be a split key, even
            # when it cleared the draft before completing another command.
            t.send(b'arg\r');t.until(b'Ctrl+Y to confirm: send expanded template');t.until(b'\x1b[?25h')
            self.assertEqual(t.data.count(b'[working'),1);t.send(b'\x19');t.until('done:月'.encode());t.until(READY)
            t.send(b'/pro\t');t.until(b'[1/1] /skill:probe');t.send(b'\t');displayed(t,b'/skill:probe ')
            t.send(b'go\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        texts=sent(t);self.assertEqual(texts[:2],['first','chosen arg']);self.assertEqual(len(texts),3)
        self.assertIn('instructions',texts[-1]);self.assertTrue(texts[-1].endswith('go'))
        self.assertNotIn(b'Ctrl+P/N history',t.data)

    def test_pty_completion_rejects_a_builtin_that_would_submit_its_suffix_as_a_prompt(self):
        with replay_completion(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'/ne private-id\x01'+b'\x1b[C'*3+b'\t');t.until(b'No completions')
            displayed(t,b'/ne\x1b7 private-id');t.send(b'\x03');t.until(READY)
            t.send(b'/tre id\x01'+b'\x1b[C'*4+b'\t');t.until(b'[1/2] /tree')
            t.send(b'\t');displayed(t,b'/tree\x1b7 id');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_completion_empty_menu_does_not_turn_confirmation_into_submission(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/ne private-id\x01'+b'\x1b[C'*3+b'\t'+paste('X')+b'\r\r')
            t.until(b'No completions');t.until(READY)
            while t.read(.05):pass
            self.assertNotIn(b'[working',t.data);self.assertIn(b'/neX\x1b7 private-id',t.data)
            t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_completion_escape_does_not_eat_the_next_fresh_enter(self):
        for escape,enter in ((b'\x1b[27u',b'\r'),(b'\x1b',b'\x1b[13u'),(b'\x1b',b'\x1b[27;1;13~')):
            done,w=socket.socketpair();self.env['RHO_TEST_COMPLETION_DRAIN_FD']=str(w.fileno())
            with done,w,terminal(self,'--no-session',script={},pass_fds=(w.fileno(),)) as t:
                done.settimeout(2);w.close();t.until(READY);t.send(b'/quit\t');t.until(b'[1/1] /quit');t.send(escape)
                t.until(READY+b'/quit');self.assertEqual(done.recv(1),b'.');t.send(enter);self.assertEqual(t.proc.wait(1.5),0)
            self.assertFalse(sent(t))

    def test_pty_completion_split_alt_enter_after_escape_timeout_is_not_a_submit(self):
        done,w=socket.socketpair();self.env['RHO_TEST_COMPLETION_DRAIN_FD']=str(w.fileno())
        with done,w,terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(w.fileno(),)) as t:
            done.settimeout(2);w.close();t.until(READY);t.send(b'/qu\t');t.until(b'[1/1] /quit');t.send(b'\x1b')
            t.until(READY+b'/qu');self.assertEqual(done.recv(1),b'.');t.send(b'\r')
            while t.read(.1):pass
            t.send(b'\x03\x04')
        self.assertEqual(len(sent(t)),0);self.assertNotIn(b'[working',t.data)

    def test_pty_completion_late_printable_at_menu_exit_cannot_silently_change_a_command(self):
        for tail in (b'[98u',b'[27;3;98~'):
            with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree private-id\x01'+b'\x1b[C'*5+b'\t');t.until(b'[1/2] /tree')
                t.send(b'\x1b');displayed(t,b'/tree');t.send(tail+b'\x1b[98u\r')
                t.until(b'Ctrl+Y to confirm: send original text');t.until(b'/treeb');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_completion_late_modified_delete_cannot_send_a_private_branch_id(self):
        for tail in (b'[3;2~',b'[3;6~'):
            for release,intent,draft in ((b'',b'built-in command',b'/tree private-id'),
                                         (b'\x1b[3;1:3~',b'send original text',b'/treeprivate-id')):
                with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(READY);t.send(b'/tree private-id\x01'+b'\x1b[C'*5+b'\t');t.until(b'[1/2] /tree')
                    t.send(b'\x1b');displayed(t,b'/tree');t.send(tail+release+b'\x1b[3~\r')
                    t.until(b'Ctrl+Y to confirm: '+intent);t.until(draft);t.until(b'\x1b[?25h');t.send(b'\x03\x04')
                self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_completion_late_modified_enter_cannot_repeat_as_a_summary_request(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        for tail in (b'\n',b'[10u',b'[13;2u',b'[27;2;13~',b'[57414;6u'):
            with replay_completion(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
                t.until(READY);t.send(b'/compact\t');t.until(b'[1/1] /compact');t.send(b'\x1b');displayed(t,b'/compact')
                t.send(tail+b'\r');t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_completion_pending_picker_navigation_cannot_resubmit_history(self):
        put(self.wd/'alpha','a');put(self.wd/'beta','b')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(b'previous\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'\t\x1b[A\r');t.until(READY)
            while t.read(.1):pass
            t.send(b'\x03\x04')
        self.assertEqual(sent(t),['previous'])

    def test_pty_completion_edit_dismisses_menu_without_sending_a_buffered_enter(self):
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/he\t');t.until(b'[1/1] /help');t.send(b'Z\r');displayed(t,b'/heZ')
            self.assertNotIn(b'[working',t.data);t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['/heZ'])

    def test_pty_completion_overflow_then_edit_cannot_send_the_remaining_prefix(self):
        put(self.wd/'alpha','a');put(self.wd/'alpine','b');prefix=b'private-id ./al '
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(prefix+paste('x'*(8*1024*1024-len(prefix))));t.until(b' chars]',12)
            t.send(b'\x1b[D\x1b[D\t');t.until(b'[1/2] ./alpha');t.send(b'\t\x0b\r')
            t.until(b'edit rejected, draft kept');t.until(READY+b'private-id ./al')
            while t.read(.1):pass
            t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_completion_builtin_suffix_respects_the_command_whitespace_policy(self):
        with replay_completion(self,'--no-session',script={}) as t:
            t.until(READY);t.send('/exp　report'.encode()+b'\x01'+b'\x1b[C'*4+b'\t');t.until(b'[1/1] /export')
            t.send(b'\t');displayed(t,b'/export\x1b7'+'　report'.encode());t.send(b'\x03');t.until(READY)
            t.send('/tre　id'.encode()+b'\x01'+b'\x1b[C'*4+b'\t');t.until(b'No completions');t.until(READY);t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_completion_keeps_buffered_edits_and_paste_but_not_a_submit(self):
        put(self.resource_home()/'prompts'/'public.md','chosen $1')
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY)
            for suffix in (b'arg',paste('arg')):
                t.send(b'/pu\t');t.until(b'[1/1] /public');t.send(b'\t'+suffix+b'\r')
                displayed(t,b'/public arg');t.send(b'\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'\x04')
        self.assertEqual(sent(t),['chosen arg']*2)

    def test_pty_completion_directory_trigger_is_not_reinterpreted_as_a_second_search(self):
        put(self.wd/'@scope'/'real','a');put(self.wd/'scope'/'wrong','b')
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'@@sc\t');displayed(t,b'./@scope/');t.send(b'\t');displayed(t,b'./@scope/real')
            t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['./@scope/real'])

    def test_pty_completion_shutdown_does_not_wait_forever_for_unresponsive_io(self):
        put(self.wd/'alpha','body')
        for stop in ('quit','term'):
            a,b=socket.socketpair();self.env['RHO_TEST_COMPLETION_1_FD']=str(b.fileno());code=1 if stop=='quit' else 143
            with self.subTest(stop=stop),a,b,terminal(self,'--no-session',script={},pass_fds=(b.fileno(),),status=code,error=b'CompletionShutdownTimeout') as t:
                a.settimeout(4);b.close();t.until(READY);t.send(b'./al\t');self.assertEqual(a.recv(1),b'!')
                if stop=='quit':t.send(b'\x03/quit\r')
                else:t.proc.send_signal(signal.SIGTERM)
                self.assertEqual(t.proc.wait(1.5),code)

    def test_pty_completion_timeout_diagnostic_cannot_block_shutdown_on_full_stderr(self):
        put(self.wd/'alpha','body');read,write=os.pipe()
        try:
            os.set_blocking(write,False)
            with self.assertRaises(BlockingIOError):
                while True:os.write(write,b'!'*512)
            os.set_blocking(write,True)
            for stop in ('quit','term'):
                a,b=socket.socketpair();self.env['RHO_TEST_COMPLETION_1_FD']=str(b.fileno());code=1 if stop=='quit' else 143
                with self.subTest(stop=stop),a,b,terminal(self,'--no-session',script={},pass_fds=(b.fileno(),),status=code,stderr_fd=write) as t:
                    a.settimeout(4);b.close();t.until(READY);t.send(b'./al\t');self.assertEqual(a.recv(1),b'!')
                    if stop=='quit':t.send(b'\x03/quit\r')
                    else:t.proc.send_signal(signal.SIGTERM)
                    self.assertEqual(t.proc.wait(1.5),code);self.assertTrue(os.get_blocking(write))
        finally:os.close(read);os.close(write)

    def test_pty_completion_paths_only_insert_text_and_quote_one_directory_at_a_time(self):
        put(self.wd/'two words'/'file.txt','do not read');put(self.wd/'two.txt','hidden body')
        put(self.wd/'sub'/'月，星.md','secret');put(self.wd/'!example','not a command')
        with Server([stream([dict(content='done')])]*3) as peer,terminal(self,'--no-session','--no-tools','--base-url',peer.url,'--model','m') as t:
            def submit():
                # Production has no drain FD. Only on this tool-free fake peer, repeat the bare
                # key (never the text) until accepted; acceptance clears the draft synchronously.
                count=len(peer.requests);peer.entered.clear()
                for _ in range(30):
                    t.send(b'\r')
                    if peer.entered.wait(.1):break
                else:self.fail('loopback prompt never started')
                t.until(b'done');t.until(READY);self.assertEqual(len(peer.requests),count+1)
            t.until(READY);t.send(b'look ./tw\t');t.until(b'[1/2] "./two words/"');t.send(b'\x1b[B');t.until(b'[2/2] ./two.txt')
            t.send(b'\x1b[A');t.until(b'[1/2] "./two words/"');t.send(b'\t');displayed(t,b'look "./two words/\x1b7"\x1b8')
            t.send(b'fi\t');displayed(t,b'look "./two words/file.txt"');self.assertFalse(peer.requests)
            submit()
            t.send('阅读，@sub/月\t'.encode());displayed(t,'阅读，"sub/月，星.md" '.encode());submit()
            t.send(b'@!ex\t');displayed(t,b'./!example ');submit();t.send(b'\x04')
        self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in peer.requests],['look "./two words/file.txt"','阅读，"sub/月，星.md" ','./!example '])
        self.assertFalse(any('do not read' in str(r) or 'hidden body' in str(r) for r in peer.requests))

    def test_pty_completion_movement_closes_an_open_menu_and_undo_is_one_edit(self):
        put(self.wd/'alpha','a');put(self.wd/'alpine','b')
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(b'./al\t');t.until(b'[1/2] ./alpha')
            t.send(b'\x1b[D');displayed(t,b'./a\x1b7l\x1b8');t.send(b'\x1b[C!\r');t.until('done:月'.encode());t.until(READY)
            t.send(paste('P'*1100)+b' ./alph\t');displayed(t,b'[paste #1 1100 chars] ./alpha')
            t.send(b'\x1f!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['./al!','P'*1100+' ./alph!'])

    def test_pty_completion_old_reply_cannot_replace_a_new_menu_after_cursor_round_trip(self):
        put(self.wd/'alpha','body')
        old,a=socket.socketpair();new,b=socket.socketpair()
        self.env.update(RHO_TEST_COMPLETION_1_FD=str(a.fileno()),RHO_TEST_COMPLETION_2_FD=str(b.fileno()))
        with old,a,new,b,replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(a.fileno(),b.fileno())) as t:
            old.settimeout(4);new.settimeout(4);a.close();b.close();t.until(READY)
            t.send(b'./al\t');self.assertEqual(old.recv(1),b'!');put(self.wd/'alpine','second')
            t.send(b'\x1b[D\x1b[C!\x7f\t');self.assertEqual(new.recv(1),b'!');self.assertEqual(t.drained.recv(1),b'.')
            new.sendall(b'+');self.assertEqual(new.recv(1),b'.');t.until(b'[1/2] ./alpha')
            old.sendall(b'+');self.assertEqual(old.recv(1),b'.');t.send(b'\x1b[B');t.until(b'[2/2] ./alpine')
            t.send(b'\r');displayed(t,b'./alpine');t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['./alpine'])

    def test_pty_completion_pending_tab_does_not_consume_a_paste_or_a_prompt(self):
        put(self.wd/'alpha','example')
        for key,expected in ((b'!\x7f', './al'),(b'\x1b[D\x1b[C','./al'),(b'\r','./al'),(paste('xyz'),'./alxyz')):
            a,b=socket.socketpair();done,w=socket.socketpair()
            self.env.update(RHO_TEST_COMPLETION_1_FD=str(b.fileno()),RHO_TEST_COMPLETION_DRAIN_FD=str(w.fileno()))
            with a,b,done,w,terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(b.fileno(),w.fileno())) as t:
                a.settimeout(4);done.settimeout(4);b.close();w.close();t.until(READY);t.send(b'./al\t');self.assertEqual(a.recv(1),b'!')
                while t.read(.02):pass
                t.send(key);self.assertEqual(done.recv(1),b'.');t.until(READY+expected.encode());a.sendall(b'+');self.assertEqual(a.recv(1),b'.')
                t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),[expected+'!'])

    def test_pty_completion_stays_pending_until_a_split_key_or_paste_is_classified(self):
        put(self.wd/'alpha','body')
        for start,end,expected in ((b'\x1b[',b'D','./a!l'),(b'\x1b[200~xyz',b'\x1b[201~','./alxyz!')):
            a,b=socket.socketpair();done,w=socket.socketpair()
            self.env.update(RHO_TEST_COMPLETION_1_FD=str(b.fileno()),RHO_TEST_COMPLETION_DRAIN_FD=str(w.fileno()))
            with a,b,done,w,terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(b.fileno(),w.fileno())) as t:
                a.settimeout(4);done.settimeout(4);b.close();w.close();t.until(READY);t.send(b'./al\t'+start);self.assertEqual(a.recv(1),b'!')
                a.sendall(b'+');self.assertFalse(select.select([a],[],[],.08)[0]);t.send(end)
                self.assertEqual(a.recv(1),b'.');self.assertEqual(done.recv(1),b'.')
                t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),[expected]);self.assertNotIn(b'alpha',t.data)

    def test_pty_completion_disappears_on_interrupt_and_reloads_command_names(self):
        home=self.resource_home();old=put(home/'prompts'/'sample.md','before')
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/sam\t');t.until(b'[1/1] /sample');t.send(b'\x03');t.until(READY)
            old.unlink();put(home/'prompts'/'sample-new.md','after');t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(READY)
            t.send(b'/sam\t');t.until(b'[1/1] /sample-new');t.send(b'\r\r');displayed(t,b'/sample-new ')
            self.assertNotIn(b'[working',t.data);t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['after'])

    def test_pty_completion_rejects_escapes_links_devices_and_unsafe_names(self):
        home=self.resource_home();put(self.wd/'outside'/'hidden','fixture');(self.wd/'link').symlink_to('outside')
        os.mkfifo(self.wd/'fifo');secret=put(home/'auth.json','{}');os.link(secret,self.wd/'hard-alias')
        put(self.wd/'bad\x1b]52;danger\x07','ignored');put(self.wd/'nested'/'normal','normal')
        with replay_completion(self,'--no-session',script={}) as t:
            t.until(READY)
            for prefix in ('../','link/','.git/'):
                t.send(prefix.encode()+b'\t');t.until(b'Completion unavailable');displayed(t,prefix.encode());t.send(b'\x03');t.until(READY)
            for prefix in ('bad','lin','no-such','hard','fif','/tree hid'):
                t.send(prefix.encode()+b'\t');t.until(b'No completions');displayed(t,prefix.encode());t.send(b'\x03');t.until(READY)
            t.send(b'\x04')
        self.assertFalse(sent(t));self.assertNotIn(b'danger',t.data);self.assertNotIn(b'hard-alias',t.data)

    def test_pty_completion_directory_cap_never_auto_selects_a_truncated_list(self):
        for i in range(257):put(self.wd/f'name-{i:03d}','')
        with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'name-\t');t.until(b'Too many completions');displayed(t,b'name-')
            t.send(b'256\t');displayed(t,b'name-256');t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['name-256'])

    def test_pty_completion_directory_scan_limit_is_not_a_prefix_error(self):
        for i in range(4097):(self.wd/f'scan-{i}').touch()
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'scan-4096\t');t.until(b'Directory too large');t.until(READY);t.send(b'\x03\x04')
        self.assertNotIn(b'longer prefix',t.data);self.assertFalse(sent(t))

    def test_pty_completion_status_and_tab_inside_a_paste_or_dumb_terminal_remain_inert(self):
        for term in ('dumb','xterm-256color'):
            with terminal(self,'--no-session',term=term,script=dict(responses=[CASES['read'][1]])) as t:
                t.until(b'> ');t.send((b'unchanged\t' if term=='dumb' else paste('literal\ttext'))+b'\r')
                t.until('done:月'.encode());t.until(b'> ');t.send(b'\x04')
            self.assertEqual(sent(t),['unchanged' if term=='dumb' else 'literal\ttext'])
