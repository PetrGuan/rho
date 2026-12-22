"""Real terminal completion, including two scans deliberately returned in reverse order."""
import os
import select
import socket
from contract import CASES,Server,stream
from instruction_cases import put
from resource_cases import skill
from terminal_cases import READY,terminal
from paste_cases import paste,sent


def displayed(screen,marker):
    screen.until(READY+marker)
    while screen.read(.03):pass


class CompletionCases:
    def test_pty_completion_slash_and_history_keys_never_submit_the_picker(self):
        home=self.resource_home();put(home/'prompts'/'public.md','chosen $1');skill(home/'skills'/'probe','instructions')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*3)) as t:
            t.until(READY);t.send(b'first\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'/he\t');t.until(b'[1/1] /help');t.send(b'\x10');t.until(READY+b'first');t.send(b'\x0e');t.until(READY+b'/he')
            t.send(b'\t');t.until(b'[1/1] /help');t.send(b'\x1b');t.until(READY+b'/he')
            t.send(b'\x15/pu\t');t.until(b'[1/1] /public');t.send(b'\r');displayed(t,b'/public ')
            t.send(b'arg\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'/pro\t');t.until(b'[1/1] /skill:probe');t.send(b'\t');displayed(t,b'/skill:probe ')
            t.send(b'go\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        texts=sent(t);self.assertEqual(texts[:2],['first','chosen arg']);self.assertEqual(len(texts),3)
        self.assertIn('instructions',texts[-1]);self.assertTrue(texts[-1].endswith('go'))
        self.assertNotIn(b'Ctrl+P/N history',t.data)

    def test_pty_completion_paths_only_insert_text_and_quote_one_directory_at_a_time(self):
        put(self.wd/'two words'/'file.txt','do not read');put(self.wd/'two.txt','hidden body')
        put(self.wd/'sub'/'月，星.md','secret');put(self.wd/'!example','not a command')
        with Server([stream([dict(content='done')])]*3) as peer,terminal(self,'--no-session','--base-url',peer.url,'--model','m') as t:
            t.until(READY);t.send(b'look ./tw\t');t.until(b'[1/2] "./two words/"');t.send(b'\x1b[B');t.until(b'[2/2] ./two.txt')
            t.send(b'\x1b[A');t.until(b'[1/2] "./two words/"');t.send(b'\t');displayed(t,b'look "./two words/\x1b7"\x1b8')
            t.send(b'fi\t');displayed(t,b'look "./two words/file.txt"');self.assertFalse(peer.requests)
            t.send(b'\r');t.until(b'done');t.until(READY)
            t.send('阅读，@sub/月\t'.encode());displayed(t,'阅读，"sub/月，星.md" '.encode());t.send(b'\r');t.until(b'done');t.until(READY)
            t.send(b'@!ex\t');displayed(t,b'./!example ');t.send(b'\r');t.until(b'done');t.until(READY);t.send(b'\x04')
        self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in peer.requests],['look "./two words/file.txt"','阅读，"sub/月，星.md" ','./!example '])
        self.assertFalse(any('do not read' in str(r) or 'hidden body' in str(r) for r in peer.requests))

    def test_pty_completion_movement_closes_an_open_menu_and_undo_is_one_edit(self):
        put(self.wd/'alpha','a');put(self.wd/'alpine','b')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(b'./al\t');t.until(b'[1/2] ./alpha')
            t.send(b'\x1b[D');t.until(b'./a\x1b7l\x1b8');t.send(b'\x1b[C!\r');t.until('done:月'.encode());t.until(READY)
            t.send(paste('P'*1100)+b' ./alph\t');displayed(t,b'[paste #1 1100 chars] ./alpha')
            t.send(b'\x1f!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['./al!','P'*1100+' ./alph!'])

    def test_pty_completion_old_reply_cannot_replace_a_new_menu_after_cursor_round_trip(self):
        put(self.wd/'alpha','body')
        old,a=socket.socketpair();new,b=socket.socketpair()
        self.env.update(RHO_TEST_COMPLETION_1_FD=str(a.fileno()),RHO_TEST_COMPLETION_2_FD=str(b.fileno()))
        with old,a,new,b,terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(a.fileno(),b.fileno())) as t:
            old.settimeout(4);new.settimeout(4);a.close();b.close();t.until(READY)
            t.send(b'./al\t');self.assertEqual(old.recv(1),b'!');put(self.wd/'alpine','second')
            t.send(b'\x1b[D\x1b[C!\x7f\t');self.assertEqual(new.recv(1),b'!')
            new.sendall(b'+');self.assertEqual(new.recv(1),b'.');t.until(b'[1/2] ./alpha')
            old.sendall(b'+');self.assertEqual(old.recv(1),b'.');t.send(b'\x1b[B');t.until(b'[2/2] ./alpine')
            t.send(b'\r');displayed(t,b'./alpine');t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['./alpine'])

    def test_pty_completion_pending_tab_does_not_consume_a_paste_or_a_prompt(self):
        put(self.wd/'alpha','example')
        for key,expected in ((b'!\x7f', './al'),(b'\x1b[D\x1b[C','./al'),(b'\r','./al'),(paste('xyz'),'./alxyz')):
            a,b=socket.socketpair();self.env['RHO_TEST_COMPLETION_1_FD']=str(b.fileno())
            with a,b,terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(b.fileno(),)) as t:
                a.settimeout(4);b.close();t.until(READY);t.send(b'./al\t');self.assertEqual(a.recv(1),b'!')
                while t.read(.02):pass
                t.send(key);t.until(READY+expected.encode());a.sendall(b'+');self.assertEqual(a.recv(1),b'.')
                t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),[expected+'!'])

    def test_pty_completion_stays_pending_until_a_split_key_or_paste_is_classified(self):
        put(self.wd/'alpha','body')
        for start,end,expected in ((b'\x1b[',b'D','./a!l'),(b'\x1b[200~xyz',b'\x1b[201~','./alxyz!')):
            a,b=socket.socketpair();self.env['RHO_TEST_COMPLETION_1_FD']=str(b.fileno())
            with a,b,terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]),pass_fds=(b.fileno(),)) as t:
                a.settimeout(4);b.close();t.until(READY);t.send(b'./al\t'+start);self.assertEqual(a.recv(1),b'!')
                a.sendall(b'+');self.assertFalse(select.select([a],[],[],.08)[0]);t.send(end)
                self.assertEqual(a.recv(1),b'.');t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),[expected]);self.assertNotIn(b'alpha',t.data)

    def test_pty_completion_disappears_on_interrupt_and_reloads_command_names(self):
        home=self.resource_home();old=put(home/'prompts'/'sample.md','before')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/sam\t');t.until(b'[1/1] /sample');t.send(b'\x03');t.until(READY)
            old.unlink();put(home/'prompts'/'sample-new.md','after');t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(READY)
            t.send(b'/sam\t');t.until(b'[1/1] /sample-new');t.send(b'\r\r');displayed(t,b'/sample-new ')
            self.assertNotIn(b'[working',t.data);t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['after'])

    def test_pty_completion_rejects_escapes_links_devices_and_unsafe_names(self):
        home=self.resource_home();put(self.wd/'outside'/'hidden','fixture');(self.wd/'link').symlink_to('outside')
        os.mkfifo(self.wd/'fifo');secret=put(home/'auth.json','{}');os.link(secret,self.wd/'hard-alias')
        put(self.wd/'bad\x1b]52;danger\x07','ignored');put(self.wd/'nested'/'normal','normal')
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY)
            for prefix in ('../','link/','.git/'):
                t.send(prefix.encode()+b'\t');t.until(b'Completion unavailable');displayed(t,prefix.encode());t.send(b'\x03');t.until(READY)
            for prefix in ('bad','lin','no-such','hard','fif','/tree hid'):
                t.send(prefix.encode()+b'\t');t.until(b'No completions');displayed(t,prefix.encode());t.send(b'\x03');t.until(READY)
            t.send(b'\x04')
        self.assertFalse(sent(t));self.assertNotIn(b'danger',t.data);self.assertNotIn(b'hard-alias',t.data)

    def test_pty_completion_directory_cap_never_auto_selects_a_truncated_list(self):
        for i in range(257):put(self.wd/f'name-{i:03d}','')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'name-\t');t.until(b'Too many completions');displayed(t,b'name-')
            t.send(b'256\t');displayed(t,b'name-256');t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['name-256'])

    def test_pty_completion_status_and_tab_inside_a_paste_or_dumb_terminal_remain_inert(self):
        for term in ('dumb','xterm-256color'):
            with terminal(self,'--no-session',term=term,script=dict(responses=[CASES['read'][1]])) as t:
                t.until(b'> ');t.send((b'unchanged\t' if term=='dumb' else paste('literal\ttext'))+b'\r')
                t.until('done:月'.encode());t.until(b'> ');t.send(b'\x04')
            self.assertEqual(sent(t),['unchanged' if term=='dumb' else 'literal\ttext'])
