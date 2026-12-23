"""Drive the installed terminal protocol through a PTY; apply absolute row updates to a grid."""
import re
import signal
import termios
from contract import CASES,Server,batch,stream
from context_cases import message,edit
from terminal_cases import READY,terminal
from paste_cases import sent

CONFIRM=b'\x19';F6=b'\x1b[17~';PGUP=b'\x1b[5~';PGDN=b'\x1b[6~';UP=b'\x1b[A';DOWN=b'\x1b[B'
ALT=b'\x1b[?1049h';MAIN=b'\x1b[?1049l'
BEGIN=b'\x1b[?2026h';END=b'\x1b[?2026l'


def returned(t,draft=b''):
    # The hardware cursor comes back only after the old input queue reaches EAGAIN.
    t.until(MAIN);t.until(READY+draft);t.until(b'\x1b[?25h')


def check_undo(t,original=b'draft',keys=b'\x1f'):
    # Check the restored cursor by insertion, and the full row through cursor restore.
    t.send(keys+b'X\x01');t.until(READY+b'\x1b7'+original+b'X\x1b8')


class Grid:
    def __init__(self,screen):self.t=screen;self.rows={}
    def frame(self,keys=None):
        if keys:self.t.send(keys)
        self.t.until(BEGIN);start=self.t.mark;self.t.until(END)
        return self.apply(bytes(self.t.data[start:self.t.mark-len(END)]))
    def apply(self,body):
        self.full=body.startswith(b'\x1b[2J\x1b[H')
        if self.full:self.rows.clear();body=body[7:]
        self.changed=[]
        while body:
            match=re.match(rb'\x1b\[(\d+);1H\x1b\[2K([^\x1b]*)',body)
            assert match,body[:100]
            y=int(match[1]);self.changed.append(y);self.rows[y]=match[2].decode();body=body[match.end():]
        return [self.rows.get(i,'') for i in range(1,max(self.rows,default=0)+1)]


def conversation(n):
    rows=[];parent=None
    for i in range(n):
        rows.append(message(f'u{i}',parent,'user',f'question-{i:03d}'))
        parent=f'a{i}';rows.append(message(parent,f'u{i}','assistant',f'answer-{i:03d}',provider='local',model='mock',stopReason='stop'))
    return rows


class TranscriptCases:
    def test_pty_transcript_returns_to_the_exact_draft_and_does_not_append_the_view(self):
        log=self.context_log(conversation(40));original=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.size(36,7);t.until(READY)
            t.send('草稿ab'.encode()+b'\x1b[D');cursor='草稿a'.encode()+b'\x1b7b\x1b8';t.until(cursor)
            g=Grid(t);t.send(F6);t.until(ALT);rows=g.frame()
            self.assertTrue(g.full);self.assertEqual(len(rows),7);self.assertEqual(rows[5],'>A answer-039')
            self.assertTrue(rows[0].startswith('History 80/80'))
            rows=g.frame(UP);self.assertEqual(g.changed,[1,5,6]);self.assertFalse(g.full)
            self.assertEqual(rows[4],'>U question-039');self.assertEqual(rows[5],' A answer-039')
            before=g.frame(PGUP);self.assertEqual(before[4],'>A answer-038');self.assertIn('78/80',before[0])
            self.assertTrue(g.frame(b'?')[0].startswith('History keys'));self.assertEqual(g.frame(b'?'),before)
            t.send(F6+b'\rqueued\r');returned(t,cursor)
            self.assertEqual(log.read_bytes(),original);self.assertNotIn(b'[working',t.data)
            self.assertEqual(g.frame(F6),before)
            t.send(b'\x1b[17;1:1~');returned(t,cursor)
            t.send(b'!\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h');t.send(CONFIRM)
            t.until('done:月'.encode());t.until(READY);rows=g.frame(F6);self.assertIn('82/82',rows[0]);self.assertEqual(rows[5],'>A done:月')
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(sent(t),['草稿a!b']);self.assertTrue(log.read_bytes().startswith(original))
        main=re.sub(re.escape(ALT)+b'.*?'+re.escape(MAIN),b'',bytes(t.data),flags=re.S)
        self.assertNotIn(b'answer-039',main);self.assertNotIn(b'\x1b[2J',main);self.assertNotIn(b'\x1b[3J',t.data)
        self.assertEqual(main.count('done:月'.encode()),1);self.assertEqual(t.data.count(ALT),3);self.assertEqual(t.data.count(MAIN),3)
        self.assertEqual(t.data.count(b'\x1b[>7u'),t.data.count(b'\x1b[<u'))

    def test_pty_transcript_narrow_detail_resizes_overlay_and_hides_omissions_and_control_strings(self):
        text='甲e\u0301👩‍💻乙\n\n\nnext\x1b]52;not-active\x07\nlast'
        rows=conversation(2)+[edit('hide','a1','a1',None),message('selected','hide','user',text)]
        log=self.context_log(rows);original=log.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.size(21,6);t.until(READY);g=Grid(t)
            view=g.frame(F6);self.assertIn('4/4',view[0]);self.assertNotIn('answer-001',str(view))
            body=g.frame(b'\r');self.assertEqual(body[1],'甲e\u0301👩‍💻乙');self.assertEqual(body[2:4],['',''])
            self.assertIn('next?]52;',body[4]);self.assertNotIn(b'\x1b]52;',t.data)
            self.assertEqual(g.frame(PGDN)[4],'last');self.assertIn('History keys',g.frame(b'?')[0])
            t.size(9,5);small=g.frame();self.assertTrue(g.full);self.assertEqual(len(small),5)
            detail=g.frame(b'?');self.assertTrue(all(len(line)<=8 for line in detail));self.assertFalse(g.full)
            t.size(9,8);detail=g.frame();self.assertTrue(g.full);self.assertEqual(len(detail),8)
            t.size(40,8);detail=g.frame();self.assertTrue(g.full);self.assertIn('last',detail)
            g.frame(b'\r');t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(log.read_bytes(),original);self.assertFalse(sent(t))

    def test_pty_transcript_bare_escape_keeps_the_first_fresh_character(self):
        for close,first in ((b'\x1b','x'),(b'\x1b\x1b','x'),(b'\x1b\x1b','OK'),(F6+b'\x1b','X'),
                            (F6+b'\x1b','[go]'),(b'\x1b\x1b','[123]'),(b'\x1b\x1b','你'),(b'\x1b',']0,1[')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/quit\x01'+F6);t.until(END);t.send(close)
                returned(t,b'\x1b7/quit\x1b8')
                t.send(first.encode()+b'\r\r');t.until(b'[Review draft');t.until(READY+first.encode());t.until(b'\x1b[?25h')
                self.assertNotIn(b'[working',t.data);t.send(CONFIRM);t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),[first+'/quit'])

    def test_pty_transcript_ambiguous_edits_of_a_local_command_need_review_before_dispatch(self):
        for tail in (b'b',b'f',b'd'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree private-id\x01'+F6);t.until(END);t.send(b'\x1b')
                returned(t,b'\x1b7/tree private-id\x1b8');t.send(tail+b'\r\r\x1b[13u')
                t.until(b'Ctrl+Y to confirm: send original text to the model');t.until(READY);t.until(b'\x1b[?25h')
                t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'plain'+F6);t.until(END);t.send(b'\x1b');returned(t,b'plain')
            t.send(b'b\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['plainb'])

    def test_pty_transcript_late_tab_and_held_enter_cannot_confirm_an_edited_command(self):
        from completion_cases import displayed,replay_completion
        # The replay script itself is the only directory entry.
        for key,preview in ((b'\t',self.script.name.encode()),(b'b',b'b')):
            with replay_completion(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree private-id\x01'+F6);t.until(END);t.send(b'\x1b');returned(t)
                t.send(key)
                if key==b'\t':displayed(t,preview)
                t.send(b'\x1b[13;1:1u');t.until(b'[Review draft');t.until(READY+preview);t.until(b'\x1b[?25h')
                t.send(b'\x1b[13;1:2u\x1b[57414;1:2u\x1b[109;5:2u\x1b[13;1:3u!')
                t.until(READY+preview+b'!');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_transcript_new_edits_are_a_separate_undo_group_and_cannot_silently_expose_a_command(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'draft'+F6);t.until(END);t.send(b'\x1b[17;1:1~');returned(t,b'draft')
            t.send(b'x\x1f!\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'quit\x01'+F6);t.until(END);t.send(b'\x1b');returned(t);t.send(b'/\r\r')
            t.until(b'Ctrl+Y to confirm: built-in command');t.until(b'/quit');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
        self.assertEqual(sent(t),['draft!'])

    def test_pty_transcript_ambiguous_slash_on_empty_draft_never_sends_history_without_confirmation(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(READY);t.send(F6);t.until(END);t.send(b'\x1b');returned(t);t.send(b'/compact\r\r')
            t.until(b'Ctrl+Y to confirm: summary may send history');t.until(b'/compact');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_late_raw_interrupt_and_eof_cannot_clear_or_exit(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'keep\x1b[200~ draft\x1b[201~'+F6);t.until(END);t.send(b'\x1b');returned(t)
            t.send(b'\x03');t.until(READY+b'keep draft');t.send(b'\x03\x1f!\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h')
            t.send(CONFIRM);t.until('done:月'.encode());t.until(READY)
            t.send(F6);t.until(END);t.send(b'\x1b');returned(t);t.send(b'\x04');t.until(READY)
            self.assertIn('2/2',Grid(t).frame(b'\x04'+F6)[0]);t.send(b'\x1b');returned(t);t.send(b'\x1b[100;5u')
        self.assertEqual(sent(t),['keep!'])

    def test_pty_transcript_untagged_back_crossing_layers_requires_review_even_without_an_edit(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        for back in (b'qq',b'\x1b\x1b'):
            with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
                t.until(READY);t.send(b'/compact');g=Grid(t);g.frame(F6);g.frame(b'\r')
                t.send(back);returned(t);t.send(b'\x1b[13u\x1b[13u');t.until(b'Ctrl+Y to confirm: summary may send history')
                t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_inner_back_does_not_mark_the_editors_next_plain_prompt_for_review(self):
        for tail in (b'\x10',b'\x1f',b'\r',b'[13u'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY)
                g=Grid(t);listing=g.frame(F6);g.frame(b'\r');self.assertEqual(g.frame(b'\x1b'),listing)
                t.send(tail+F6);returned(t);t.send(b'fresh\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),['hello','fresh']);self.assertNotIn(b'Ctrl+Y to confirm',t.data)

    def test_pty_transcript_escape_tails_inside_detail_stay_in_the_view(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(READY);t.send(b'/compact');g=Grid(t);listing=g.frame(F6);detail=g.frame(b'\r')
            for suffix in (b'\x03',b'\x04'):
                self.assertEqual(g.frame(b'\x1b'),listing);self.assertEqual(g.frame(suffix+b'\r'),detail)
            self.assertNotIn(MAIN,t.data);t.send(F6);returned(t);t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_inner_escape_does_not_disable_the_next_list_exit(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        for key in (b'\x03',b'\x04'):
            with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
                t.until(READY);t.send(b'/compact');g=Grid(t);listing=g.frame(F6);g.frame(b'\r')
                self.assertEqual(g.frame(b'\x1b'),listing);t.send(key+key);returned(t,b'/compact')
                t.send(key+b'\r');t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_legacy_toggle_and_exit_repeats_are_not_fresh_actions(self):
        from compaction_cases import summary
        self.auto_settings(enabled=False,keepRecentTokens=1)
        with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo')])) as t:
            t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY);g=Grid(t)
            t.send(b'/compact');g.frame(F6);t.send(F6);returned(t);t.send(b'\r')
            t.until(b'Ctrl+Y to confirm: summary may send history');t.until(b'\x1b[?25h')
            g.frame(F6);t.send(b'\x03');returned(t);t.send(b'\x03\x03!');t.until(READY+b'!\x1b7/compact')
            t.send(b'\x03');t.until(READY);g.frame(F6);t.send(b'\x04');returned(t);t.send(b'\x04\x04')
            self.assertIn('2/2',g.frame(F6)[0]);t.send(b'\x04');returned(t);t.send(b'\x1b[100;5u')
        self.assertEqual(sent(t),['hello']);self.assertNotIn(b'[Compacting',t.data)

    def test_pty_transcript_untyped_event_repeats_cannot_exit_an_in_memory_session(self):
        for key in (b'\x1b[27;5;100~',b'\x1b[100;5u',b'\x04'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY)
                g=Grid(t);first=g.frame(F6);t.send(key);returned(t)
                self.assertEqual(g.frame(key+key+F6),first);t.send(F6+key);returned(t)
                self.assertEqual(g.frame(key+key+F6),first)
                for cut in range(1,len(key)):
                    t.send(F6+key[:cut]);returned(t);self.assertEqual(g.frame(key[cut:]+key+F6),first)
                t.send(key);returned(t);t.send(b'\x1b[100;5:1u')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_empty_draft_does_not_unlock_a_later_recall(self):
        for draft,clear in ((b'/compact',b'\x15'),(b'/compact',b'\x1f'),(b'\x10',b'\x0e')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY);t.send(draft+F6);t.until(END)
                t.send(b'\x1b');returned(t);t.send(clear+b'\x10\r');t.until(b'Ctrl+Y to confirm: send original text')
                t.until(READY+b'hello');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_a_late_ctrl_z_does_not_mask_a_real_suspend_signal(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(F6);t.until(END);t.send(b'\x1b');returned(t);t.send(b'\x1a');t.until(READY)
            t.proc.send_signal(signal.SIGTSTP);t.stopped();self.assertEqual(termios.tcgetattr(t.slave),t.original)
            t.proc.send_signal(signal.SIGCONT);t.until(READY);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_split_submit_and_edits_still_need_review_after_undo_before_preview(self):
        from compaction_cases import summary
        self.auto_settings(enabled=False,keepRecentTokens=1)
        for leave,tail in ((F6+b'\x1b[13',b'u\x1f'),(F6+b'\x1b',b'[13u\x1f'),(b'\x1b',b'b\x1f\x1f')):
            with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo')])) as t:
                t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY);g=Grid(t)
                t.send(b'/compact\x1b[200~x\x1b[201~');g.frame(F6);g.frame(UP);t.send(leave);returned(t)
                t.send(tail+b'\r');t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello']);self.assertNotIn(b'[Compacting',t.data)

    def test_pty_transcript_dropped_enter_and_review_follow_the_draft_through_undo_and_recall(self):
        from compaction_cases import summary
        self.auto_settings(enabled=False,keepRecentTokens=1)
        with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo')])) as t:
            t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY);g=Grid(t)
            t.send(b'/compact\x1b[200~x\x1b[201~');g.frame(F6);g.frame(UP);t.send(F6+b'\r');returned(t)
            for keys,intent in ((b'',b'send original text'),(b'\x1f',b'summary may send history'),(b'\x10',b'send original text')):
                t.send(keys+b'\r\r');t.until(b'Ctrl+Y to confirm: '+intent);t.until(b'\x1b[?25h')
            t.send(b'\x03\x04')
        self.assertEqual(sent(t),['hello']);self.assertNotIn(b'[Compacting',t.data)

    def test_pty_transcript_return_inside_a_partial_key_cannot_repeat_across_handoff(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        for prefix in (b'\x1b',b'\x1b[1',b'\x1bO'):
            for split_at_cursor in (False,True):
                with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
                    t.until(READY);t.send(b'/compact');g=Grid(t);g.frame(F6);g.frame(UP)
                    t.send(F6+prefix+(b'' if split_at_cursor else b'\r'));returned(t)
                    t.send(b'\r\r' if split_at_cursor else b'\r');t.until(b'Ctrl+Y to confirm: summary')
                    t.until(b'\x1b[?25h');t.send(b'\x03\x04')
                self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_control_inside_an_escape_cannot_repeat_across_handoff(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'draft');t.until(READY+b'draft');t.send(b'\x1b\x03\x03')
            t.until(READY);t.send(b'\x1b\x04\x04')  # no handoff: an independent key still works
        from compaction_cases import summary
        self.auto_settings(enabled=False,keepRecentTokens=1)
        for prefix in (b'\x1b',b'\x1b[1',b'\x1bO'):
            with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo')])) as t:
                t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY);g=Grid(t)
                first=g.frame(F6);t.send(F6+prefix+b'\x04');returned(t)
                self.assertEqual(g.frame(b'\x04'+F6),first);t.send(F6);returned(t);t.send(b'/compact\r'+prefix+CONFIRM)
                t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(CONFIRM+b'\x05!')
                t.until(READY+b'/compact!');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello']);self.assertNotIn(b'[Compacting',t.data)

    def test_pty_transcript_focus_review_is_not_confirmed_by_held_enter_or_old_keys(self):
        from compaction_cases import summary
        self.auto_settings(enabled=False,keepRecentTokens=1)
        with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo')])) as t:
            t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY);t.send(b'/compact'+F6);t.until(END)
            t.send(F6);returned(t);t.send(b'\r'+CONFIRM);t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h')
            t.send(CONFIRM*2+b'\r\r\x1b[13u\x1b[27;1;13~\x1b[13;1:2u\x1b[?1;2c');t.until(b'\x1b[>4;2m')
            t.send(b'\x05 now'+CONFIRM);t.until(READY+b'/compact now');t.send(b'\r');t.until(b'Ctrl+Y to confirm: summary')
            t.until(b'\x1b[?25h');self.assertNotIn(b'[Compacting',t.data);t.send(b'\x03\x04')
        self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_held_toggle_reviews_the_current_draft_after_navigation(self):
        from compaction_cases import summary
        self.auto_settings(enabled=False,keepRecentTokens=1)
        for movement,intent in ((UP,b'summary may send history'),(UP+UP,b'send original text')):
            with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo')])) as t:
                t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY);t.send(b'/compact'+F6);t.until(END)
                t.send(F6);returned(t);t.send(movement+b'\r\r');t.until(intent);t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello']);self.assertNotIn(b'[Compacting',t.data)

    def test_pty_transcript_repeated_back_only_leaves_one_layer(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(READY);t.send(b'/compact');g=Grid(t);listing=g.frame(F6);detail=g.frame(b'\r')
            g.frame(b'?');self.assertEqual(g.frame(b'\x1b[113;1:1u\x1b[113;1:2u'),detail)
            self.assertEqual(g.frame(b'\x1b[113;1:1u'),listing)
            self.assertEqual(g.frame(b'\x1b[113;1:2u\r'),detail)
            self.assertNotIn(MAIN,t.data);t.send(F6);returned(t,b'/compact');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_split_undo_or_history_cannot_submit_the_replacement_snapshot(self):
        for text,key,preview in ((b'tree private-id\x01/',b'\x1f',b'\x1b7tree private-id'),
                                 (b'/tree private-id',b'\x10',b'earlier'),(b'draft\x10',b'\x0e',b'draft')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
                t.until(READY);t.send(b'earlier\r');t.until('done:月'.encode());t.until(READY)
                t.send(text+F6);t.until(END);t.send(b'\x1b');returned(t);t.send(key+b'\r\r')
                t.until(b'Ctrl+Y to confirm: send original text to the model');t.until(READY+preview);t.until(b'\x1b[?25h')
                t.send(b'\x03\x04')
            self.assertEqual(sent(t),['earlier'])

    def test_pty_transcript_repeated_keys_cannot_cross_the_focus_boundary(self):
        self.context_log(conversation(40))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(b'/tree private-id\x01');g=Grid(t)
            self.assertIn('62/80',g.frame(b'\x1b[57354;1:1u')[0]);self.assertIn('44/80',g.frame(b'\x1b[57354;1:2u')[0])
            t.send(F6);returned(t);t.send(b'\x1b[57354;1:2u\x1b[?1;2c');t.until(b'\x1b[>4;2m')
            self.assertEqual(t.data.count(ALT),1);self.assertIn('26/80',g.frame(PGUP)[0])
            self.assertIn('8/80',g.frame(b'\x1b[5;1:2~')[0]);t.send(F6);returned(t)
            t.send(b'\x1b[5;1:2~\x1b[5;1:3~');g.frame(F6);self.assertEqual(t.data.count(ALT),3)
            t.send(b'\x1b[113;1:1u');returned(t)
            t.send(b'\x1b[113;1:2u\x1b[113;1:3u\r');t.until(b'[Tree: EntryNotFound]');t.until(READY);t.until(b'\x1b[?25h')
            t.send(b'\x1b[113;1:1u\x1b[113;1:2u');t.until(READY+b'qq');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_ambiguous_folded_command_and_undo_keep_the_review(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'\x1b[200~/tree private-id'+b' '*1100+b'\x1b[201~\x01'+F6)
            t.until(END);t.send(b'\x1b');returned(t);t.send(b'b\r\r')
            t.until(b'[Paste expanded');t.until(b'send original text');t.until(b'\x1b[?25h')
            t.send(b'\x1f\x1f\r\r');t.until(b'requires a saved session');t.until(b'\x1b[?25h')
            t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_transcript_delayed_raw_return_after_escape_never_submits_the_draft(self):
        for close,tail in ((b'\x1b',b'\r'),(b'\x1b\x1b',b'\r'),(F6+b'\x1b',b'[13u'),
                           (b'\x1b\x1b',b'[200~do not submit\r\x1b[201~')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'private'+F6);t.until(END);t.send(close);returned(t,b'private')
                t.send(tail+b'\x1b[?1;2c');t.until(b'\x1b[>4;2m');t.send(b'!\r')
                if tail==b'\r' or close.startswith(F6):t.until(b'[Review draft');t.until(b'\x1b[?25h');t.send(CONFIRM)
                t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),['private!'])

    def test_pty_transcript_late_controls_cannot_turn_a_local_action_into_model_input(self):
        for tail in (b'[A',b'[1D',b'OF',b'[Z',b'OP',b'[1;2Q',b'[?7u',b'[?1;2c',b']7501;?\x1b\\',b'[200~oops\r\x1b[201~'):
            with self.subTest(tail=tail):
                with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(READY);t.send(b'/tree private-id\x01'+F6);t.until(END);t.send(b'\x1b')
                    returned(t,b'\x1b7/tree private-id\x1b8');t.send(tail+b'\x1b[13u')
                    t.until(b'[Tree: InMemorySession]');t.until(READY);t.send(b'\x04')
                self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)
                self.assertNotIn(b'edit rejected',t.data)

    def test_pty_transcript_delayed_backspace_and_line_feed_cannot_repeat_on_a_local_command(self):
        for key in (b'\x08',b'\x7f',b'\n'):
            with terminal(self,'--no-session',script={}) as t:
                t.until(READY);t.send(b'/tree private-id\x01\x1b[C'+F6);t.until(END);t.send(b'\x1b');returned(t)
                t.send(key*2+b'\r')
                if key==b'\n':t.until(b'Ctrl+Y to confirm: built-in command');t.until(b'\x1b[?25h');t.send(CONFIRM)
                t.until(b'[Tree: InMemorySession]');t.until(READY);t.send(b'\x04')
            self.assertFalse(sent(t))

    def test_pty_transcript_releasing_a_modifier_first_cannot_change_a_local_command_silently(self):
        for leave,repeat in ((b'\x03',b'c'),(b'\x04',b'd'),(b'\x1b[99;5u',b'c'),(b'\x1b[27;5;100~',b'd')):
            with terminal(self,'--no-session',script={}) as t:
                t.until(READY);t.send(b'/tree private-id\x01'+F6);t.until(END);t.send(leave);returned(t)
                t.send(repeat+b'\r');t.until(b'Ctrl+Y to confirm: send original text');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_transcript_dropping_a_modifier_cannot_exit_memory_even_if_the_encoding_changes(self):
        for tail,repeat in ((b'[100;6u',b'\x1b[100;5u'),(b'[27;6;68~',b'\x04'),(b'[100;7u',b'\x1b[27;5;100~')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY)
                g=Grid(t);first=g.frame(F6);t.send(b'\x1b');returned(t);self.assertEqual(g.frame(tail+repeat+F6),first)
                t.send(b'\x03\x1b'+tail);returned(t);self.assertEqual(g.frame(repeat+F6),first)
                t.send(b'\x03\x1b'+tail);returned(t);t.send(b'\x1b[100;5:1u')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_signal_keeps_unbound_ctrl_chord_until_the_matching_release(self):
        for key in (b'\x1b[100;6u',b'\x1b[27;6;68~',b'\x1b\x04'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY);g=Grid(t);first=g.frame(F6)
                t.send(key+b'\x1b[?1;2c');t.until(b'\x1b[>4;2m');t.proc.send_signal(signal.SIGINT);returned(t)
                self.assertEqual(g.frame(b'\x1b[57441;1:3u\x1b[100;5u'+F6),first)
                t.send(b'\x1b[100;5u');returned(t);t.send(b'\x1b[100;5:3u\x1b[100;5u')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_new_escape_after_encoded_exit_clears_old_draft_before_new_text(self):
        for text in ('next','[go]','OK',']0,1['):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'not-for-model'+F6);t.until(END);t.send(b'\x1b[100;5u');returned(t,b'not-for-model')
                t.send(b'\x1b');t.read(.12);t.send(text.encode()+b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(sent(t),[text])

    def test_pty_transcript_deferred_escape_matches_the_key_not_the_editor_action(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'private'+F6);t.until(END);t.send(b'\x03\x1b[H');returned(t,b'private')
            t.send(b'\x1b');t.read(.12);t.send(b'\x01next\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['next'])
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'private\x1b[200~ tail\x1b[201~'+F6);t.until(END)
            t.send(b'\x1b\x04\x1b[?1;2c');t.until(b'\x1b[>4;2m');t.proc.send_signal(signal.SIGINT);returned(t)
            t.send(b'\x1b');t.read(.12);t.send(b'd\r');t.until(b'Ctrl+Y to confirm');t.until(READY+b'private tail')
            t.until(b'\x1b[?25h');check_undo(t,b'private');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_shifted_symbol_repeat_cannot_cancel_the_previous_draft(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'draft'+F6);t.until(END);t.send(b'\x1b');returned(t,b'draft')
            t.send(b'!');t.until(READY+b'draft!');t.send(b'\x1b');t.read(.12);t.send(b'1\r')
            t.until(b'Ctrl+Y to confirm');t.until(READY+b'draft!1');t.until(b'\x1b[?25h')
            check_undo(t);t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_unshifted_option_prefix_is_still_held_after_literal_replay(self):
        for first,repeat in ((b'{',b'['),(b'}',b']'),(b'o',b'O')):
            with terminal(self,'--no-session',script={}) as t:
                t.until(READY);t.send(b'draft'+F6);t.until(END);t.send(b'\x1b');returned(t,b'draft')
                t.send(first);t.until(READY+b'draft'+first);t.send(b'\x1b');t.read(.12)
                t.send(repeat+b'\x1b');t.until(READY+b'draft'+first+repeat);t.read(.12);t.send(repeat+b'\r')
                t.until(b'Ctrl+Y to confirm');t.until(READY+b'draft'+first+repeat*2);t.until(b'\x1b[?25h')
                check_undo(t);t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_transcript_held_q_only_suppresses_identical_return_bytes(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'draft'+F6);t.until(END);t.send(b'q');returned(t,b'draft')
            t.send(b'qqxq');t.until(READY+b'draftxq')
            for other in (b'x',b'\r',b'\x1b[113u',b'\x1b[120;1:1u',b'\x1b[98;3u',b'\x1b[27;3;98~'):
                t.send(b'\x03draft'+F6);t.until(END);t.send(b'q'+other);returned(t,b'draft')
                t.send(b'q!');t.until(READY+b'draftq!')
            t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_encoded_q_does_not_claim_raw_text_after_a_new_escape(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'draft'+F6);t.until(END);t.send(b'\x1b[113u');returned(t,b'draft')
            t.send(b'\x1b');t.read(.12);t.send(b'question\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['question'])

    def test_pty_transcript_inner_escape_keeps_the_closing_q_repeat_guard(self):
        self.context_log(conversation(1))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(b'draft');g=Grid(t);listing=g.frame(F6);g.frame(b'\r');self.assertEqual(g.frame(b'\x1b'),listing)
            t.send(b'q');returned(t,b'draft');t.send(b'qqx');t.until(READY+b'draftx');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_closing_q_remembers_when_it_was_an_option_suffix(self):
        self.context_log(conversation(1))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(b'draft\x1b[200~ tail\x1b[201~');g=Grid(t);listing=g.frame(F6);g.frame(b'\r')
            self.assertEqual(g.frame(b'\x1b'),listing);t.send(b'q');returned(t,b'draft tail')
            t.send(b'\x1b');t.read(.12);t.send(b'qq\r');t.until(b'Ctrl+Y to confirm');t.until(READY+b'draft tail')
            t.until(b'\x1b[?25h');check_undo(t);t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_transcript_both_initial_and_repeated_option_chords_split_after_escape(self):
        for suffix in (b'\x7f',b'\x08',b'\r',b'\n'):
            with terminal(self,'--no-session',script={}) as t:
                t.until(READY);t.send(b'draft\x1b[200~ tail\x1b[201~'+F6);t.until(END);t.send(b'\x1b');returned(t,b'draft tail')
                t.send(suffix+b'\x1b');t.read(.12);t.send(suffix+b'\r')
                t.until(b'Ctrl+Y to confirm');t.until(READY+b'draft tail');t.until(b'\x1b[?25h')
                check_undo(t);t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_transcript_legacy_option_suffix_survives_a_signal_and_split_repeat(self):
        for suffix in (b'\x7f',b'\x08',b'\r',b'\n',b'b'):
            with terminal(self,'--no-session',script={}) as t:
                t.until(READY);t.send(b'draft\x1b[200~ tail\x1b[201~'+F6);t.until(END)
                t.send(b'\x1b'+suffix+b'\x1b[?1;2c');t.until(b'\x1b[>4;2m');t.proc.send_signal(signal.SIGINT)
                returned(t,b'draft tail');t.send(b'\x1b');t.read(.12);t.send(suffix+b'\r')
                t.until(b'Ctrl+Y to confirm');t.until(READY+b'draft tail');t.until(b'\x1b[?25h')
                check_undo(t);t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_transcript_uncertain_cancel_cannot_send_old_text_with_fresh_input(self):
        for close,tail in ((b'\x03',b'\x03'),(b'\x1b',b'\x1b'),(b'\x1b[100;5u',b'\x1b')):
            with terminal(self,'--no-session',script={}) as t:
                t.until(READY);t.send(b'old'+F6);t.until(END);t.send(close);returned(t,b'old')
                t.send(tail);t.read(.12);t.send((b'[Apple]' if len(close)>1 else b'next')+b'\r')
                t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_transcript_split_option_repeat_and_distinct_home_keys_after_signal(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY);g=Grid(t)
            t.send(b'draft');first=g.frame(F6);t.send(b'\x1b\x04\x1b[?1;2c');t.until(b'\x1b[>4;2m')
            t.proc.send_signal(signal.SIGINT);returned(t,b'draft');t.send(b'\x1b');t.read(.12)
            self.assertEqual(g.frame(b'\x04'+F6),first);g.frame(b'\x1b[H');t.proc.send_signal(signal.SIGINT);returned(t,b'draft')
            t.send(b'\x1b[97;5u!');t.until(READY+b'!\x1b7draft');t.send(b'\x03\x04')
        self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_arrow_release_reenables_only_the_matching_key_after_a_signal(self):
        for key in (UP,b'\x1b[1;2A'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY);Grid(t).frame(F6)
                t.send(key+b'\x1b[?1;2c');t.until(b'\x1b[>4;2m');t.proc.send_signal(signal.SIGINT);returned(t)
                t.send(b'\x1b[1;1:3B'+UP+b'\x1b[?7u');t.until(b'\x1b[>4;0m')
                t.send(b'\x1b[1;1:3A'+UP);t.until(READY+b'hello');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_late_line_feed_cannot_repeat_as_a_summary_request(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(READY);t.send(b'/compact'+F6);t.until(END);t.send(b'\x1b');returned(t);t.send(b'\n\r')
            t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_discarded_modified_enter_cannot_repeat_as_submit(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        for key in (b'\x1b[27;2;13~',b'\x1b[13;2u',b'\x1b[57414;3u',b'\x1b[27;6;13~',b'\x1b[57414;6u'):
            with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
                t.until(READY);t.send(b'/compact');g=Grid(t);g.frame(F6);g.frame(UP);t.send(F6+key);returned(t)
                t.send(b'\r');t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_discarded_text_cannot_repeat_into_an_unreviewed_request(self):
        for key,repeat in ((b'b',b'b'),(b'\x1b[98u',b'\x1b[98u'),(b'\x1bb',b'b'),(b'\x1b[b',b'b'),(b'\x1bOb',b'b'),
                           (b'\x1b[27;3;98~',b'b'),(b'\x1b[98;3u',b'b'),(b'\x1b[98;5u',b'b')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY);g=Grid(t)
                t.send(b'/tree private-id\x01');g.frame(F6);g.frame(UP);t.send(b'\x03'+key);returned(t)
                t.send(repeat+b'\r');t.until(b'Ctrl+Y to confirm: send original text');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_escape_and_signal_keep_split_edits_on_the_old_screen(self):
        for prefix,tail in ((b'',b'\x7f'),(b'',b'\x08'),(b'\x1b[1',b'7~'),(b'\x1b[27;1;',b'13~'),
                            (b'\x1b]7501;',b'?\x1b\\'),(b'\x1b[200~',b'old\r\x1b[201~')):
            with self.subTest(prefix=prefix,tail=tail):
                with terminal(self,'--no-session',script={}) as t:
                    t.until(READY);t.send(b'/tree private-id\x01\x1b[C'+F6+prefix);t.until(END)
                    if prefix:t.proc.send_signal(signal.SIGINT)
                    else:t.send(b'\x1b')
                    returned(t,b'/\x1b7tree private-id\x1b8');t.send(tail+b'\r')
                    if prefix:t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h');t.send(CONFIRM)
                    t.until(b'[Tree: InMemorySession]');t.until(READY);t.send(b'\x04')
                self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_transcript_held_navigation_cannot_recall_history_and_destroy_undo_after_return(self):
        for leave,repeat in ((None,UP),(None,b'\x1b[1;1:3B'+UP),(F6+UP,UP),(F6+b'\x1b[',b'A'+UP),(F6+b'\x1b',b'[A'+UP),(F6+b'\x10',b'\x10')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY)
                t.send(b'draft\x15');g=Grid(t);g.frame(F6);self.assertIn('1/2',g.frame(UP)[0])
                if leave:t.send(leave)
                else:t.proc.send_signal(signal.SIGINT)
                returned(t);check_undo(t,keys=repeat+b'\x0e\x1f');t.send(b'\x03\x04')
            self.assertEqual(sent(t),['hello'])

    def test_pty_transcript_signal_preserves_undo_after_inner_escape_or_empty_enter(self):
        self.context_log(conversation(2))
        for suffix,key,undo in ((b'\x1b[200~ tail\x1b[201~',b'\x1b',b'\x1f'),(b'\x15',b'\r',b'\x1f'),
                                (b'\x15\x1b[200~  \x1b[201~',b'\r',b'\x1f\x1f')):
            with terminal(self,'--session','context',script={}) as t:
                t.until(READY);t.send(b'draft'+suffix);g=Grid(t);listing=g.frame(F6);g.frame(b'\r')
                if key==b'\x1b':self.assertEqual(g.frame(key),listing)
                t.proc.send_signal(signal.SIGINT);returned(t);t.send(key+b'\x1b[?1;2c');t.until(b'\x1b[>4;2m')
                check_undo(t,keys=undo);t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_transcript_interrupt_after_enter_cannot_submit_a_held_key(self):
        from compaction_cases import split,summary
        log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(READY);t.send(b'/compact');g=Grid(t);g.frame(F6);self.assertIn('Message',g.frame(b'\r')[0])
            t.proc.send_signal(signal.SIGINT);returned(t,b'/compact');t.send(b'\r')
            t.until(b'Ctrl+Y to confirm: summary');t.until(b'\x1b[?25h');t.send(b'\r\r\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_transcript_close_does_not_apply_buffered_cancellation_to_the_draft(self):
        for action in (b'\x03\x03',F6+b'\x03',F6+b'\x1b[27u',F6+b'\x04'):
            with self.subTest(action=action):
                with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(READY);t.send(b'draft\x1b[200~ tail\x1b[201~'+F6);t.until(END)
                    t.send(action);returned(t,b'draft tail')
                    t.send(b'\x1f!\r')
                    if action.startswith(F6):t.until(b'[Review draft');t.until(b'\x1b[?25h');t.send(CONFIRM)
                    t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
                self.assertEqual(sent(t),['draft!'])

    def test_pty_transcript_truncated_tool_result_matches_restored_projection(self):
        failure=batch(('bash',dict(command='touch never')),finish='length')
        with terminal(self,'--session-id','cut',script=dict(responses=[failure])) as t:
            t.until(READY);t.send(b'cut\r');t.until(b'[Output truncated]');t.until(READY);now=Grid(t).frame(F6)
            t.send(F6);returned(t);t.send(b'\x04')
        with terminal(self,'--session','cut',script={}) as t:
            t.until(READY);reopened=Grid(t).frame(F6);t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(now,reopened);self.assertIn('2/2',now[0]);self.assertFalse((self.wd/'never').exists())

    def test_pty_transcript_detached_result_does_not_inherit_an_earlier_truncation(self):
        call=dict(type='toolCall',id='op',name='read',arguments=dict(path='not-replayed'))
        rows=[message('a',None,'assistant','short',stopReason='length'),message('u','a','user','next'),
              message('b','u','assistant',[call],stopReason='toolUse'),
              message('r','b','toolResult','still here',toolName='read',toolCallId='op'),edit('hide','r','b',None)]
        log=self.context_log(rows);original=log.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);grid=Grid(t).frame(F6);t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(grid[1:4],[' A short',' U next','>T read: still here'])
        self.assertEqual(log.read_bytes(),original);self.assertFalse(sent(t))

    def test_pty_transcript_coalesced_resize_forces_a_fresh_screen(self):
        self.context_log(conversation(6))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);g=Grid(t);initial=g.frame(F6);t.proc.send_signal(signal.SIGWINCH)
            self.assertEqual(g.frame(),initial);self.assertTrue(g.full)
            t.send(F6);returned(t);t.send(b'\x04')

    def test_pty_transcript_detail_measures_a_joined_family_as_one_cluster(self):
        family='👨‍👩‍👧‍👦';self.context_log([message('u',None,'user',family+'中文')])
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.size(10,6);t.until(READY);g=Grid(t);g.frame(F6)
            self.assertEqual(g.frame(b'\r')[1],family+'中文')
            t.send(F6);returned(t);t.send(b'\x04')

    def test_pty_transcript_detail_keeps_one_body_row_and_clips_before_a_partial_cluster(self):
        text='月\n\u0301next\n'+'a'*(65535-len('月\n\u0301next\n'.encode()))+'e\u0301private-tail'
        self.context_log([message('u',None,'user',text)])
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.size(54,2);t.until(READY);g=Grid(t);g.frame(F6)
            start=g.frame(b'\r');self.assertIn('[clipped]',start[0]);self.assertEqual(start[1],'月')
            self.assertEqual(g.frame(DOWN)[1],'\u0301next');self.assertRegex(g.frame(b'\x1b[F')[1],r'^a+$')
            t.size(1,1);g.frame();self.assertEqual(g.frame(b'\x1b[H'),['?'])
            t.size(3,1);self.assertEqual(g.frame(),['月']);t.size(54,3);g.frame()
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertNotIn(b'private-tail',t.data);self.assertFalse(sent(t))

    def test_pty_transcript_highlights_only_the_selected_row_and_resets_both_screens(self):
        self.env.pop('NO_COLOR',None);self.context_log(conversation(2))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(F6);t.until(ALT);start=t.mark;t.until(END);frame=t.data[start:t.mark]
            self.assertIn(b'\x1b[1;38;5;5mHistory 4/4 (read only)\x1b[0m',frame)
            self.assertEqual(frame.count(b'\x1b[7m'),1);self.assertIn(b'\x1b[7m>A answer-001\x1b[0m',frame)
            t.send(UP);t.until(END);t.send(F6);returned(t);t.send(b'\x04')
        alt,main=t.data.split(MAIN);self.assertIn(b'\x1b[7m>U question-001\x1b[0m',alt)
        self.assertTrue(alt.endswith(b'\x1b[0m\x1b[?7h\x1b[<u\x1b[?2004l'));self.assertTrue(main.endswith(b'\x1b[0m'))

    def test_pty_transcript_suspension_and_signal_restore_both_keyboard_stacks(self):
        self.context_log(conversation(18))
        for sig in (signal.SIGTERM,signal.SIGHUP):
            with terminal(self,'--session','context',script={},status=128+sig) as t:
                t.until(READY);g=Grid(t);first=g.frame(F6);self.assertIn('36/36',first[0]);prior=g.frame(PGUP)
                t.send(b'\x1a');t.stopped();self.assertEqual(t.original,termios.tcgetattr(t.slave));t.until(MAIN)
                t.proc.send_signal(signal.SIGCONT);t.until(ALT);self.assertEqual(g.frame(),prior);self.assertTrue(g.full)
                t.proc.send_signal(sig)
            self.assertEqual(t.data.count(ALT),2);self.assertEqual(t.data.count(MAIN),2)
            self.assertEqual(t.data.count(b'\x1b[>7u'),4);self.assertEqual(t.data.count(b'\x1b[<u'),4)
            for block in bytes(t.data).split(ALT)[1:]:
                alt,main=block.split(MAIN,1);self.assertIn(b'\x1b[<u',alt);self.assertNotIn(b'\x1b[?25h',alt)
                self.assertEqual(alt.count(b'\x1b[?7l'),1);self.assertEqual(alt.count(b'\x1b[?7h'),1)
                self.assertIn(b'\x1b[?25h',main)

    def test_pty_transcript_memory_detail_paste_and_pending_keys_never_become_model_input(self):
        (self.wd/'example.txt').write_text('result\nline two')
        with terminal(self,'--no-session',script=dict(responses=CASES['read'])) as t:
            t.until(READY);t.send(b'read\r');t.until('done:月'.encode());t.until(READY)
            g=Grid(t);view=g.frame(F6);self.assertIn('4/4',view[0]);self.assertIn('[tool: read]',view[2])
            view=g.frame(UP+b'\r');self.assertIn('toolResult',view[0]);self.assertIn('line two',view)
            t.send(b'\x1b[200~'+F6+b'\r/quit\r\x1b[201~');view=g.frame(b'\r');self.assertIn('3/4',view[0])
            t.send(b'\x03');returned(t);t.send(b'\x04')
        self.assertEqual(sum(e['type']=='request' for e in t.trace),2);self.assertFalse(self.logs())

    def test_pty_transcript_placeholders_disappear_without_forwarding_graphics_or_thinking(self):
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=')
        blocks=[dict(type='text',text='before'),image,dict(type='text',text='after')]
        spoof='\x1b_Gfake\x1b\\\x1b]1337;File=fake\x07'
        rows=[message('a',None,'user',blocks),message('b','a','assistant',[dict(type='thinking',thinking='internal-only'),dict(type='text',text=spoof)],stopReason='stop'),message('c','b','user','last')]
        self.context_log(rows)
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.size(40,4);t.until(READY);g=Grid(t);g.frame(F6)
            first=g.frame(b'\x1b[H');self.assertIn('before[image]after',first[1]);self.assertIn('?_Gfake',first[2])
            self.assertNotIn('[image]',str(g.frame(b'\x1b[F')))
            t.size(9,5);tiny=g.frame();self.assertTrue(all(len(line)<=8 for line in tiny))
            t.send(F6);returned(t);t.send(b'\x04')
        for forbidden in (image['data'].encode(),b'internal-only',b'\x1b_G',b'\x1b]1337;File='):self.assertNotIn(forbidden,t.data)
        self.assertFalse(sent(t))

    def test_pty_transcript_f6_is_inert_during_a_live_request_and_the_draft_survives(self):
        with Server([stream([dict(content='response')]),stream([dict(content='final')])]) as peer:
            peer.before_body=lambda:peer.release.wait(4)
            with terminal(self,'--no-session','--base-url',peer.url,'--model','m') as t:
                t.until(READY);t.send(b'one\r');self.assertTrue(peer.entered.wait(4))
                t.send(F6+b'two\r\x1b[?1;2c');t.until(b'\x1b[>4;2m');peer.release.set();t.until(b'[Draft kept');t.until(READY+b'two')
                self.assertNotIn(ALT,t.data);self.assertEqual(len(peer.requests),1)
                g=Grid(t);self.assertIn('2/2',g.frame(F6)[0]);t.send(F6);returned(t,b'two')
                t.send(b'\r');t.until(b'[Review draft');t.until(b'\x1b[?25h');self.assertEqual(len(peer.requests),1)
                t.send(b'\r\r\x1b[13u\x1b[?1;2c');t.send(CONFIRM);t.until(b'final');t.until(READY);t.send(b'\x04')
        self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in peer.requests],['one','two'])

    def test_pty_transcript_empty_switch_returns_focus_without_logging(self):
        with terminal(self,'--session-id','empty',script={}) as t:
            t.until(READY);g=Grid(t);self.assertEqual(g.frame(PGUP)[1],'No conversation yet')
            t.send(b'\x1b');returned(t);t.send(b'\x1b[100;5u')
        self.assertFalse(self.logs());self.assertFalse(sent(t))

    def test_pty_transcript_dumb_does_not_enter_alternate_screen(self):
        with terminal(self,'--no-session',term='dumb',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(b'> ');t.send(b'ab'+F6+PGUP+b'c\r');t.until('done:月'.encode());t.until(b'> ');t.send(b'\x04')
        self.assertFalse(b'\x1b' in t.data);self.assertEqual(sent(t),['abc'])
