"""Real PTY color replies, no host appearance, profiles or account data."""
import fcntl
import signal
import socket
import termios
import time
from completion_cases import replay_completion
from context_cases import message
from contract import CASES,Server,batch,pack
from graphics_cases import png
from paste_cases import paste,sent
from terminal_cases import READY,terminal
from transport_cases import endpoint
from transcript_cases import BEGIN,END,F6,MAIN,DOWN,conversation,returned

ON=b'\x1b[?2031h';OFF=b'\x1b[?2031l'
DA=b'\x1b[?1;2c';LIGHT=b'\x1b[?997;2n';DARK=b'\x1b[?997;1n'
QUERY=b'\x1b]10;?\x07\x1b]11;?\x07'+b''.join(b'\x1b]4;%d;?\x07'%i for i in range(16))+b'\x1b[c'
RESET=b'\x1b[0m';PROMPT=READY+RESET
INDEX=b'\x1b[1;38;5;5m';SUN=b'\x1b[1;38;5;97m';MOON=b'\x1b[1;38;5;140m'
SUN_RGB=b'\x1b[1;38;2;116;89;180m';MOON_RGB=b'\x1b[1;38;2;167;152;215m'
BLACK=b'\x1b]11;rgb:0/0/0\x07';WHITE=b'\x1b]11;#FFFFFFFFFFFF\x1b\\'


def frame(t,data):
    t.send(data);t.until(BEGIN);start=t.mark;t.until(END)
    return bytes(t.data[start:t.mark-len(END)])


def held_response(first):
    # Cancellation may close the socket before the peer writes its first byte.
    def respond(req,i):
        assert req.server.release.wait(4)
        req.reply(first if i==0 else CASES['read'][1])
    return endpoint(respond)


class ThemeCases:
    def test_pty_theme_initial_override_and_explicit_choice_never_persist(self):
        self.env.pop('NO_COLOR');home=self.user_home()
        self.manage('--set-settings','{"theme":"dark"}')
        cfg=home/'settings.json';original=cfg.read_bytes()
        with terminal(self,'--no-session','--use-theme','light',script={}) as t:
            t.until(SUN+'ρ Rho'.encode()+RESET);t.until(SUN+PROMPT)
            t.send(DARK+BLACK+DA+b'/reload\r');t.until(b'Resources reloaded');t.until(SUN+PROMPT)
            self.assertEqual(cfg.read_bytes(),original)
            t.send(b'/theme dark\r');t.until(b'Theme applied');t.until(MOON+PROMPT)
            self.manage('--set-settings','{"theme":"light"}');final=cfg.read_bytes()
            t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(MOON+PROMPT);t.send(b'\x04')
        self.assertEqual(cfg.read_bytes(),final);self.assertFalse(sent(t))
        self.assertNotIn(ON,t.data);self.assertNotIn(OFF,t.data);self.assertEqual(t.data.count(QUERY),1)

    def test_pty_theme_reload_trust_color_mode_and_automatic_detection(self):
        self.env.pop('NO_COLOR');self.env['COLORTERM']='truecolor';self.user_home()
        self.manage('--set-settings','{"theme":"light"}')
        self.manage('--approve','--set-project-settings','{"theme":"dark","terminal":{"trueColor":false}}')
        with terminal(self,'--no-session','--no-approve') as t:
            t.until(SUN_RGB+PROMPT);t.send(b'\x04')
        with terminal(self,'--no-session','--approve') as t:
            t.until(MOON+PROMPT);t.send(DA);t.until(b'\x1b[>4;2m')
            self.manage('--approve','--set-project-settings','{"theme":"light","terminal":{"trueColor":"auto"}}')
            t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(SUN_RGB+PROMPT)
            (self.wd/'.rho'/'settings.json').write_text('{"theme":"light/dark"}')
            t.send(b'/reload\r');t.until(ON);t.until(QUERY);t.until(MOON_RGB+PROMPT)
            t.send(WHITE+DA);t.until(SUN_RGB+PROMPT);t.send(b'\x04')
        self.assertEqual((t.data.count(ON),t.data.count(OFF)),(1,1))

    def test_pty_theme_setting_validation_matches_initial_reload_and_repair(self):
        self.env.pop('NO_COLOR');cfg=self.user_home()/'settings.json'
        self.manage('--set-settings','{"theme":"dark"}')
        for bad in (dict(theme=4),dict(theme='light/'),dict(theme='a/b/c'),dict(theme='x\x1b[0m'),dict(terminal=dict(trueColor='yes'))):
            self.assertIn('user settings.json',self.manage('--set-settings',pack(bad),fail=True))
            with terminal(self,'--no-session') as t:
                t.until(MOON+PROMPT);cfg.write_text(pack(bad))
                t.send(b'/reload\r');t.until(b'Reload failed: InvalidUserSettings');t.until(MOON+PROMPT)
                with terminal(self,'--no-session',status=1,error=b'user settings.json') as other:pass
                self.assertFalse(other.data)
                cfg.write_text('{"theme":"dark"}');t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(MOON+PROMPT);t.send(b'\x04')
        cfg.write_text('{"theme":"missing"}')
        with terminal(self,'--no-session') as t:
            t.until(b'Theme unavailable');t.until(INDEX+PROMPT);t.send(b'\x04')

    def test_pty_theme_escape_gap_inside_a_color_reply_keeps_draft_undo_and_request(self):
        self.env.pop('NO_COLOR')
        with Server([CASES['read'][1]]) as peer,terminal(self,'--no-session','--base-url',peer.url,'--model','m') as t:
            peer.before_body=lambda:peer.release.wait(4)
            t.until(PROMPT);t.send(b'draft'+paste('!')+WHITE[:1]);t.until(PROMPT+b'draft!')
            time.sleep(.075)  # Past ordinary Escape expiry, inside the query disambiguation window.
            t.send(WHITE[1:]+DA);t.until(SUN+PROMPT+b'draft!',1)
            t.send(b'\x1f');t.until(SUN+PROMPT+b'draft');t.send(b'\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h')
            t.send(b'\x19');self.assertTrue(peer.entered.wait(3))
            t.send(DARK);t.until(QUERY);t.send(BLACK[:1]);time.sleep(.075);t.send(BLACK[1:]+DA+b'\x1b[?7u')
            t.until(b'\x1b[>4;0m');peer.release.set();t.until('done:月'.encode());t.until(MOON+PROMPT);t.send(b'\x04')
        self.assertNotIn(b'[Cancelled]',t.data);self.assertEqual(len(peer.requests),1)

    def test_pty_theme_escape_gap_does_not_dispatch_remaining_cli_prompts(self):
        self.env.pop('NO_COLOR')
        for reply in (b'',WHITE[1:]+DA):
            with held_response(CASES['read'][1]) as peer:
                with terminal(self,'--session-id','gap'+str(len(reply)),'--base-url',peer.url,'--model','m','first','private-second') as t:
                    t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(WHITE[:1]);time.sleep(.075)
                    if reply:t.send(reply);t.until(b'\x1b[>4;2m')
                    peer.release.set()
                    if reply:t.until(b'remaining command-line prompts not sent')
                    t.until(PROMPT);t.send(b'\x04')
            self.assertEqual(len(peer.requests),1);self.assertNotIn(b'private-second',t.data)
            self.assertTrue(self.logs());self.assertTrue(all(b'private-second' not in log.read_bytes() for log in self.logs()))

    def test_pty_theme_escape_gap_holds_a_returned_write_until_cancel(self):
        self.env.pop('NO_COLOR');request=batch(('write',dict(path='cancelled',content='unexpected')))
        with held_response(request) as peer,terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
            t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(b'\x1b');time.sleep(.075);peer.release.set();t.until(PROMPT);t.send(b'\x04')
        self.assertFalse((self.wd/'cancelled').exists());self.assertEqual(len(peer.requests),1)

    def test_pty_theme_escape_before_fresh_brackets_never_submits_old_private_text(self):
        self.env.pop('NO_COLOR')
        for before,fresh in ((DA,b'[note]'),(DA,b'[?thing]'),(b'',b'[123]'),(b'',b']4;note'),(b'',b']11;text'),
                             (b'',b'[?custom]'),(b'',b'[?user]'),(b'',b'[?;cats]'),(b'',b'[?1;;2c]')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(before+b'private\x1b');t.until(PROMPT+b'private')
                time.sleep(.075);t.send(fresh+b'\r');t.until('done:月'.encode(),2);t.until(PROMPT);t.send(b'\x04')
            self.assertEqual(sent(t),[fresh.decode()])

    def test_pty_theme_partial_literal_followed_by_encoded_enter_is_not_a_report(self):
        self.env.pop('NO_COLOR')
        for prefix in (b']11;abc',b']7501;?'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'private\x1b');t.until(PROMPT+b'private')
                time.sleep(.075);t.send(prefix+b'\x1b[13u');t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
            self.assertEqual(sent(t),[prefix.decode()])

    def test_pty_theme_printable_late_report_cannot_silently_send_the_pre_escape_draft(self):
        self.env.pop('NO_COLOR')
        for suffix in (b'[?1cats]',b'[?7users]',b'[?997;2next]'):
            with terminal(self,'--no-session',script={}) as t:
                t.until(PROMPT);t.send(b'private\x1b');t.until(PROMPT+b'private')
                time.sleep(.075);t.send(suffix+b'\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_theme_ready_tree_change_owns_its_split_alt_enter(self):
        self.env.pop('NO_COLOR');log=self.context_log([message('u',None,'user','private')]);before=log.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(PROMPT);t.send(b'/tree u\r\x1b');t.until(b'Draft restored');t.until(PROMPT+b'private');t.until(b'\x1b[?25h')
            t.send(b'\r!');t.until(PROMPT+b'private!');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_theme_tree_alt_enter_queued_before_first_drain_keeps_the_restored_text(self):
        self.env.pop('NO_COLOR');log=self.context_log([message('u',None,'user','private')]);before=log.read_bytes()
        ready,child=socket.socketpair();self.env['RHO_TEST_DRAFT_FD']=str(child.fileno())
        with ready,child,terminal(self,'--session','context',script={},pass_fds=(child.fileno(),)) as t:
            ready.settimeout(3);child.close();t.until(PROMPT);t.send(b'/tree u\r\x1b');self.assertEqual(ready.recv(1),b'!')
            time.sleep(.075);t.send(b'\r');ready.sendall(b'.');t.until(b'Draft restored');t.until(PROMPT+b'private');t.until(b'\x1b[?25h')
            t.send(b'!');t.until(PROMPT+b'private!',1);t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_theme_escape_after_an_unfinished_osc_clears_the_restored_draft(self):
        self.env.pop('NO_COLOR')
        self.context_log([message('u',None,'user','private'),message('a','u','assistant','other',stopReason='stop')])
        with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'/tree u\r\x1b]7501;?');t.until(b'Draft restored');t.until(PROMPT+b'private');t.until(b'\x1b[?25h')
            t.send(b'\x1b');time.sleep(.04);t.send(b'x\r');t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
        self.assertEqual(sent(t),['x'])

    def test_pty_theme_ambiguous_menu_text_survives_encoded_enter_without_compacting(self):
        from compaction_cases import split,summary
        self.env.pop('NO_COLOR');log=self.prepare_summary(split());before=log.read_bytes()
        for suffix in (b']11;abc\x07',b']4;16;#112233\x07',b']11;#fff\x1b\\',b']11;abc',b']4;2;12',b']7501;?',b'[?custom]'):
            with replay_completion(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
                t.until(PROMPT);t.send(b'/compact\t');t.until(b'[1/1] /compact');t.send(b'\x1b')
                t.until(PROMPT+b'/compact');self.assertEqual(t.drained.recv(1),b'.')
                t.send(suffix+b'\x1b[13u');t.until(b'Ctrl+Y to confirm',2);t.until(b'/compact'+suffix.rstrip(b'\x07\x1b\\'));t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_theme_ambiguous_but_valid_reply_after_menu_cannot_confirm_an_old_command(self):
        self.env.pop('NO_COLOR')
        for reply in (b']11;#112233\x07',b']4;5;rgb:1/2/3\x1b\\',b'[?1;2c'):
            with replay_completion(self,'--no-session',script={}) as t:
                t.until(PROMPT);t.send(b'/quit\t');t.until(b'[1/1] /quit');t.send(b'\x1b');t.until(PROMPT+b'/quit')
                self.assertEqual(t.drained.recv(1),b'.');t.send(reply+b'\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_theme_empty_draft_with_undo_still_requires_review_after_ambiguous_csi(self):
        self.env.pop('NO_COLOR');log=self.context_log(conversation(1));before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'private');t.until(PROMPT+b'private');t.send(b'\x15\x1b');t.until(PROMPT)
            time.sleep(.075);t.send(b'[?1c\x1f\r');t.until(b'Ctrl+Y to confirm',2);t.until(b'private');t.until(b'\x1b[?25h')
            t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)

    def test_pty_theme_requery_does_not_reopen_keyboard_negotiation(self):
        self.env.pop('NO_COLOR')
        with replay_completion(self,'--no-session',script={}) as t:
            t.until(PROMPT);t.send(DA);t.until(b'\x1b[>4;2m');t.send(DARK);t.until(QUERY)
            t.send(b'/quit\t');t.until(b'[1/1] /quit');t.send(b'\x1b');t.until(PROMPT+b'/quit')
            self.assertEqual(t.drained.recv(1),b'.');t.send(b'[?7users]\r');t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h')
            self.assertNotIn(b'\x1b[>4;0m',t.data);self.assertIn(b'/quit[?7users]',t.data)
            t.send(DA+b'\x03\x04')
        self.assertEqual(t.data.count(b'\x1b[>4;0m'),1);self.assertFalse(sent(t))

    def test_pty_theme_da1_after_escape_expiry_still_negotiates_the_keyboard(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session','--use-theme','light') as t:
            t.until(PROMPT);t.send(b'\x1b');t.until(PROMPT)
            t.send(DA[1:]);t.until(b'\x1b[>4;2m',1);t.send(b'\x04')
        self.assertEqual(t.data.count(b'\x1b[>4;2m'),1);self.assertEqual(t.data.count(b'\x1b[>4;0m'),1)

    def test_pty_theme_keyboard_and_status_replies_cross_the_history_handoff(self):
        self.env.pop('NO_COLOR')
        for reply,marker in ((DA,b'\x1b[>4;2m'),(b'\x1b]7501;?\x07',b'state=idle:app=rho'),(b'\x1b]7501;?\x1b\\',b'state=idle:app=rho'),(WHITE,SUN+PROMPT)):
            with terminal(self,'--no-session') as t:
                t.until(PROMPT);frame(t,F6);t.send(F6+reply[:-1]);returned(t);t.send(reply[-1:]);t.until(marker,1);t.send(b'\x04')

    def test_pty_theme_ended_query_does_not_eat_literal_reply_like_text_after_escape(self):
        self.env.pop('NO_COLOR')
        for fence,fresh in ((DA,b'[?custom]'),(DA,b'[?1cats]'),(DA,b'[?7users]'),(DA,b']4;note'),(b'',b']4;note')):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(fence+b'old');t.until(PROMPT+b'old');t.send(b'\x1b');t.until(PROMPT)
                t.send(fresh+b'\r');t.until('done:月'.encode(),2);t.until(PROMPT);t.send(b'\x04')
            self.assertEqual(sent(t),[fresh.decode()])

    def test_pty_theme_same_appearance_during_pending_query_also_refreshes(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session') as t:
            t.until(PROMPT);t.send(DA+DARK);t.until(QUERY)
            t.send(BLACK+DARK+DA);t.until(QUERY,1);t.send(WHITE+DA);t.until(SUN+PROMPT);t.send(b'\x04')
        self.assertNotIn(MOON,t.data);self.assertEqual(t.data.count(QUERY),3)

    def test_pty_theme_timeout_partial_late_palette_and_duplicate_replies(self):
        self.env.pop('NO_COLOR');self.env['COLORTERM']='24bit'
        with terminal(self,'--no-session') as t:
            t.until(ON+QUERY);t.until(INDEX+PROMPT);t.send(b'draft');t.until(PROMPT+b'draft')
            time.sleep(.14)  # Beyond the color deadline. This is still the same unanswered query.
            t.send(b'\x1b]11;rgb:0/');t.send(b'0/0\x07');t.until(MOON_RGB+PROMPT+b'draft')
            t.send(WHITE+b'\x1b]10;#ffffff\x07'+b''.join(b'\x1b]4;%d;#22ff44\x07'%i for i in range(15)))
            t.send(b'!');t.until(MOON_RGB+PROMPT+b'draft!')
            accent=b'\x1b[1;38;2;34;255;68m'
            t.send(b'\x1b]4;15;#00ff00\x1b\\');t.until(accent+PROMPT+b'draft!')
            t.send(DA+DARK);t.until(QUERY);start=t.mark
            t.send(BLACK+DA);t.send(b'\x1b[?7u');t.until(b'\x1b[>4;0m')
            t.send(LIGHT);t.until(QUERY);self.assertNotIn(READY,t.data[start:t.mark])
            t.send(DA+b'?');t.until(accent+PROMPT+b'draft!?');t.send(b'\x03\x04')
        self.assertNotIn(SUN_RGB,t.data);self.assertNotIn(b'\x1b[2J',t.data)

    def test_pty_theme_scheme_fallback_superseded_fences_and_real_background_win(self):
        self.env.pop('NO_COLOR');self.env['COLORFGBG']='0;xpm;15'
        with terminal(self,'--no-session','--use-theme','light / dark') as t:
            t.until(QUERY);t.until(SUN+PROMPT)
            t.send(DARK);t.until(QUERY);t.until(MOON+PROMPT)
            t.send(LIGHT);t.until(SUN+PROMPT);start=t.mark
            t.send(BLACK+DA);t.until(QUERY);t.send(BLACK+DA+b'x');t.until(SUN+PROMPT+b'x')
            self.assertNotIn(MOON,t.data[start:t.mark]);t.send(BLACK+DA);t.until(MOON+PROMPT+b'x')
            t.send(DARK);t.until(QUERY);t.send(WHITE+DA);t.until(SUN+PROMPT+b'x')
            t.send(b'/\x03\x04')
        self.assertEqual(t.data.count(QUERY),4)

    def test_pty_theme_tab_preview_cancel_and_failed_preview_do_not_commit(self):
        self.env.pop('NO_COLOR')
        with replay_completion(self,'--no-session','--use-theme','light',script={}) as t:
            t.until(SUN+PROMPT);t.send(b'/theme \t');t.until(INDEX+PROMPT+b'[1/4] /theme system')
            t.send(DOWN);t.until(SUN+PROMPT+b'[2/4] /theme light')
            t.send(DOWN);t.until(MOON+PROMPT+b'[3/4] /theme dark')
            t.send(b'\x1b[27u');t.until(SUN+PROMPT+b'/theme ');self.assertEqual(t.drained.recv(1),b'.')
            t.send(b'd\t');t.until(MOON+PROMPT+b'[1/1] /theme dark')
            t.send(b'\x1b[27u');t.until(SUN+PROMPT+b'/theme d');self.assertEqual(t.drained.recv(1),b'.')
            t.send(b'\x03');t.until(SUN+PROMPT);t.send(b'/theme invalid');t.until(INDEX+PROMPT+b'/theme invalid')
            t.send(BLACK+DA);t.until(MOON+PROMPT+b'/theme invalid');t.send(b'\x1b');t.until(SUN+PROMPT)
            t.send(b'/theme invalid\r');t.until(b'previous selection kept');t.until(SUN+PROMPT)
            t.send(b'/theme d\t');t.until(MOON+PROMPT+b'[1/1] /theme dark');t.send(b'\t\r')
            t.until(MOON+PROMPT+b'/theme dark');self.assertEqual(t.drained.recv(1),b'.')
            self.assertNotIn(b'Theme applied',t.data);t.send(b'\r');t.until(b'Theme applied');t.until(MOON+PROMPT);t.send(b'\x04')
        self.assertFalse(sent(t));self.assertNotIn(ON,t.data)

    def test_pty_theme_recolor_only_heading_in_history_help_and_find(self):
        self.env.pop('NO_COLOR');self.context_log(conversation(10))
        with terminal(self,'--session','context','--use-theme','light/dark',script={}) as t:
            t.until(MOON+PROMPT);t.send(b'draft');t.until(PROMPT+b'draft');self.assertIn(MOON+b'History',frame(t,F6))
            for key,heading,report,style in ((b'',b'History',WHITE,SUN),(b'?',b'History keys',BLACK,MOON),(b'?',b'History',WHITE,SUN),(b'/answer',b'1/10 answer|',BLACK,MOON)):
                if key:
                    body=frame(t,key)
                    if b'Searching' in body:body=frame(t,b'')
                    self.assertIn(heading,body)
                    t.send(LIGHT if report==WHITE else DARK);t.until(QUERY)
                body=frame(t,report+DA)
                self.assertTrue(body.startswith(b'\x1b[1;1H\x1b[2K'+style+heading),body)
                self.assertEqual(body.count(b'\x1b[2K'),1);self.assertTrue(body.endswith(RESET))
            t.send(F6);returned(t)
            self.assertIn(MOON+PROMPT+b'draft',t.data[t.data.rfind(MAIN):]);t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_replies_do_not_release_find_or_change_the_restored_cursor(self):
        self.env.pop('NO_COLOR');toggle=b'\x1b[102;6u'
        with terminal(self,'--no-session',script={}) as t:
            t.until(PROMPT);t.send('草稿ab'.encode()+b'\x1b[D');draft='草稿a'.encode()+b'\x1b7b\x1b8'
            t.until(PROMPT+draft);frame(t,F6);frame(t,toggle)
            t.send(WHITE+DA+LIGHT);t.until(QUERY);t.until(END)
            t.send(BLACK+DA);t.until(END)
            self.assertIn(b'sqlite|',frame(t,toggle+b'sqlite\r'))
            t.send(F6);returned(t);self.assertIn(MOON+PROMPT+draft,t.data[t.data.rfind(MAIN):])
            t.size(3,2);t.until(b'\r\x1b[2K>'+RESET);t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_color_change_does_not_reupload_or_move_an_image(self):
        self.env.pop('NO_COLOR');self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        self.context_log([message('u',None,'user',[png(72,72)])])
        with terminal(self,'--session','context') as t:
            t.until(PROMPT);frame(t,F6);self.assertIn(b'f=100,a=T',frame(t,b'\r'))
            changed=frame(t,WHITE+DA);self.assertIn(SUN_RGB+b'Message',changed)
            self.assertNotIn(b'\x1b_G',changed);self.assertNotIn(b'\x1b[2J',changed)
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(t.data.count(b'd=I,a=d'),1)

    def test_pty_theme_permission_keyboard_and_program_status_are_independent(self):
        self.env.pop('NO_COLOR');op=batch(('write',dict(path='approved',content='once')))
        with terminal(self,'--no-session',script=dict(responses=[op,CASES['read'][1]]),controlling=True) as t:
            t.until(PROMPT);t.send(b'\x1b]7501;?\x1b\\go\r');_,code=t.challenge();start=t.mark
            t.send(code[:3]+WHITE+DA+code[3:]+b'\r');t.until(b'Allowed once')
            self.assertNotIn(READY,t.data[start:t.mark]);t.until('done:月'.encode());t.until(SUN+PROMPT);t.send(b'\x04')
        self.assertEqual((self.wd/'approved').read_text(),'once');self.assertIn(b'state=clear:app=rho',t.data)

    def test_pty_theme_ambiguous_escape_invalidates_a_typed_permission(self):
        self.env.pop('NO_COLOR');op=batch(('write',dict(path='never',content='no')))
        with terminal(self,'--no-session',script=dict(responses=[op,CASES['read'][1]]),controlling=True) as t:
            t.until(PROMPT);t.send(b'go\r');_,code=t.challenge()
            t.send(code+WHITE[:1]);t.until(b'*'*8);time.sleep(.075);t.send(WHITE[1:]+DA+b'\r')
            t.until(b'[Denied]');t.until(PROMPT);t.send(b'\x04')
        self.assertFalse((self.wd/'never').exists());self.assertNotIn(b'[Allowed once]',t.data)

    def test_pty_theme_interrupt_drops_unrelated_incomplete_osc_but_finishes_solicited_colors(self):
        self.env.pop('NO_COLOR')
        for prefix,tail,again in ((b'\x1b]0;',b'',False),(b'\x1b]11;not-rgb',b'',False),
                                  (DA+b'\x1b]11;',b'',False),(b'\x1b]11;',b'',True),
                                  (DA+b'\x1b[?42;',b'',False),(b'\x1b[?1:',b'',False),(b'\x1b]4;16;',b'',False),
                                  (b'\x1b]11;rgb:f/',b'f/f\x07'+DA,False)):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'old'+prefix);t.until(PROMPT+b'old')
                for _ in range(2 if again else 1):
                    t.proc.send_signal(signal.SIGINT);t.until(PROMPT)
                t.send(tail+b'hello\r')
                if tail:
                    t.until(b'Ctrl+Y to confirm');t.until(b'\x1b[?25h');t.send(b'\x19')
                t.until('done:月'.encode(),1);t.until((SUN if tail else INDEX)+PROMPT);t.send(b'\x04')
            self.assertEqual(sent(t),['hello'])

    def test_pty_theme_interrupted_report_replays_only_post_signal_text_on_mismatch(self):
        self.env.pop('NO_COLOR')
        for prefix in (DA+b'\x1b[?997;', b'\x1b]11;rgb:f', b'\x1b]4;5;rgb:a',b'\x1b]7501;?'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'old'+prefix);t.until(PROMPT+b'old')
                t.proc.send_signal(signal.SIGINT);t.until(PROMPT);t.send(b'/');t.send(b'tree private-id\r')
                if b'rgb:' in prefix:
                    t.until(b'Ctrl+Y to confirm: built-in command');t.until(b'\x1b[?25h');t.send(b'\x19')
                t.until(b'InMemorySession',1);t.until(PROMPT);t.send(b'\x04')
            self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_theme_signal_mid_late_osc_does_not_prefix_the_next_local_command(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'\x1b');t.until(PROMPT);t.send(b']11;rgb:')
            deadline=time.monotonic()+2
            while fcntl.ioctl(t.slave,termios.FIONREAD,b'\0'*4)!=b'\0'*4:
                self.assertLess(time.monotonic(),deadline);time.sleep(.001)
            t.proc.send_signal(signal.SIGINT);t.until(PROMPT);t.send(b'f/f/f\x07'+DA+b'/tree private-id\r')
            t.until(b'Ctrl+Y to confirm: built-in command',2);t.until(b'\x1b[?25h');t.send(b'\x19');t.until(b'InMemorySession');t.until(SUN+PROMPT);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_expired_post_signal_prefix_never_sends_a_mangled_command(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(DA+b'old\x1b[?997;');t.until(PROMPT+b'old')
            t.proc.send_signal(signal.SIGINT);t.until(PROMPT);t.send(b'2');t.until(PROMPT+b'2')
            t.send(b'n/tree private-id\r');t.until(b'Ctrl+Y to confirm',2);t.until(b'2n/tree private-id');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_signal_before_paste_introducer_does_not_lose_esc_to_an_osc(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'old\x1b]11;\x1b');t.until(PROMPT+b'old')
            t.proc.send_signal(signal.SIGINT);t.until(PROMPT);t.send(b'[200~private\r/quit\r\x1b[201~')
            t.until(b'edit rejected',2);t.until(PROMPT);t.send(b'\x04')
        self.assertFalse(sent(t));self.assertNotIn(b'[working',t.data)

    def test_pty_theme_interrupted_st_also_owns_a_split_arrow_key(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'old\x1b]11;\x1b');t.until(PROMPT+b'old');t.proc.send_signal(signal.SIGINT);t.until(PROMPT)
            t.send(b'[D/tree private-id\r');t.until(b'InMemorySession',1);t.until(PROMPT);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_late_st_terminator_cannot_cancel_the_guard_or_prefix_the_next_command(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'old\x1b]11;');t.until(PROMPT+b'old');t.proc.send_signal(signal.SIGINT);t.until(PROMPT)
            t.send(b'#ffffff\x1b');time.sleep(.4);t.send(b'\\'+DA+b'/tree private-id\r')
            t.until(b'Ctrl+Y to confirm: built-in command',2);t.until(b'\x1b[?25h');t.send(b'\x19');t.until(b'InMemorySession');t.until(SUN+PROMPT);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_late_st_after_a_pause_before_esc_still_belongs_to_the_osc(self):
        self.env.pop('NO_COLOR')
        for interrupted in (True,False):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT)
                if interrupted:
                    t.send(b'old\x1b]11;');t.until(PROMPT+b'old');t.proc.send_signal(signal.SIGINT);t.until(PROMPT)
                else:
                    t.send(b'old\x1b');t.until(PROMPT+b'old');time.sleep(.075);t.send(b']11;')
                t.send(b'#ffffff');time.sleep(.4);t.send(b'\x1b');time.sleep(.075);t.send(b'\\'+DA+b'/tree private-id\r')
                t.until(b'Ctrl+Y to confirm: built-in command',2);t.until(b'\x1b[?25h');t.send(b'\x19');t.until(b'InMemorySession');t.until(SUN+PROMPT);t.send(b'\x04')
            self.assertFalse(sent(t))

    def test_pty_theme_unconfirmed_report_ending_in_escape_cannot_release_a_write(self):
        self.env.pop('NO_COLOR');request=batch(('write',dict(path='cancelled',content='unexpected')))
        with held_response(request) as peer,terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
            t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(b'\x1b');time.sleep(.075);t.send(b']11;\x1b')
            peer.release.set();t.until(PROMPT);t.send(b'\x04')
        self.assertFalse((self.wd/'cancelled').exists());self.assertEqual(len(peer.requests),1)

    def test_pty_theme_partial_report_survives_signal_return_from_history_and_late_st(self):
        self.env.pop('NO_COLOR')
        for delay in (.075,.4):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'private');t.until(PROMPT+b'private');frame(t,F6+b'\x1b]11;')
                t.proc.send_signal(signal.SIGINT);returned(t);t.send(b'#ffffff');time.sleep(.4)
                t.send(b'\x1b');time.sleep(delay);t.send(b'\\'+DA);t.until(SUN+PROMPT+b'private',1)
                t.send(b'/tree private-id\r');t.until(b'Ctrl+Y to confirm');t.until(b'private/tree private-id');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_theme_escape_after_an_empty_color_value_cancels_before_a_write(self):
        self.env.pop('NO_COLOR');request=batch(('write',dict(path='cancelled',content='unexpected')))
        with held_response(request) as peer,terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
            t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(b'\x1b]11;');time.sleep(.04);t.send(b'\x1b')
            time.sleep(.075);peer.release.set();t.until(PROMPT)
            self.assertFalse((self.wd/'cancelled').exists());t.send(b'\x04')
        self.assertEqual(len(peer.requests),1)

    def test_pty_theme_main_screen_split_st_never_sends_an_old_draft(self):
        self.env.pop('NO_COLOR')
        for delay in (.075,.4):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'private'+WHITE[:-2]);t.until(PROMPT+b'private');t.send(b'\x1b');time.sleep(delay)
                t.send(b'\\'+DA);t.until(SUN+PROMPT+b'private');t.send(b'alpha\r');t.until(b'Ctrl+Y to confirm',2)
                t.until(b'privatealpha');t.until(b'\x1b[?25h');t.send(b'\x03\x04')
            self.assertFalse(sent(t))

    def test_pty_theme_valid_color_with_no_terminator_cannot_release_a_write(self):
        self.env.pop('NO_COLOR');request=batch(('write',dict(path='cancelled',content='unexpected')))
        with held_response(request) as peer,terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
            t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(WHITE[:-1]);time.sleep(.075);peer.release.set()
            t.until(PROMPT);self.assertFalse((self.wd/'cancelled').exists());t.send(b'\\'+DA);t.until(SUN+PROMPT);t.send(b'\x04')
        self.assertEqual(len(peer.requests),1)

    def test_pty_theme_timed_out_st_cancels_a_run_only_once_and_keeps_undo(self):
        self.env.pop('NO_COLOR')
        with Server(['']) as peer,terminal(self,'--no-session','--base-url',peer.url,'--model','m','go') as t:
            t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(b'draft'+paste('!')+WHITE[:-1])
            t.until(b'[Cancelled]');t.until(PROMPT+b'draft!');peer.release.set()
            t.send(b'x');t.until(PROMPT+b'draft!x',1);t.send(b'\x1f');t.until(PROMPT+b'draft!')
            t.send(b'\x1f\x01');t.until(PROMPT+b'\x1b7draft\x1b8');t.send(b'\x03\x04')
        self.assertEqual(len(peer.requests),1)

    def test_pty_theme_ctrl_c_inside_a_pending_report_stops_a_write(self):
        self.env.pop('NO_COLOR');request=batch(('write',dict(path='cancelled',content='unexpected')))
        for prefix,suffix in ((WHITE[:-2],b'\x07'),(b'\x1b]11;rgb:',b'f/f/f\x1b\\'),(b'\x1b[?997;',b'2n')):
            with held_response(request) as peer:
                with terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
                    t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(prefix+b'\x03'+suffix+DA);t.until(b'\x1b[>4;2m')
                    peer.release.set();t.until(PROMPT);self.assertFalse((self.wd/'cancelled').exists());t.send(b'x\x01');t.until(PROMPT+b'\x1b7x\x1b8');t.send(b'\x03\x04')
            self.assertEqual(len(peer.requests),1)

    def test_pty_theme_ctrl_c_during_tentative_reply_cannot_prefix_a_local_command(self):
        self.env.pop('NO_COLOR')
        for delay in (.075,.25):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'old\x1b');t.until(PROMPT+b'old');time.sleep(delay)
                t.send(b']11;rgb:f/\x03f/f\x07'+DA+b'/tree private-id\r')
                t.until(b'InMemorySession',1);t.until(SUN+PROMPT);t.send(b'\x04')
            self.assertFalse(sent(t))

    def test_pty_theme_ctrl_c_does_not_turn_literal_backslash_into_compaction(self):
        from compaction_cases import split,summary
        self.env.pop('NO_COLOR');log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(PROMPT);t.send(b'old'+WHITE[:-1]+b'\x03');t.until(PROMPT);time.sleep(.075)
            t.send(b'\\/compact\r');t.until(b'Ctrl+Y to confirm: summary',2);t.until(b'\x1b[?25h');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(DA+b'\x1b]0;\x1b\x03');t.until(PROMPT);t.send(b'\\/compact\r');t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
        self.assertEqual(sent(t),[r'\/compact'])

    def test_pty_theme_external_interrupt_in_st_does_not_convert_a_literal_into_compaction(self):
        from compaction_cases import split,summary
        self.env.pop('NO_COLOR');log=self.prepare_summary(split());before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[summary('memo')]*2)) as t:
            t.until(PROMPT);t.send(b'old'+WHITE[:-1]);t.until(PROMPT+b'old');t.proc.send_signal(signal.SIGINT);t.until(PROMPT)
            t.send(b'\\/compact\r');t.until(b'Ctrl+Y to confirm: summary',2);t.until(b'\x1b[?25h');t.send(b'\x03\x04')
        self.assertFalse(sent(t));self.assertEqual(log.read_bytes(),before)
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(DA+b'old\x1b]0;\x1b');t.until(PROMPT+b'old');t.proc.send_signal(signal.SIGINT);t.until(PROMPT)
            t.send(b'\\/compact\r');t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
        self.assertEqual(sent(t),[r'\/compact'])

    def test_pty_theme_raw_interrupt_in_st_discards_the_split_arrow_not_the_command(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(WHITE[:-1]+b'\x03');t.until(PROMPT);t.send(b'[D/tree private-id\r')
            t.until(b'InMemorySession',1);t.until(PROMPT);t.send(b'\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_encoded_ctrl_c_never_releases_a_color_reply_as_a_prompt_prefix(self):
        self.env.pop('NO_COLOR')
        report=b'\x1b]11;rgb:f/f/f\x07'
        for key in (b'\x1b[99;5u',b'\x1b[27;5;99~',b'\x1b[99;5:1u\x1b[99;5:3u'):
            for prefix,tail,delay in ((report[:2],report[2:],0),(report[:11],report[11:],0),
                                      (report[:11],report[11:],.075),(b'\x1b]11;rgb:ffff/ffff/f',b'fff\x07',.075)):
                with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                    t.until(PROMPT);t.send(b'old'+prefix);t.until(PROMPT+b'old')
                    t.send(key[:1]);time.sleep(delay)
                    for b in key[1:]:t.send(bytes([b]))
                    t.until(PROMPT);t.send(tail+DA+b'/tree private-id\r');t.until(b'InMemorySession',1);t.until(SUN+PROMPT);t.send(b'\x04')
                self.assertFalse(sent(t))

    def test_pty_theme_delayed_encoded_interrupt_stops_write_and_keeps_reply_out_of_draft(self):
        self.env.pop('NO_COLOR');request=batch(('write',dict(path='cancelled',content='unexpected')))
        kitty=b'\x1b[99;5:1u\x1b[99;5:3u'
        for key in (b'\x1b[99;5u',b'\x1b[27;5;99~',kitty):
            with held_response(request) as peer,terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
                t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(b'draft\x1b]11;rgb:ffff/ffff/f'+key[:1])
                time.sleep(.075);t.send(key[1:]+b'fff\x07'+DA);t.until(b'\x1b[>4;2m');peer.release.set()
                t.until(SUN+PROMPT+b'draft');t.send(b'x\x01');t.until(PROMPT+b'\x1b7draftx\x1b8');t.send(b'\x03\x04')
            self.assertFalse((self.wd/'cancelled').exists());self.assertEqual(len(peer.requests),1)
            with held_response(request) as peer,terminal(self,'--no-session','--allow-effects','write','--base-url',peer.url,'--model','m','go') as t:
                t.until(b'[working');self.assertTrue(peer.entered.wait(3));t.send(b'draft'+WHITE[:-1]+key+WHITE[-1:]+DA)
                t.until(b'\x1b[>4;2m');peer.release.set()
                t.until(SUN+PROMPT+b'draft');t.send(b'x\x01');t.until(PROMPT+b'\x1b7draftx\x1b8');t.send(b'\x03\x04')
            self.assertFalse((self.wd/'cancelled').exists());self.assertEqual(len(peer.requests),1)

    def test_pty_theme_ctrl_c_after_report_escape_leaves_history_and_keeps_draft(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script={}) as t:
            t.until(PROMPT);t.send(b'private');t.until(PROMPT+b'private');frame(t,F6)
            t.send(b'\x1b');time.sleep(.075);t.send(b'\x03');returned(t)
            t.send(WHITE[1:]+DA);t.until(SUN+PROMPT+b'private');t.send(b'x\x03\x04')
        self.assertFalse(sent(t))

    def test_pty_theme_ctrl_c_does_not_turn_an_osc_body_into_editor_actions(self):
        self.env.pop('NO_COLOR')
        for prefix in (b'\x1b]0;',b'\x1b]11;#ff',b'\x1b]4;99;'):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(PROMPT);t.send(b'old'+prefix+b'\x03private\r/quit\r\x07'+DA+b'hello\r')
                t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
            self.assertEqual(sent(t),['hello'])

    def test_pty_theme_unrelated_osc_after_da1_does_not_own_future_escape_or_backslash(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(DA+b'private');t.until(PROMPT+b'private');frame(t,F6+b'\x1b]0;')
            t.proc.send_signal(signal.SIGINT);returned(t);t.send(b'\x1b');t.until(PROMPT,1)
            t.send(b'\\alpha\r');t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
        self.assertEqual(sent(t),[r'\alpha'])

    def test_pty_theme_malformed_unrequested_and_pasted_reports_are_not_commands(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(PROMPT);t.send(b'\x1b]11;#ffffff'+b' '*150+b'\x07\x1b]11;#fff\x07\x1b[?997;3n'+DA)
            t.send(WHITE+b'x');t.until(INDEX+PROMPT+b'x')
            raw=(WHITE+LIGHT).decode();t.send(paste(raw));t.until(INDEX+PROMPT+b'x?]11;#FFFFFFFFFFFF')
            t.send(b'\r');t.until('done:月'.encode());t.until(PROMPT);t.send(b'\x04')
        self.assertEqual(sent(t),['x'+raw]);self.assertEqual(t.data.count(QUERY),1);self.assertNotIn(WHITE,t.data)

    def test_pty_theme_suspend_shutdown_and_early_error_release_notifications(self):
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',status=143) as t:
            t.until(ON+QUERY);t.until(PROMPT);t.send(b'copy'+WHITE+DA);t.until(SUN+PROMPT+b'copy')
            t.send(b'\x1a');t.stopped();self.assertEqual(termios.tcgetattr(t.slave),t.original);t.until(OFF)
            t.proc.send_signal(signal.SIGCONT);t.until(ON+QUERY);t.until(INDEX+PROMPT+b'copy')
            t.send(BLACK+DA);t.until(MOON+PROMPT+b'copy');t.proc.send_signal(signal.SIGTERM)
        self.assertEqual((t.data.count(ON),t.data.count(OFF)),(2,2));self.assertTrue(t.data.endswith(RESET))
        for script,status in ((dict(exit_on_bind=True),73),(dict(fail_on_bind=1),1)):
            with terminal(self,'--no-session',script=script,status=status) as t:pass
            self.assertEqual((t.data.count(ON),t.data.count(OFF)),(1,1));self.assertTrue(t.data.endswith(RESET))

    def test_pty_theme_disabled_dumb_and_noninteractive_paths(self):
        with terminal(self,'--no-session','--use-theme','system') as t:
            t.until(READY);t.send(b'/theme dark\r');t.until(b'terminal color disabled');t.until(READY);t.send(b'\x04')
        self.assertNotIn(QUERY,t.data);self.assertNotIn(ON,t.data);self.assertNotIn(b'\x1b[1;',t.data)
        self.env.pop('NO_COLOR')
        with terminal(self,'--no-session',term='dumb') as t:
            t.until(b'> ');t.send(b'\x04')
        self.assertNotIn(b'\x1b',t.data)
        for args,err in ((['--use-theme','a/'],b'InvalidTheme'),(['--theme','dark'],b'ResourceLoadingNotAvailable'),
                         (['--use-theme','dark','-p','hello'],b'ThemeRequiresInteractiveMode')):
            with terminal(self,*args,status=1,error=err) as t:pass
            self.assertFalse(t.data)
