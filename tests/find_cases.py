"""Find is a separate focus inside the read-only list, not a prompt or a history edit."""
import signal
from contract import CASES
from context_cases import message,edit
from graphics_cases import png
from paste_cases import paste,sent
from terminal_cases import terminal,READY
from transcript_cases import Grid,F6,BEGIN,END,returned,UP,DOWN,PGUP

FIND=b'\x1b[102;6u';PREV=b'\x1b[103;6u';NEXT=b'\x07';ESC=b'\x1b[27u'


def messages(lines):return [message(str(i),str(i-1) if i else None,'user',line) for i,line in enumerate(lines)]


def selected(frame):
    row,=[s for s in frame[1:-1] if s.startswith('>')]
    return row


def settle(g,key):
    rows=g.frame(key)
    while rows[0].startswith('Searching '):rows=g.frame()
    return rows


class FindCases:
    def test_pty_find_starts_at_viewport_wraps_in_both_directions_and_restores_the_real_editor(self):
        lines=[f'row-{i} '+('QUICK  brown' if i in (4,9) else 'text') for i in range(12)]
        log=self.context_log(messages(lines));before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.size(44,7);t.until(READY);t.send('草稿ab'.encode()+b'\x1b[D')
            cursor='草稿a'.encode()+b'\x1b7b\x1b8';t.until(cursor);g=Grid(t);g.frame(F6)
            self.assertEqual(g.frame(FIND)[0],'Find |');rows=settle(g,paste('quick\nbrown'))
            self.assertEqual(rows[0],'2/2 quick brown|');self.assertEqual(selected(rows),'>U row-9 [QUICK  brown]')
            for key,n,i in ((b'\r',1,4),(b'\x1b[13;2u',2,9),(NEXT,1,4),(PREV,2,9),(DOWN,1,4),(UP,2,9)):
                rows=g.frame(key);self.assertTrue(rows[0].startswith(f'{n}/2 '));self.assertIn(f'row-{i} ',selected(rows))
            rows=g.frame(PGUP);self.assertIn('2/2',rows[0]);self.assertIn('10/12',g.frame(NEXT+PREV+FIND)[0])
            self.assertIn('Message 10',g.frame(b'\r')[0]);t.send(F6);returned(t,cursor)
            self.assertEqual(log.read_bytes(),before);self.assertNotIn(b'[working',t.data)
            t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['草稿a!b']);self.assertTrue(log.read_bytes().startswith(before))

    def test_pty_find_repeating_the_toggle_cannot_route_sqlite_to_list_or_prompt(self):
        for toggle in (FIND,b'\x1b[27;6;102~'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'private');g=Grid(t);g.frame(F6);self.assertEqual(g.frame(toggle)[0],'Find |')
                self.assertIn('sq|',g.frame(toggle+b'sq')[0]);self.assertEqual(g.frame(b'lite\r')[0],'No matches sqlite|')
                self.assertIn('History',g.frame(toggle)[0]);t.send(F6);returned(t,b'private');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_find_intervening_unbound_keys_unlatch_a_toggle_but_replies_do_not(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(b'draft');g=Grid(t);g.frame(F6);g.frame(b'/')
            for key in (b'\x0c',b'\x1b[108;5u',b'\x1b[Z',b'\x1b[113;3u',b'\x1b[15~',b'\x1bOM',b'\x1b[E',b'\x1b[1;2E'):
                self.assertIn('History',g.frame(FIND)[0])
                self.assertIn('sq|',g.frame(key+FIND+b'\x15sq')[0]);self.assertIn('sqlite|',g.frame(b'lite\r')[0])
            g.frame(FIND);g.frame(b'\x0c'+FIND)
            self.assertIn('sqlite|',g.frame(b'\x1b[?7u\x1b[?1;2c\x1b[O\x1b[I'+FIND+b'sqlite')[0])
            t.send(F6);returned(t,b'draft');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_find_unrelated_list_text_still_separates_legacy_view_toggles(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'draft'+F6);t.until(END);t.send(b'x'+F6);returned(t,b'draft')
            t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['draft'])

    def test_pty_find_q_after_dismissal_never_turns_remaining_query_text_into_a_request(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);g=Grid(t);g.frame(F6);g.frame(b'/');g.frame(ESC)
            t.send(b'\x15sq');returned(t);t.send(b'lite\r\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h')
            t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_find_cursor_and_rejected_edits_do_not_reposition_the_viewport(self):
        self.context_log(messages([f'row{i} '+('abc' if i in (0,29) else '-') for i in range(30)]))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);g=Grid(t);g.frame(F6);self.assertIn('2/2',g.frame(b'/abc')[0]);page=g.frame(PGUP)
            moved=g.frame(b'\x1b[D');self.assertEqual(moved[1:],page[1:]);self.assertEqual(g.changed,[1]);self.assertIn('ab|c',moved[0])
            bad=g.frame(paste('x'*257));self.assertEqual(bad[1:],page[1:]);self.assertIn('Limit: 256 B',bad[0])
            first=g.frame(b'\r');self.assertIn('1/2 ab|c',first[0]);self.assertIn('row0 [abc]',selected(first))
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_find_inside_one_message_selects_the_exact_occurrence_beyond_its_list_preview(self):
        text='needle early\n'+'line\n'*60+'needle late\nafter\n'+'filler\n'*7
        log=self.context_log(messages([text]));before=log.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.size(36,6);t.until(READY);g=Grid(t);g.frame(F6)
            self.assertIn('[needle] early',selected(g.frame(b'/needle')))
            second=g.frame(b'\r');self.assertIn('2/2',second[0]);self.assertIn('[needle] late',selected(second))
            self.assertEqual(g.changed,[1,2]);self.assertFalse(g.full)
            t.size(28,5);self.assertIn('2/2',g.frame()[0]);g.frame(ESC)
            detail=g.frame(b'\r');self.assertEqual(detail[1:3],['needle late','after'])
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(log.read_bytes(),before);self.assertFalse(sent(t))

    def test_pty_find_unicode_graphemes_literals_and_whitespace_do_not_cross_messages(self):
        lines=['alpha','beta','αβα\r\n  ς','月e\u0301👩‍💻終','a[.*]b','prefix\x1b]52;not-executed\x07']
        self.context_log(messages(lines))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);g=Grid(t);g.frame(F6);self.assertIn('No matches',g.frame(b'/alpha beta')[0])
            for token,highlight in [('ΑΒΑ Σ','[αβα↵  ς]'),('\u0301','[e\u0301]'),('💻','[👩‍💻]'),('[.*]','[[.*]]'),('?]52','[?]52]')]:
                frame=g.frame(b'\x15'+token.encode());self.assertIn('1/1',frame[0]);self.assertIn(highlight,selected(frame))
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertNotIn(b'\x1b]52;',t.data);self.assertFalse(sent(t))

    def test_pty_find_old_query_cannot_replace_an_edit_or_a_closed_view(self):
        lines=[f'{i} '+('old' if i==1 else 'fresh' if i==1234 else 'other') for i in range(1800)]
        log=self.context_log(messages(lines));before=log.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);g=Grid(t);g.frame(F6);self.assertIn('Searching',g.frame(b'/old')[0])
            t.send(b'\x15fresh')
            for _ in range(10):
                rows=g.frame()
                if rows[0]=='1/1 fresh|':break
            self.assertEqual(rows[0],'1/1 fresh|');self.assertIn('1234 [fresh]',selected(rows))
            self.assertIn('Searching',g.frame(b'\x15old')[0]);t.send(F6);returned(t)
            t.send(b'unchanged');t.until(READY+b'unchanged');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_find_hidden_content_graphic_payload_and_pasted_controls_are_never_actions(self):
        self.env.update(TERM_PROGRAM='kitty',RHO_TERMINAL_IMAGES='kitty')
        img=png(8,8);rows=[message('u',None,'user',[dict(type='text',text='shown ? q /quit'),img]),
            message('a','u','assistant',[dict(type='thinking',thinking='invisible-secret'),dict(type='text',text='answer')],stopReason='stop'),
            message('b','a','user','invisible-hidden'),edit('hide','b','b',None)]
        log=self.context_log(rows);before=log.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(b'draft');g=Grid(t);g.frame(F6);self.assertIn('No matches',g.frame(b'/invisible')[0])
            self.assertIn('No matches',g.frame(b'\x15iVBOR')[0]);self.assertIn('1/1',g.frame(b'\x15? q /quit')[0])
            self.assertIn('No matches',g.frame(b'\x15'+paste('/quit\r\x1b[17~'))[0]);g.frame(b'\x03')
            t.send(F6);returned(t,b'draft');t.send(b'\x03\x04')
        self.assertNotIn(b'\x1b_G',t.data);self.assertNotIn(b'invisible-secret',t.data)
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_find_caps_results_and_query_while_keeping_query_undo_and_cursor_independent(self):
        self.context_log(messages(['a'*4200,'abc']))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(b'private');g=Grid(t);g.frame(F6);self.assertIn('1/4096+',g.frame(b'/a')[0])
            self.assertIn('4096/4096+',g.frame(UP)[0]);self.assertIn('Limit: 256 B',g.frame(paste('b'*256))[0])
            self.assertIn('1/1 abc|',g.frame(paste('bc'))[0]);self.assertIn('ab|c',g.frame(b'\x1b[D')[0])
            self.assertIn('1/4096+',g.frame(b'\x1f')[0]);g.frame(b'\x04');t.send(F6);returned(t,b'private');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_find_styles_only_whole_graphemes_and_suspend_restores_results(self):
        self.env.pop('NO_COLOR',None);self.context_log(messages(['a e\u0301 end']))
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(F6);t.until(END);t.send('/\u0301'.encode())
            match=b'\x1b[1;4m'+'e\u0301'.encode()+b'\x1b[22;24m';t.until(match);t.until(b'\x1b[0m');t.until(END)
            t.send(b'\x1a');t.stopped();t.proc.send_signal(signal.SIGCONT);t.until(BEGIN);t.until(match);t.until(END)
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertFalse(sent(t))
