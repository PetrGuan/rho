"""Bracketed paste blocks are editor-only: PTY preview, queue boundaries and request text."""
from contract import CASES,pack
from terminal_cases import READY,terminal
from session_cases import file_rows


def paste(text):return b'\x1b[200~'+text.encode()+b'\x1b[201~'


def sent(t):return [e['body']['messages'][-1]['content'][0]['text'] for e in t.trace if e['type']=='request']


class PasteCases:
    def test_pty_paste_block_is_not_a_string_substitution(self):
        literal='[paste #1 1001 chars]';a='x'*1001;b='\r\n'.join(['line']*11)
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(literal.encode()+paste(a));t.until((literal*2).encode())
            t.send(b'\x1b[D'+paste(b));t.until(b'[paste #2 +11 lines]')
            t.send(b'\x1b[3~\x1f\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'\x10');t.until(b'[paste #2 +11 lines]');t.send(b'\x7f!\r')
            t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertNotIn(b'x'*64,t.data)
        prefix=literal+b.replace('\r\n','\n')
        self.assertEqual(sent(t),[prefix+a,prefix+'!'])

    def test_pty_paste_block_saves_only_normalized_text_and_never_recreates_a_slot_from_a_tree(self):
        body='\r\n'.join([f'part {n}' for n in range(11)])
        with terminal(self,'--session-id','folded',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste(body));t.until(b'[paste #1 +11 lines]');t.send(b'\r')
            t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        log,=self.logs();user,=[r for r in file_rows(log) if r.get('message',{}).get('role')=='user']
        text=body.replace('\r\n','\n');self.assertEqual(user['message']['content'],[dict(type='text',text=text)])
        self.assertNotIn(b'part 10',t.data);self.assertNotIn(b'[paste #',log.read_bytes())
        with terminal(self,'--session','folded',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/tree '+user['id'].encode()+b'\r');t.until(b'Draft restored');t.until(b'part 10')
            t.send(b'\x7f!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),[text[:-1]+'!'])

    def test_pty_paste_block_vertical_snap_and_narrow_view(self):
        body='😀'*501
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'abcdefg\x0a'+paste(body));t.until(b'[paste #1 1002 chars]')
            t.size(7);t.until(READY);t.until(b'[+]');t.size(80);t.until(READY)
            t.send(b'\x0a1234\x1b[A\x1b[A!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['abcd!efg\n'+body+'\n1234'])

    def test_pty_paste_block_cannot_hide_a_command_or_own_its_confirmation(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste('/new'+' '*1001)+b'\r\rqueued\r')
            t.until(b'[Paste expanded');t.until(READY);t.until(b'/new');self.assertNotIn(b'New session',t.data)
            t.send(b'\x03');t.until(READY);t.send(b'safe\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertNotIn(b'New session',t.data);self.assertEqual(sent(t),['safe'])

    def test_pty_paste_block_reveal_starts_at_the_hidden_verb_after_leading_whitespace(self):
        for term in ('xterm-256color','dumb'):
            with terminal(self,'--no-session',term=term,script=dict(responses=[CASES['read'][1]])) as t:
                t.until(b'> ');t.send(paste('　'*4200+'/compact private focus')+b'\r\r')
                t.until(b'[Paste expanded');t.until(b'> ');t.until(b'/compact')
                self.assertNotIn(b'[Compacting',t.data)
                t.send(b'\x03');t.until(b'> ');t.send(b'safe\r');t.until('done:月'.encode());t.until(b'> ');t.send(b'\x04')
            self.assertEqual(sent(t),['safe'])

    def test_pty_paste_block_reveals_real_template_dispatch_with_or_without_leading_spaces(self):
        from instruction_cases import put
        put(self.resource_home()/'prompts'/'public.md','safe')
        for leading in (True,False):
            text=(' '*1001 if leading else '')+'/public private-id'+('' if leading else ' '*1001)
            with self.subTest(leading=leading):
                with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(READY);t.send(paste(text)+b'\r\r');t.until(b'[Paste expanded');t.until(b'/public private-id')
                    while t.read(.05):pass
                    self.assertNotIn(b'[working',t.data);t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
                self.assertEqual(sent(t),[text if leading else 'safe'])
                self.assertIn(b'leading whitespace: send original text' if leading else b'send expanded template',t.data)

    def test_pty_paste_block_changed_dispatch_needs_a_fresh_review_before_sending(self):
        from instruction_cases import put
        put(self.resource_home()/'prompts'/'public.md','safe')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste('/public private-id'+' '*1001)+b'\r')
            t.until(b'send expanded template');t.until(b'/public private-id')
            while t.read(.05):pass
            t.send(b' \r\r');t.until(b'leading whitespace: send original text');t.until(b'/public private-id')
            while t.read(.05):pass
            t.send(b'\x7f\r\r');t.until(b'send expanded template');t.until(b'/public private-id')
            while t.read(.05):pass
            self.assertNotIn(b'[working',t.data);t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['safe'])

    def test_pty_paste_block_retained_whitespace_still_requires_review(self):
        from instruction_cases import put
        put(self.resource_home()/'prompts'/'public.md','safe')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste(' '*1001+'/tree old')+b'\r');t.until(b'Paste expanded');t.until(READY)
            while t.read(.05):pass
            t.send(b'\x0b/public private-id\r');t.until(READY)
            while t.read(.05):pass
            t.send(b'\x03\x04')
        self.assertEqual(len(sent(t)),0);self.assertIn(b'leading whitespace: send original text',t.data)

    def test_pty_paste_block_undo_of_reveal_keeps_the_underlying_draft_guarded(self):
        from instruction_cases import put
        put(self.resource_home()/'prompts'/'public.md','safe')
        for remove in (b'\x7f',b'\x1f'):
            with self.subTest(remove=remove):
                with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(READY);t.send(b' /public private-id\x01'+paste(' '*1001+'/tree')+b'\r')
                    t.until(b'built-in command');t.until(READY)
                    while t.read(.05):pass
                    t.send(b'\x1f'+remove+b'\r');t.until(READY)
                    while t.read(.05):pass
                    t.send(b'\x03\x04')
                self.assertEqual(len(sent(t)),0);self.assertIn(b'leading whitespace: send original text',t.data)

    def test_pty_paste_block_review_after_failed_reload_distinguishes_offline_commands(self):
        self.user_home()
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);self.manage('--set-settings',pack(dict(defaultModel='different')))
            t.send(b'/reload\r');t.until(b'Reload failed: RestartRequired');t.until(READY)
            t.send(paste('/compact'+' '*1001)+b'\r');t.until(b'Paste expanded');t.until(READY)
            while t.read(.05):pass
            self.assertIn(b'next Enter: resources unavailable',t.data);self.assertNotIn(b'summary may send',t.data)
            t.send(b'\r');t.until(b'[Resources unavailable');t.until(READY);t.send(b'\x03');t.until(READY)
            t.send(paste('/reload'+' '*1001)+b'\r');t.until(b'next Enter: built-in command');t.until(READY)
            while t.read(.05):pass
            t.send(b'\r');t.until(b'Reload failed: RestartRequired');t.until(READY);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_paste_block_undo_cannot_restore_a_prior_confirmation(self):
        from instruction_cases import put
        put(self.resource_home()/'prompts'/'public.md','safe')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste(' /public private-id'+' '*1001)+b'\r')
            t.until(b'leading whitespace: send original text');t.until(b'/public private-id')
            while t.read(.05):pass
            t.send(b'\x7f\r');t.until(b'send expanded template');t.until(b'/public private-id')
            while t.read(.05):pass
            t.send(b'\x1f\r');t.until(READY)
            while t.read(.05):pass
            t.send(b'\x03\x04')
        self.assertEqual(len(sent(t)),0);self.assertEqual(t.data.count(b'leading whitespace: send original text'),2)

    def test_pty_paste_block_history_requires_its_own_review(self):
        from instruction_cases import put
        put(self.resource_home()/'prompts'/'public.md','safe')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste('/public private-id'+' '*1001)+b'\r')
            t.until(b'send expanded template');t.until(b'/public private-id')
            while t.read(.05):pass
            t.send(b'\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'\x10\r\r');t.until(b'send expanded template');t.until(b'/public private-id')
            t.send(b'\x03\x04')
        self.assertEqual(sent(t),['safe'])

    def test_pty_paste_block_branch_summary_requires_a_saved_session(self):
        for flags,problem in ((['--no-session'],b'InMemorySession'),(['--session-id','unsaved'],b'UnsavedSession')):
            with self.subTest(problem=problem):
                with terminal(self,*flags,script={}) as t:
                    t.until(READY);t.send(paste(' '*1001+'/tree-summary id')+b'\r');t.until(b'Paste expanded');t.until(READY)
                    while t.read(.05):pass
                    t.send(b'\r');t.until(problem);t.until(READY);t.send(b'\x04')
                self.assertFalse(sent(t));self.assertIn(b'requires a saved session',t.data);self.assertNotIn(b'summary may send',t.data)

    def test_pty_paste_block_reviews_escaped_tree_id_before_navigation(self):
        import json
        from context_cases import message
        key=' x\t月\x1b]52;not-a-control\x07 '
        self.context_log([message('x',None,'user','different'),message(key,None,'user','chosen')])
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(paste(' '*1001+'/tree '+key)+b'\r')
            t.until(b'Branch ID: ');start=t.mark;t.until(b'\r\n')
            quoted=t.data[start:t.mark-2];self.assertTrue(quoted.isascii());self.assertEqual(json.loads(quoted),key)
            t.until(READY)
            while t.read(.05):pass
            t.send(b'\r');t.until(b'Draft restored');t.until(b'> chosen');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertNotIn(b'\x1b]52;',t.data)

    def test_pty_paste_block_reviews_the_exact_branch_summary_destination(self):
        from context_cases import message
        from compaction_cases import answer,summary
        base='x'*36
        for i,key in enumerate((base,base+' ')):
            name=f'paste{i}'
            rows=[answer(base,None,'other root'),message('common',None,'user','shared private text'),
                  answer(base+' ','common','shared reply'),message('old',base+' ','user','old task')]
            log=self.context_log(rows,name=name)
            with self.subTest(index=i):
                with terminal(self,'--session',name,script=dict(responses=[summary('handoff')])) as t:
                    t.until(READY);t.size(53);t.until(READY);t.send(paste(' '*1001+'/tree-summary '+key)+b'\r')
                    t.until(b'Paste expanded');t.until(READY)
                    while t.read(.05):pass
                    self.assertNotIn(b'[Summarizing',t.data)
                    t.send(b'\r');t.until(b'Branch summary saved');t.until(READY);t.send(b'\x04')
                self.assertEqual(file_rows(log)[-1]['parentId'],key)
                self.assertEqual('shared private text' in sent(t)[0],not i)
                self.assertIn(b'Branch ID: "'+key.encode()+b'"',t.data)

    def test_pty_paste_block_buffered_eof_cannot_delete_a_local_command_prefix(self):
        for key in (b'\x04',b'\x1b[100;5u',b'\x1b[27;5;100~'):
            with self.subTest(key=key):
                with terminal(self,'--no-session',term='dumb',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(b'> ');t.send(paste(' '*4200+'/tree private-id')+b'\r'+key)
                    t.until(b'[Paste expanded');t.until(b'> ')
                    while t.read(.05):pass
                    t.send(b'\r');t.until(b'> ')
                    while t.read(.05):pass
                    t.send(b'\x04')
                self.assertEqual(len(sent(t)),0);self.assertIn(b'> /tree private-id',t.data);self.assertIn(b'[Tree: InMemorySession]',t.data)

    def test_pty_paste_block_review_marks_hidden_nonblank_suffix_not_trailing_spaces(self):
        for term in ('dumb','xterm-256color'):
            for hidden in ('','private-id'):
                with self.subTest(term=term,hidden=hidden),terminal(self,'--no-session',term=term,script={}) as t:
                    t.until(b'> ');t.send(paste('/new'+' '*73+hidden+' '*1000)+b'\r\r')
                    t.until(b'[Paste expanded');t.until(b'> ');start=t.mark;t.until(b'/new')
                    if term=='dumb':
                        while t.read(.04):pass
                        end=len(t.data)
                    else:
                        t.until(b'\x1b[?25h');end=t.mark-len(b'\x1b[?25h')
                    review=bytes(t.data[start:end]).replace(b'\x1b7',b'').replace(b'\x1b8',b'')
                    self.assertEqual(review,b'/new'+(b' '*70+b'...' if hidden else b' '*73))
                    self.assertNotIn(b'New session',t.data);t.send(b'\x03\x04')

    def test_pty_paste_block_review_keeps_clipping_warnings_across_motion_and_undo(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.send(paste('/new'+' '*73+'private-id'+' '*1000)+b'\r')
            t.until(b'[Paste expanded');t.until(READY);t.until(b'...\x1b8')
            while t.read(.05):pass
            for keys in (b'\x01',b'\x1b[C\x1b[D',b'\x1b[C \x7f\x1b[D',b'x\x1f'):
                t.send(keys);t.until(READY);t.until(b'\x1b7/new');t.until(b'...\x1b8')
            t.send(b'\x05');t.until(READY+b'...');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_paste_block_dumb_review_cannot_scroll_the_command_away(self):
        with terminal(self,'--no-session',term='dumb',script={}) as t:
            t.until(b'> ');t.send(paste(' '*1001+'/compact'+' '*3000)+b'\r\r')
            t.until(b'[Paste expanded');t.until(b'> ');start=t.mark;t.until(b'/compact')
            t.send(b'\x03');t.until(b'\r\n> ')
            review=t.data[start:t.mark-len(b'\r\n> ')]
            self.assertEqual(review.rstrip(b' '),b'/compact');self.assertLessEqual(len(review),77)
            self.assertNotIn(b'\x1b',t.data);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_paste_block_narrow_reveal_requires_a_fresh_submit(self):
        with terminal(self,'--no-session',script={}) as t:
            t.until(READY);t.size(6);t.until(READY)
            t.send(paste(' '*1100+'/session')+b'\r\r');t.until(b'Paste expanded');t.until(b'/session\r\n');t.until(READY)
            t.size(80);t.until(READY);t.until(b'/session');self.assertNotIn(b'[Session:',t.data)
            t.send(b'\r');t.until(b'[Session: 0 messages');t.until(READY);t.send(b'\x04')
        self.assertFalse(sent(t));self.assertEqual(t.data.count(b'[Session:'),1)

    def test_pty_paste_block_limit_names_the_limit_and_preserves_the_draft(self):
        text='a\n'*10+'b'
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste(text)*257+b'\r');t.until(b'256 folded pastes');t.until(READY)
            t.send(b'\x7f'+paste('last')+b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),[text*255+'last'])

    def test_pty_paste_block_expanded_limit_preserves_the_rejected_draft(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(paste('x'*(8*1024*1024)));t.until(b'[paste #1 8388608 chars]',12)
            t.send(b'!\r');t.until(b'edit rejected, draft kept');t.until(b'[paste #1 8388608 chars]')
            t.send(b'\x7fok\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(sent(t),['ok'])
