"""Black-box macOS PTYs. The parent's terminal is never changed."""
import base64
import contextlib
import hashlib
import fcntl
import json
import os
import pty
import re
import select
import signal
import struct
import subprocess as sp
import sys
import tempfile
import termios
import time

from contract import CASES,Server,batch,pack,stream

READY=b'\r\x1b[2K> '
ENTER=b'\x1b[?2004h'
LEAVE=b'\x1b[?2004l'


class Screen:
    def __init__(self,master,slave,proc):
        self.master,self.slave,self.proc=master,slave,proc
        self.data=bytearray()
        self.mark=0

    def send(self,raw):
        while raw:
            assert select.select([],[self.master],[],4)[1]
            raw=raw[os.write(self.master,raw):]

    def read(self,timeout=0):
        if not select.select([self.master],[],[],timeout)[0]: return False
        data=os.read(self.master,65536)
        if not data: return False
        self.data.extend(data)
        return True

    def until(self,marker,timeout=5):
        end=time.monotonic()+timeout
        while self.data.find(marker,self.mark)<0:
            if time.monotonic()>=end or not self.read(max(0,end-time.monotonic())):
                raise AssertionError((marker,self.data[-400:],self.proc.poll()))
        self.mark=self.data.find(marker,self.mark)+len(marker)

    def challenge(self):
        self.until(b'Enter alone denies: ')
        operation,code=re.findall(rb'\r\n(\{"tool":[^\r\n]+\})\r\nCheck the full request[^\r\n]+\r\nAllow once: type ([0-9a-f]{8}) then Enter',self.data[:self.mark])[-1]
        assert operation.isascii() and b'\x1b' not in operation
        return json.loads(operation),code

    def size(self,cols,rows=24):
        fcntl.ioctl(self.slave,termios.TIOCSWINSZ,struct.pack('HHHH',rows,cols,0,0))
        self.proc.send_signal(signal.SIGWINCH)

    def stopped(self):
        end=time.monotonic()+5
        while time.monotonic()<end:
            pid,status=os.waitpid(self.proc.pid,os.WUNTRACED|os.WNOHANG)
            if pid:
                assert os.WIFSTOPPED(status), status
                return
            time.sleep(.01)
        raise AssertionError('did not release terminal and stop')


def owner(argv):
    # Do not run a preexec_fn in the multi-threaded HTTP test process.
    claim='import os,sys,termios,fcntl; os.setsid(); fcntl.ioctl(0,termios.TIOCSCTTY,0); os.tcsetpgrp(0,os.getpgrp()); os.execv(sys.argv[1],sys.argv[1:])'
    return [sys.executable,'-I','-S','-c',claim,*argv]


@contextlib.contextmanager
def terminal(case,*args,script=None,status=0,term='xterm-256color',error=None,controlling=False,pass_fds=(),stderr_fd=None):
    master,slave=pty.openpty()
    try:
        fcntl.ioctl(slave,termios.TIOCSWINSZ,struct.pack('HHHH',24,80,0,0))
        before=termios.tcgetattr(slave)
        with tempfile.TemporaryFile() as trace, tempfile.TemporaryFile() as err:
            env=dict(case.env,TERM=term)
            exe=case.app
            if script is not None:
                case.script.write_text(pack({'responses':[],**script}))
                exe=case.replay_app
                env['RHO_TEST_TRACE_FD']=str(trace.fileno())
            argv=[exe,*args]
            with sp.Popen(owner(argv) if controlling else argv,stdin=slave,stdout=slave,stderr=err if stderr_fd is None else stderr_fd,env=env,cwd=case.wd,
                          pass_fds=(trace.fileno(),*pass_fds)) as proc:
                screen=Screen(master,slave,proc)
                screen.original=before
                try:
                    yield screen
                    # Darwin drains the session leader's PTY on exit, then revokes the slave.
                    # Non-leader lifecycle tests below keep the slave usable for tcgetattr.
                    if controlling:
                        screen.until(LEAVE)
                        while screen.read(.05): pass
                    code=proc.wait(5)
                    while screen.read(): pass
                    err.seek(0);errors=err.read();screen.errors=errors
                    case.assertEqual(code,status,(errors,screen.data[-500:]))
                    if error: case.assertIn(error,errors)
                    elif status==0: case.assertFalse(errors)
                    if not controlling: case.assertEqual(termios.tcgetattr(slave),before)
                    trace.seek(0);screen.trace=list(map(json.loads,trace))
                finally:
                    if proc.poll() is None:
                        proc.send_signal(signal.SIGCONT)
                        proc.terminate()
                        if controlling:
                            until=time.monotonic()+3
                            while time.monotonic()<until and proc.poll() is None: screen.read(.05)
                        try: proc.wait(3)
                        except sp.TimeoutExpired: proc.kill()
    finally:
        os.close(master);os.close(slave)


class HeadlessCases:
    def test_headless_pty_requires_mode_without_querying_terminal(self):
        with terminal(self,status=1,error=b'headless build') as term: pass
        self.assertFalse(term.data)
        with terminal(self,'--list-sessions') as listing: pass
        self.assertFalse(listing.data)
        with terminal(self,'--trust-project','status') as status: pass
        self.assertEqual(status.data,b'undecided\r\n')
        binary=self.app.read_bytes()
        for token in (ENTER,b'Ctrl+C to cancel',b'CFStringGetRangeOfComposedCharactersAtIndex'):
            self.assertNotIn(token,binary)
        with terminal(self,'--no-session','-p','test',script=dict(responses=[CASES['read'][1]])) as term: pass
        self.assertEqual(term.data,'done:月\r\n'.encode())


def statuses(t):
    values=re.findall(rb'\x1b\]7501;([^\x1b]+)\x1b\\',t.data)
    return [dict(pair.split('=',1) for pair in body.decode().split(':')) for body in values if body!=b'?']


def commands(t,token):
    result=[]
    for body,mac in re.findall(rb'\x1b\]7577;([^\x1b]+):mac=([0-9a-f]{64})\x1b\\',t.data):
        assert len(body)+len(mac)+len(b'\x1b]7577;:mac=\x1b\\')<=2048
        assert hashlib.sha256(body+b':'+token.encode()).hexdigest()==mac.decode()
        fields=dict(part.split('=',1) for part in body.decode().split(':'))
        assert int(fields['pid'])==t.proc.pid and abs(time.time()-int(fields['time']))<60
        if 'clear' in fields:
            assert fields['clear']=='1'
            result.append(None)
        else:
            result.append((base64.b64decode(fields['cwd']).decode(),[base64.b64decode(s).decode() for s in fields['argv'].split(',')]))
    return result


class TerminalCases:
    def test_pty_tree_selects_a_draft_without_submission_and_replaces_resume_after_commit(self):
        from context_cases import message
        token='synthetic-terminal-key'
        self.env['OSC7577_TOKEN']=token
        rows=[message('user',None,'user','old draft'),message('reply','user','assistant','other',provider='local',model='m',stopReason='stop')]
        src=self.context_log(rows);before=src.read_bytes()
        with terminal(self,'--session','context','--base-url','http://127.0.0.1:8001/v1',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);self.assertIsNotNone(commands(t,token)[0])
            t.send(b'/tree\r');t.until(b'* reply  assistant  <- user');t.until(READY)
            t.send(b'/tree missing\r');t.until(b'Tree: EntryNotFound');t.until(READY)
            t.send(b'/tree user\r\r');t.until(b'Draft restored');t.until(b'> old draft')
            self.assertEqual(src.read_bytes(),before);self.assertIsNone(commands(t,token)[-1])
            t.send(b' changed\r');t.until('done:月'.encode());t.until(READY)
            self.assertIsNotNone(commands(t,token)[-1]);t.send(b'\x04')
        request,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual([m['content'][0]['text'] for m in request['messages'] if m['role']=='user'],['old draft changed'])
        self.assertTrue(src.read_bytes().startswith(before))
        self.assertIsNone(json.loads(src.read_bytes()[len(before):].splitlines()[0])['parentId'])

    def test_pty_tree_interrupt_and_queued_enter_across_reads_preserve_original_crlf(self):
        from context_cases import message
        rows=[dict(type='custom',id='meta',parentId=None,data='x'*(12*1048576)),
              message('draft','meta','user','a\r\nb'),message('answer',None,'assistant','prior',stopReason='stop')]
        src=self.context_log(rows);before=src.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/tree draft\r');t.until(b'[Selecting branch');t.send(b'\x03')
            t.until(b'[Cancelled]');t.until(READY);t.send(b'/tree\r');t.until(b'* answer  assistant');t.until(READY)
            t.send(b'/tree draft\r');t.until(b'[Selecting branch');t.send(b'\r\x1b[13u')
            t.until(b'Draft restored');t.until(READY);t.until('a↵b'.encode())
            t.size(6);t.until(READY);t.until('↵b'.encode())
            t.send(b'\x01');t.until(READY);t.until('a↵'.encode())
            self.assertNotIn('a?↵'.encode(),t.data)
            while t.read(.06): pass
            self.assertEqual(src.read_bytes(),before)
            t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        request,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(request['messages'][-1]['content'][0]['text'],'a\r\nb')

    def test_pty_tree_alt_enter_split_around_display_cannot_submit(self):
        from context_cases import message
        log=self.context_log([message('u',None,'user','draft'),message('a','u','assistant','done',stopReason='stop')])
        before=log.read_bytes()
        with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/tree u\r\x1b');t.until(b'Draft restored');t.until(b'> draft')
            time.sleep(.08);t.send(b'\r')
            while t.read(.08): pass
            self.assertEqual(log.read_bytes(),before)
            t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        req,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(req['messages'][-1]['content'][0]['text'],'draft!')

    def test_pty_tree_escape_after_an_unfinished_osc_stays_on_its_own_side_of_handoff(self):
        from context_cases import message
        log=self.context_log([message('u',None,'user','private draft'),message('a','u','assistant','other',stopReason='stop')])
        before=log.read_bytes()
        for prefix,tail in [(b'\x1b]7501;?\x1b',b'[13u'),(b'\x1b]7501;?',b'\x1b[117;5u\r')]:
            with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree u\r'+prefix);t.until(b'Draft restored');t.until(b'> private draft')
                time.sleep(.06);t.send(tail)
                while t.read(.05): pass
                self.assertEqual(log.read_bytes(),before);t.send(b'\x03\x04')
            self.assertFalse([e for e in t.trace if e['type']=='request'])

    def test_pty_tree_fresh_escape_after_osc_expires_before_new_text(self):
        from context_cases import message
        self.context_log([message('u',None,'user','private draft'),message('a','u','assistant','other',stopReason='stop')])
        for fresh in ('double','expired','control','backslash'):
            with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree u\r\x1b]7501;?');t.until(b'Draft restored');t.until(b'> private draft')
                time.sleep(.06)
                if fresh=='double': t.send(b'\x1b\x1b[Cx\r')
                elif fresh=='control': t.send(b'\x1b\x01x\r')
                else: t.send(b'\x1b');time.sleep(.1);t.send(b'\\alpha\r' if fresh=='backslash' else b'x\r')
                t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            req,=[e['body'] for e in t.trace if e['type']=='request']
            self.assertEqual(req['messages'][-1]['content'][0]['text'],r'\alpha' if fresh=='backslash' else 'x')

    def test_pty_tree_edit_controls_do_not_expose_an_old_osc_body(self):
        from context_cases import message
        self.context_log([message('u',None,'user','private draft'),message('a','u','assistant','other',stopReason='stop')])
        for clear in (b'\x15',b'\x03',b'\x01\x0b'):
            with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree u\r\x1b]7501;?');t.until(b'Draft restored');t.until(b'> private draft')
                time.sleep(.06);t.send(clear+b'old body\r\x1b[200~x\x1b[201~\r')
                t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            req,=[e['body'] for e in t.trace if e['type']=='request']
            self.assertEqual(req['messages'][-1]['content'][0]['text'],'x')

    def test_pty_tree_history_and_undo_after_old_osc_use_the_visible_draft(self):
        from context_cases import message
        self.context_log([message('u',None,'user','private draft')])
        for keys,want in [(b'\x10','publicx'),(b'\x10\x0e','private draftx'),(b'\x15\x1f','private draftx')]:
            with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]]*2)) as t:
                t.until(READY);t.send(b'public\r');t.until('done:月'.encode());t.until(READY)
                t.send(b'/tree u\r\x1b]7501;?');t.until(b'Draft restored');t.until(b'> private draft')
                time.sleep(.06);t.send(keys+b'old body\r\x1b[200~x\x1b[201~\r')
                t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            requests=[e['body'] for e in t.trace if e['type']=='request']
            self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in requests],['public',want])

    def test_pty_tree_stale_sequence_cannot_swallow_a_new_clear(self):
        from context_cases import message
        rows=[message('u',None,'user','private draft'),message('a','u','assistant','other',stopReason='stop')]
        log=self.context_log(rows);before=log.read_bytes()
        for suffix,key in [(b'\x1b',b'\x1b[117;5u'),(b'\x1b',b'\x15'),(b'\x1b[13;',b'\x1b[27;5;117~')]:
            with terminal(self,'--session','context',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'/tree u\r'+suffix);t.until(b'Draft restored');t.until(b'> private draft')
                time.sleep(.06);t.send(key+b'\r');t.until(READY)
                while t.read(.05): pass
                self.assertEqual(log.read_bytes(),before);t.send(b'\x04')
            self.assertFalse([e for e in t.trace if e['type']=='request'])

    def test_pty_branch_summary_keyword_in_an_id_is_never_an_opt_in(self):
        from context_cases import message
        rows=[message('x',None,'user','wrong'),message('--summarize x',None,'user','correct'),message('old',None,'user','old task')]
        src=self.context_log(rows);before=src.read_bytes()
        with terminal(self,'--session','context',script={}) as t:
            t.until(READY);t.send(b'/tree --summarize x\r');t.until(b'Draft restored');t.until(b'> correct');t.send(b'\x03\x04')
        self.assertFalse([e for e in t.trace if e['type']=='request'])
        self.assertEqual(before,src.read_bytes())

    def test_pty_branch_summary_preserves_leading_and_trailing_spaces_in_ids(self):
        from context_cases import message
        from compaction_cases import answer,summary
        for name,key in [('leading',' x'),('trailing','x ')]:
            rows=[answer('x',None,'different root'),message('common',None,'user','shared private text'),
                  answer(key,'common','shared reply'),message('old',key,'user','old task')]
            log=self.context_log(rows,name=name)
            with terminal(self,'--session',name,script=dict(responses=[summary('handoff')])) as t:
                t.until(READY);t.send(b'/tree-summary '+key.encode()+b'\r');t.until(b'Branch summary saved');t.until(READY);t.send(b'\x04')
            req,=[pack(r['body']) for r in t.trace if r['type']=='request']
            self.assertNotIn('shared private text',req);self.assertNotIn('shared reply',req)
            self.assertEqual(json.loads(log.read_bytes().splitlines()[-1])['parentId'],key)

    def test_pty_branch_summary_leaves_draft_unsent(self):
        from branch_summary_cases import siblings
        from compaction_cases import summary
        src=self.context_log(siblings())
        with terminal(self,'--session','context',script=dict(responses=[summary('handoff')])) as t:
            t.until(READY);t.send(b'/tree-summary target\r')
            t.until(b'Summarizing branch');t.until(b'Branch summary saved');t.until(b'Draft restored');t.until(b'> destination question')
            t.send(b'\x03\x04')
        req,=[pack(r['body']) for r in t.trace if r['type']=='request']
        self.assertIn('old task',req);self.assertNotIn('destination question',req)
        saved=json.loads(src.read_bytes().splitlines()[-1])
        self.assertEqual((saved['type'],saved['parentId']),('branch_summary','shared'))

    def test_pty_compact_does_not_present_missing_totals_as_zero(self):
        from compaction_cases import split
        src=self.prepare_summary(split()[:3]);prior=src.read_bytes()
        partial='data: '+pack(dict(choices=[dict(delta=dict(content='partial'),finish_reason='length')],
                                  usage=dict(completion_tokens_details=dict(reasoning_tokens=7))))+'\n\n'
        zero='data: '+pack(dict(choices=[dict(finish_reason='content_filter')],usage=dict(total_tokens=0)))+'\n\n'
        with terminal(self,'--session','context',script=dict(responses=[partial,zero])) as t:
            t.until(READY);t.send(b'/compact\r');t.until(b'7 reasoning tokens; total unknown');t.until(b'IncompleteSummary');t.until(READY)
            t.send(b'/compact\r');t.until(b'no nonzero total reported');t.until(b'InvalidFinishReason');t.until(READY);t.send(b'\x04')
        self.assertNotIn(b'0 tokens',t.data);self.assertEqual(src.read_bytes(),prior)

    def test_pty_compact_returns_to_editor_and_updates_resume_only_after_commit(self):
        from compaction_cases import split,summary
        token='synthetic-terminal-key';self.env['OSC7577_TOKEN']=token
        src=self.prepare_summary(split())
        with terminal(self,'--session','context','--base-url','http://127.0.0.1:8001/v1',script=dict(responses=[summary('H'),summary('P')])) as t:
            t.until(READY);t.send(b'/compact preserve decisions\r');t.until(b'[Compacted');t.until(READY);t.send(b'\x04')
        old,new,clear=commands(t,token)
        self.assertNotEqual(old,new);self.assertIsNone(clear)
        cp=json.loads(src.read_bytes().splitlines()[-1]);self.assertEqual(cp['type'],'compaction')
        self.assertIn(cp['id'],new[1]);self.assertNotIn('preserve decisions',pack(new))
        req=[pack(r['body']) for r in t.trace if r['type']=='request']
        self.assertEqual(len(req),2);self.assertTrue(all('preserve decisions' in r for r in req))

    def test_pty_identity_startup_does_not_offer_accounts_or_need_brand_assets(self):
        from identity_cases import unrelated_services
        with unrelated_services(self),terminal(self,'--no-session','--approve') as t:
            t.until(READY);self.assertIn('ρ Rho'.encode(),t.data);self.assertIn(b'no model',t.data)
            t.send(b'/help\r');t.until(READY);t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(READY);t.send(b'\x04')
        for marker in (b'Radius',b'Earendil',b'pi.dev',b'clankolas',b'synthetic-unused-radius'):
            self.assertNotIn(marker,t.data+t.errors)
        self.assertFalse(self.logs())

    def test_pty_export_local_files_and_share_never_issue_another_prompt(self):
        from pathlib import Path
        from session_cases import file_rows
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'hello\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'/share\r');t.until(b'Sharing unavailable');t.until(READY)
            self.manage('--set-settings',pack(dict(defaultModel='different')))
            t.send(b'/reload\r');t.until(b'Reload failed: RestartRequired');t.until(READY)
            t.send(b'/export ../leak.html\r');t.until(b'InvalidExportName');t.until(READY)
            for name in [b'copy.jsonl',b'page.html']:
                t.send(b'\x15/export '+name+b'\r');t.until(b'Exported locally');t.until(b'exports/'+name);t.until(READY)
            t.send(b'\x04')
        root=Path(self.env['HOME'])/'.rho/agent/exports'
        self.assertEqual(file_rows(root/'copy.jsonl')[-1]['message']['content'][0]['text'],'done:月')
        self.assertIn('done:月',(root/'page.html').read_text());self.assertFalse(self.logs())
        self.assertEqual(len([r for r in t.trace if r['type']=='request']),1)

    def test_pty_session_cache_estimate_is_separate_from_billed_total(self):
        from usage_cases import relay
        turns=[relay(dict(prompt_tokens=4000,completion_tokens=1,cached_tokens=hits,cost=.25,is_byok=False)) for hits in (3000,1000)]
        with terminal(self,'--no-session',script=dict(responses=turns)) as t:
            t.until(READY)
            for text in (b'first',b'second'):
                t.send(text+b'\r');t.until(b'answer');t.until(READY)
            t.send(b'/session\r');t.until(b'cost 0.5 (reported)');t.until(b'Possible cache misses: 1');t.until(b'3000 tokens');t.until(b'estimated extra cost unknown');t.until(READY);t.send(b'\x04')
        self.assertEqual(len([r for r in t.trace if r['type']=='request']),2)

    def test_pty_session_reader_holds_typeahead_as_a_draft(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'/session\rnext draft\r');t.until(b'[Session: 0 messages');t.until(READY+b'next draft')
            t.send(b'!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        req,=[r['body'] for r in t.trace if r['type']=='request']
        self.assertEqual(req['messages'][-1]['content'][0]['text'],'next draft!')

    def test_pty_session_counts_cached_tokens_and_marks_unpriced_turns(self):
        from usage_cases import relay,byok
        with terminal(self,'--no-session',script=dict(responses=[relay(byok()),CASES['read'][1]])) as t:
            t.until(READY);t.send(b'hello\r');t.until(b'answer');t.until(READY)
            t.send(b'/session\r');t.until(b'14 tokens (in 7, out 4, read 2, write 1)');t.until(b'cost 6 (reported)');t.until(READY)
            t.send(b'more\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'/session\r');t.until(b'26 tokens');t.until(b'cost unknown');t.until(READY);t.send(b'\x04')
        self.assertEqual(len([r for r in t.trace if r['type']=='request']),2);self.assertFalse(self.logs())

    def test_pty_bug_preview_is_local_and_never_submits_a_description(self):
        with terminal(self,'--no-session',script=dict(responses=CASES['length'])) as t:
            t.until(READY);t.send(b'private prompt\r');t.until(b'partial');t.until(READY)
            t.send(b'/bug private\r');t.until(b'Use /bug without arguments');t.until(READY+b'/bug private',2)
            t.send(b'\x15/bug\r');t.until(b'nothing sent]\r\n');start=t.mark;t.until(b'\r\n')
            report=json.loads(t.data[start:t.mark]);t.until(READY);t.send(b'\x04')
        self.assertEqual(report['messages'],dict(user=1,assistant=1,toolResult=0))
        self.assertEqual(report['diagnostics'],[dict(source='assistant',severity='warning',code='length',count=1)])
        self.assertNotIn('private',pack(report));self.assertNotIn('partial',pack(report))
        self.assertEqual(len([r for r in t.trace if r['type']=='request']),1);self.assertFalse(self.logs())

    def test_pty_reload_swaps_only_idle_resources_and_fails_closed(self):
        from instruction_cases import put
        agent=self.resource_home();put(agent/'prompts/item.md','old prompt')
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(b'/item\r');t.until('done:月'.encode());t.until(READY)
            bad=put(agent/'settings.json','{');t.send(b'/reload\r');t.until(b'Reload failed: InvalidUserSettings');t.until(READY)
            t.send(b'/item\r');t.until(b'Resources unavailable');t.until(READY);t.send(b'\x15')
            put(bad,'{}');put(agent/'prompts/item.md','new prompt');t.send(b'/reload\r');t.until(b'Resources reloaded');t.until(READY)
            t.send(b'/item\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual([r['body']['messages'][-1]['content'][0]['text'] for r in t.trace if r['type']=='request'],['old prompt','new prompt'])
        self.assertFalse(self.logs())

    def test_pty_resource_input_expands_once_without_registering_explicit_paths(self):
        from resource_cases import skill
        from instruction_cases import put
        self.env['OSC7577_TOKEN']='synthetic-skill-key'
        path=skill(self.wd/'short','/quit $@')
        template=put(self.wd/'prompt.md','/skill:short $1')
        with terminal(self,'--skill',str(path),'--prompt-template',str(template),'--base-url','http://127.0.0.1:8001/v1',
                      script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(b'/prompt hello\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'/skill:short hi\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertFalse([v for v in commands(t,'synthetic-skill-key') if v])
        first,second=[r['body'] for r in t.trace if r['type']=='request']
        self.assertEqual(first['messages'][-1]['content'][0]['text'],'/skill:short hello')
        self.assertIn('/quit $@\n</skill>\n\nhi',second['messages'][-1]['content'][0]['text'])

    def test_pty_memory_compact_keeps_raw_entries_without_host_resume(self):
        from compaction_cases import summary
        token='synthetic-terminal-key';self.env['OSC7577_TOKEN']=token
        self.auto_settings(enabled=False,keepRecentTokens=1)
        with terminal(self,'--no-session',script=dict(responses=[summary('first'),summary('memo'),summary('next')])) as t:
            t.until(READY);t.send(b'hello\r');t.until(b'first');t.until(READY)
            t.send(b'/compact\r');t.until(b'[Compacted');t.until(READY)
            t.send(b'continue\r');t.until(b'next');t.until(READY);t.send(b'\x04')
        requests=[r['body'] for r in t.trace if r['type']=='request']
        self.assertEqual(len(requests),3);self.assertIn('memo',pack(requests[2]));self.assertNotIn('hello',pack(requests[2]))
        self.assertFalse([v for v in commands(t,token) if v]);self.assertFalse(self.logs())

    def test_pty_automatic_compaction_registers_only_the_committed_leaf(self):
        from recovery_cases import completion
        from compaction_cases import summary
        token='synthetic-terminal-key';self.env['OSC7577_TOKEN']=token
        self.auto_settings();src=self.recovery_log()
        with terminal(self,'--session','context','--model','m','--base-url','http://127.0.0.1:8001/v1',
                      script=dict(responses=[completion('finished',10001),summary('notes')])) as t:
            t.until(READY);t.send(b'new\r');t.until(b'finished');t.until(b'[Compacting context');t.until(b'[Context compacted]');t.until(READY);t.send(b'\x04')
        cp=json.loads(src.read_bytes().splitlines()[-1]);self.assertEqual(cp['type'],'compaction')
        *_,saved,clear=commands(t,token);self.assertIn(cp['id'],saved[1]);self.assertIsNone(clear)
        self.assertEqual(sum(x['type']=='request' for x in t.trace),2)

    def test_pty_retry_aborts_wait_not_the_next_prompt(self):
        from transport_cases import endpoint
        from retry_cases import reject
        self.retry_settings(baseDelayMs=30000)
        with endpoint(lambda peer,i:reject(peer) if i==0 else peer.reply(CASES['read'][1])) as srv,terminal(self,'--model','m','--base-url',srv.url) as t:
            t.until(READY);t.send(b'first\r');t.until(b'retry 1/2 in 30000 ms');t.send(b'\x03');t.until(b'[Cancelled]');t.until(READY)
            t.send(b'second\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertEqual(len(srv.requests),2)
        self.assertEqual(srv.requests[-1]['messages'][-1]['content'][0]['text'],'second')

    def test_pty_status_capability_blocking_and_safe_labels(self):
        title='a\x1b\n'+'月'*1000
        op=batch(('write',dict(path='never',content='not-for-status')))
        with terminal(self,'--no-session','--name',title,script=dict(responses=[op,CASES['read'][1]]),controlling=True) as t:
            t.until(READY)
            self.assertEqual(statuses(t),[])
            t.send(b'\x1b[?1;2c')
            t.until(b'\x1b[>4;2m')
            t.send(b'\x1b]7501;?\x1b\\')
            t.until(b'state=idle:app=rho');t.send(b'private prompt\r');t.challenge();t.send(b'\r')
            t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        rows=statuses(t)
        self.assertEqual([r['state'] for r in rows],['idle','working','blocked','working','done','clear'])
        self.assertEqual([r['kind'] for r in rows if 'kind' in r],['permission'])
        for row in rows:
            self.assertEqual(row['app'],'rho')
            text=base64.b64decode(row.get('msg',''))
            self.assertLessEqual(len(text),2048)
            if row['state'] in ('working','done'): self.assertEqual(text.decode(),'a  '+'月'*681)
            for private in (b'private prompt',b'not-for-status',b'\x1b',b'\n',b'never',b'done:'): self.assertNotIn(private,text)
        self.assertFalse((self.wd/'never').exists())

    def test_pty_resume_withheld_until_all_tools_have_results(self):
        token='synthetic-terminal-key'
        self.env['OSC7577_TOKEN']=token
        op=batch(('write',dict(path='never',content='not-for-status')),('read',dict(path='missing')))
        with terminal(self,'--base-url','http://127.0.0.1:8001/v1',script=dict(responses=[op,CASES['read'][1]]),controlling=True) as t:
            t.until(READY);t.send(b'change\r');t.challenge()
            self.assertIsNone(commands(t,token)[-1])
            t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        rows=[json.loads(s) for s in self.logs()[0].read_bytes().splitlines()]
        messages=[r for r in rows if r['type']=='message' and r['message']['role']!='system']
        self.assertEqual([r['message']['role'] for r in messages],['user','assistant','toolResult','toolResult','assistant'])
        ids=[r['id'] for r in messages]
        def leaf(record):
            if record is None: return None
            _,args=record
            return args[args.index('--expect-leaf')+1]
        self.assertEqual(list(map(leaf,commands(t,token))),[ids[0],None,ids[3],ids[4],None])
        self.assertFalse((self.wd/'never').exists())

    def test_pty_termination_during_approval_does_not_restore_incomplete_work(self):
        token='synthetic-key'
        self.env['OSC7577_TOKEN']=token
        op=batch(('write',dict(path='never',content='not approved')))
        with terminal(self,'--session-id','check','--base-url','http://127.0.0.1:8001/v1',
                      script=dict(responses=[op]),controlling=True,status=143) as t:
            t.until(READY);t.send(b'change\r');t.challenge();t.proc.terminate()
        self.assertIsNone(commands(t,token)[-1])
        self.assertFalse((self.wd/'never').exists())
        log,=self.logs()
        result=json.loads(log.read_bytes().splitlines()[-1])['message']
        self.assertEqual((result['role'],result['isError']),('toolResult',True))
        self.manage('--session','check','--mode','rpc')

    def test_pty_resume_is_authenticated_and_excludes_effect_grants_and_prompts(self):
        token='synthetic-terminal-key'
        self.env['OSC7577_TOKEN']=token
        self.env['RHO_PROGRAM_STATUS']='1'
        flags=['-t','read,bash','-xt','bash','--block-images','-na','-nc']
        with terminal(self,'--session-id','work','--base-url','http://127.0.0.1:8001/v1',
                      '--allow-effects','write,shell','--approve',*flags,script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);self.assertNotIn(b'7577;',t.data)
            t.send(b'private prompt\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertNotIn(token.encode(),t.data)
        records=commands(t,token)
        self.assertEqual(len(records),3)
        report,clear=records[-2:]
        self.assertIsNone(clear)
        cwd,argv=report
        self.assertEqual(cwd,str(self.wd))
        self.assertEqual(argv[0],str(self.replay_app))
        self.assertEqual(argv[argv.index('--session')+1],str(self.logs()[0]))
        self.assertEqual(argv[-len(flags):],flags)
        self.assertNotIn('--allow-effects',argv);self.assertNotIn('--approve',argv)
        self.assertNotIn('private prompt',argv)
        check=sp.run([*argv,'--mode','rpc'],cwd=cwd,env=self.env,capture_output=True,input=b'{"type":"get_state"}\n',timeout=5)
        self.assertEqual(check.returncode,0,check.stderr)
        self.assertEqual(json.loads(check.stdout)['data']['sessionId'],'work')
        self.assertNotIn(b'\x1b]',check.stdout)
        self.assertEqual([r['state'] for r in statuses(t)],['idle','working','done','clear'])

    def test_pty_resume_keeps_effective_project_restrictions_without_regranting_trust(self):
        token='synthetic-resume-key'
        self.env['OSC7577_TOKEN']=token
        self.manage('--approve','--set-project-settings',pack(dict(images=dict(blockImages=True),defaultTools=['read'])))
        (self.wd/'AGENTS.md').write_text('one-time instructions')
        png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC'
        (self.wd/'one.png').write_bytes(base64.b64decode(png))
        limits=['--request-timeout-ms','5000','--header-timeout-ms','3500','--idle-timeout-ms','2000']
        with terminal(self,'--base-url','http://127.0.0.1:8001/v1','--approve',*limits,
                      '@one.png','check',controlling=True,script=dict(responses=[CASES['read'][1]])) as t:
            t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        _,argv=commands(t,token)[-2]
        self.assertIn('one-time instructions',pack([r['body'] for r in t.trace if r['type']=='request']))
        self.assertNotIn('one-time instructions',pack(argv));self.assertNotIn('--approve',argv)
        self.assertIn('--block-images',argv)
        self.assertEqual(argv[-len(limits):],limits)
        self.manage('--set-settings',pack(dict(defaultTools=['read','ls'])))
        p,req,_=self.saved(*argv[1:])
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual([tool['function']['name'] for tool in req[0]['tools']],['read'])
        self.assertNotIn(png,pack(req))
        self.assertNotIn('one-time instructions',pack(req))
        self.assertIn('Image reading is disabled.',pack(req))

    def test_pty_new_leaf_invalidates_older_same_model_route_and_flags_do_not_grow(self):
        token='synthetic-key'
        self.env['OSC7577_TOKEN']=token
        with terminal(self,'--model','m','--base-url','http://127.0.0.1:8001/v1','--block-images',
                      '--exclude-tools','read','--session-id','local-id',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'check\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        records=commands(t,token)
        self.assertNotEqual(records[0],records[1])
        _,argv=records[-2]
        self.assertEqual(argv[argv.index('--expect-leaf')+1],json.loads(self.logs()[0].read_bytes().splitlines()[-1])['id'])
        for _ in range(3):
            with terminal(self,*argv[1:],script={}) as again:
                again.until(READY);again.send(b'\x04')
            _,next_args=commands(again,token)[0]
            self.assertEqual(next_args,argv)
        self.saved('--session','local-id','--model','m','--base-url','http://127.0.0.1:8002/v1',prompt='private')
        self.assertIn('session advanced',self.manage(*argv[1:],'--mode','rpc',fail=True))

    def test_pty_cannot_advertise_automatic_local_resume_for_mixed_history(self):
        self.saved('--session-id','mixed','--model','openai/cloud')
        self.saved('--session','mixed','--model','local/one')
        token='synthetic-resume-key';self.env['OSC7577_TOKEN']=token
        with terminal(self,'--model','one','--session','mixed','--base-url','http://127.0.0.1:1/v1',script={}) as t:
            t.until(READY);t.send(b'\x04')
        self.assertFalse(any(commands(t,token)))

    def test_pty_stale_route_is_not_an_explicit_model_override(self):
        token='synthetic-resume-key'
        self.env['OSC7577_TOKEN']=token
        with terminal(self,'--model','openai/old','--session-id','shared',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'cloud\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        _,argv=commands(t,token)[-2]
        self.assertIn('--expect-model',argv)
        self.assertNotIn('--model',argv)
        self.assertEqual(self.saved(*argv[1:])[0].returncode,0)
        for route in ['openai/different','local/old']:
            self.assertEqual(self.saved('--session','shared','--model',route,prompt='private')[0].returncode,0)
            log,=self.logs();before=log.read_bytes()
            self.assertIn('explicitly choose',self.manage(*argv[1:],'--mode','rpc',fail=True))
            self.assertEqual(log.read_bytes(),before)

    def test_pty_resume_clear_when_constraints_cannot_be_reported(self):
        token='synthetic-terminal-key'
        self.env['OSC7577_TOKEN']=token
        for flags in (['--system-prompt','sensitive instructions'],['--no-tools']*65,
                      ['--base-url','http://127.0.0.1:8001/'+'a'*1400],['--tools','\tread']):
            with terminal(self,'--base-url','http://127.0.0.1:8001/v1',*flags,script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'test\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual(commands(t,token),[None])
        self.env['RHO_PROGRAM_STATUS']='1'
        for flags in (['--mode','rpc'],['--mode','json','-p','test'],['-p','test']):
            p,_,_=self.replay([CASES['read'][1]],flags,stdin=b'{"type":"get_state"}\n' if 'rpc' in flags else b'')
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertNotIn(b'\x1b]',p.stdout+p.stderr)
            self.assertNotIn(token.encode(),p.stdout+p.stderr)

    def test_pty_no_local_endpoint_does_not_register_an_unbound_resume(self):
        token='synthetic-terminal-key'
        self.env.update(OSC7577_TOKEN=token,RHO_PROGRAM_STATUS='1')
        base='http://127.0.0.1:8001/v1'
        self.saved('--session-id','local','--model','m','--base-url',base)
        with terminal(self,'--session','local') as t:
            t.until(READY);t.send(b'question\r');t.until(b'ExpectedModelAndLoopbackBaseUrl');t.until(READY);t.send(b'\x04')
        self.assertEqual([r['state'] for r in statuses(t)],['idle','working','error','clear'])
        self.assertEqual(commands(t,token),[None])
        self.manage('--set-settings',pack(dict(localBaseUrl=base)))
        with terminal(self,'--session','local') as t:
            t.until(READY);t.send(b'\x1a');t.stopped();t.proc.send_signal(signal.SIGCONT)
            t.until(ENTER);t.until(READY);t.send(b'\x04')
        first,again,clear=commands(t,token)
        self.assertEqual(first,again);self.assertIsNone(clear)
        _,argv=first
        self.assertEqual(argv[argv.index('--base-url')+1],base)
        self.assertEqual([r['state'] for r in statuses(t)],['idle','clear','idle','clear'])

    def test_pty_custom_directory_resume_and_exit_policy(self):
        token='synthetic-resume-key'
        self.env['OSC7577_TOKEN']=token
        custom=self.wd.parent/'custom agent'
        self.manage('--agent-dir',str(custom),'--set-settings',pack(dict(localBaseUrl='http://127.0.0.1:8001/v1')))
        self.saved('--agent-dir',str(custom),'--session-id','other')
        log,=custom.glob('sessions/*/*.jsonl')
        reopen=['--agent-dir',str(custom),'--session',str(log),'--thinking','high','-n','private draft title']
        before=log.read_bytes()
        for sig in [signal.SIGTERM,signal.SIGHUP]:
            with terminal(self,*reopen,status=128+sig) as t:
                t.until(READY);t.proc.send_signal(sig)
            report,=commands(t,token)
            cwd,argv=report
            self.assertNotIn('private draft title',argv)
            self.assertEqual(argv[argv.index('--agent-dir')+1],str(custom))
            self.assertEqual(argv[argv.index('--session')+1],str(log))
            check=sp.run([*argv,'--mode','rpc'],cwd=cwd,env=self.env,capture_output=True,input=b'{"type":"get_state"}\n',timeout=5)
            state=json.loads(check.stdout)['data']
            self.assertEqual((state['sessionFile'],state['thinkingLevel']),(str(log),'high'))
            self.assertEqual(log.read_bytes(),before)
        with terminal(self,*reopen) as t:
            t.until(READY);t.send(b'/new\r');t.until(b'New session');t.until(READY);t.send(b'\x04')
        self.assertEqual(commands(t,token),[report,None])
        self.env['RHO_PROGRAM_STATUS']='0'
        with terminal(self,'--no-session') as t:
            t.until(READY);t.send(b'\x1b]7501;?\x1b\\\x04')
        self.assertFalse(commands(t,token));self.assertNotIn(b'\x1b]7501;',t.data)

    def test_pty_effect_consent_is_one_call_not_one_path_or_one_load(self):
        first=('write',dict(path='中文.md',content='one'))
        second=('write',dict(path='中文.md',content='two'))
        with Server([batch(first),batch(second),CASES['read'][1]]) as peer,terminal(self,'--model','m','--base-url',peer.url,controlling=True) as t:
            t.until(READY);t.send(b'change\r')
            request,first_code=t.challenge()
            self.assertEqual(request,dict(tool='write',cwd=str(self.wd),target=str(self.wd/'中文.md'),arguments=first[1]))
            self.assertFalse((self.wd/'中文.md').exists())
            t.send(first_code+b'\r')
            request,second_code=t.challenge()
            self.assertEqual(request['arguments'],second[1]);self.assertNotEqual(first_code,second_code)
            self.assertEqual((self.wd/'中文.md').read_text(),'one')
            t.send(first_code+b'\r')
            t.until(b'[Denied]');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertEqual((self.wd/'中文.md').read_text(),'one')
            self.assertEqual(peer.requests[-1]['messages'][-1]['content'],'PermissionDenied')
            log,=self.logs()
            for code in [first_code,second_code]:
                self.assertNotIn(code,pack(peer.requests).encode());self.assertNotIn(code,log.read_bytes())

    def test_pty_approval_denial_withholds_other_batch_effects(self):
        write=('write',dict(path='nested/file',content='not yet'))
        shell=('bash',dict(command='echo first\n/bin/touch never',timeout=3))
        for reply in ('deny','paste'):
            with terminal(self,'--no-session',controlling=True,script=dict(responses=[batch(write,shell),CASES['read'][1]])) as t:
                t.until(READY);t.send(b'change\r');_,code=t.challenge();t.send(code+b'\r')
                operation,code=t.challenge()
                self.assertIn(b'unrestricted Bash as you',t.data)
                self.assertEqual(operation['arguments'],shell[1])
                self.assertFalse((self.wd/'nested').exists())
                t.send(b'\r' if reply=='deny' else b'\x1b[200~'+code+b'\x1b[201~\r')
                t.until(b'[Denied]');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertFalse((self.wd/'nested').exists());self.assertFalse((self.wd/'never').exists())
            statuses=[m['content'] for r in t.trace if r['type']=='request' for m in r['body']['messages'] if m['role']=='tool']
            self.assertEqual(statuses,['Mutation batch rejected before execution','PermissionDenied'])

    def test_pty_effect_host_loss_or_cancel_cannot_authorize_a_command(self):
        shell=batch(('bash',dict(command='touch never')))
        with terminal(self,'--no-session',script=dict(responses=[shell,CASES['read'][1]]),controlling=False) as t:
            t.until(READY);t.send(b'run\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        self.assertNotIn(b'Allow once:',t.data)
        for key in (b'\x03',b'\x1b'):
            with terminal(self,'--no-session',controlling=True,script=dict(responses=[shell])) as t:
                t.until(READY);t.send(b'run\r');t.challenge();t.send(key);t.until(b'[Cancelled]');t.until(READY);t.send(b'\x04')
            self.assertEqual(sum(r['type']=='request' for r in t.trace),1)
        self.assertFalse((self.wd/'never').exists())
        master,slave=pty.openpty()
        try:
            with sp.Popen(owner([self.replay_app,'--no-session','run']),stdin=slave,stdout=slave,stderr=sp.PIPE,
                          cwd=self.wd,env=dict(self.env,TERM='xterm')) as proc:
                try:
                    screen=Screen(master,slave,proc);screen.challenge()
                    os.close(master);master=-1
                    self.assertIn(proc.wait(5),(1,129))
                finally:
                    if proc.poll() is None: proc.kill()
        finally:
            if master>=0: os.close(master)
            os.close(slave)
        self.assertFalse((self.wd/'never').exists())

    def test_pty_confirmed_edit_pins_the_shown_alias_and_rejects_replacement_links(self):
        plain=self.wd/'note space';given=self.wd/'note\xa0space'
        edit=batch(('edit',dict(path=given.name,oldText='old',newText='new')))
        plain.write_text('old')
        self.assertFalse(given.exists())
        with terminal(self,'--no-session',controlling=True,script=dict(responses=[edit,CASES['read'][1]])) as t:
            t.until(READY);t.send(b'edit\r')
            operation,code=t.challenge()
            self.assertEqual(operation['target'],str(plain))
            given.write_text('old')
            t.send(code+b'\r');t.until(b'[tool edit done]');t.until(READY);t.send(b'\x04')
        self.assertEqual((plain.read_text(),given.read_text()),('new','old'))
        with terminal(self,'--no-session',controlling=True,script=dict(responses=[edit,CASES['read'][1]])) as t:
            t.until(READY);t.send(b'edit\r');_,code=t.challenge()
            given.unlink();given.symlink_to(plain)
            t.send(code+b'\r');t.until(b'[tool edit failed]');t.until(READY);t.send(b'\x04')
        self.assertTrue(given.is_symlink());self.assertEqual(plain.read_text(),'new')

    def test_pty_approval_bounds_escaped_display_not_only_the_raw_arguments(self):
        args=dict(path='file',content='月'*3000)
        self.assertLess(len(pack(args).encode()),16384)
        self.assertGreater(len(json.dumps(args,ensure_ascii=True)),16384)
        with terminal(self,'--no-session',controlling=True,script=dict(responses=[batch(('write',args)),CASES['read'][1]])) as t:
            t.until(READY);t.send(b'go\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        requests=[r['body'] for r in t.trace if r['type']=='request']
        self.assertEqual(requests[1]['messages'][-1]['content'],'ApprovalTooLarge')
        self.assertNotIn(b'Allow once: type',t.data)
        self.assertFalse((self.wd/'file').exists())

    def test_pty_preflight_precedes_dialog_and_explicit_exclusions_win(self):
        write=('write',dict(path='file',content='do not write'))
        self.manage('--trust-project','yes')
        for flags,commands in [([],batch(write,('read',dict(path='../escape')))),
                ([],batch(('write',dict(path='file',content='x'*16384)))),
                (['--exclude-tools','write'],batch(write)),(['--no-tools'],batch(write)),
                (['--allow-effects','write','--exclude-tools','write'],batch(write))]:
            with terminal(self,'--no-session',*flags,controlling=True,script=dict(responses=[commands,CASES['read'][1]])) as t:
                t.until(READY);t.send(b'go\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            self.assertNotIn(b'Allow once: type',t.data)
            self.assertFalse((self.wd/'file').exists())
        with terminal(self,'--no-session',controlling=True,script=dict(responses=[batch(('bash',dict(command='printf checked > accepted'))),CASES['read'][1]])) as t:
            t.until(READY);t.send(b'run\r');request,code=t.challenge()
            self.assertEqual(request['arguments']['command'],'printf checked > accepted')
            t.send(code+b'\r');t.until(b'[tool bash done]');t.until(READY);t.send(b'\x04')
        self.assertEqual((self.wd/'accepted').read_text(),'checked')

    def test_pty_two_prompts_deltas_tool_rows_and_control_sanitizing(self):
        (self.wd/'example.txt').write_text('sample-123\n')
        injected='test\x1b]52;c;ZG8=\x07\x1b[2J\x9b31m\u202esafe'
        with terminal(self,'--no-session',script=dict(responses=[*CASES['read'],stream([dict(content='second '),dict(content=injected)])])) as t:
            t.until(READY)
            attrs=termios.tcgetattr(t.slave)
            self.assertFalse(attrs[3] & (termios.ICANON|termios.ECHO|termios.ISIG))
            t.send(b'\x1b[?7u\x1b[?1;2cinspect\r')
            t.until(b'[tool read running]');t.until(b'[tool read done]');t.until('done:月'.encode());t.until(READY)
            t.send(b'again\r');t.until(b'second test');t.until(READY)
            t.send(b'\x04')
        self.assertEqual(t.data.count(ENTER),1)
        self.assertEqual(t.data.count(LEAVE),1)
        self.assertEqual(t.data.count(b'\x1b[>7u'),1)
        self.assertEqual(t.data.count(b'\x1b[<u'),1)
        self.assertEqual(t.data.count(b'\x1b[?25h'),3)
        self.assertEqual(t.data.count(b'\x1b[?25l'),3)
        for forbidden in [b'\x1b]52;',b'\x07',b'\x1b[2J','\x9b'.encode(),'\u202e'.encode()]:
            self.assertNotIn(forbidden,t.data)
        requests=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(len(requests),3)
        self.assertEqual([m['content'][0]['text'] for m in requests[-1]['messages'] if m['role']=='user'],['inspect','again'])
        self.assertEqual(next(m for m in requests[-1]['messages'] if m['role']=='tool')['content'],'sample-123\n')
        self.assertFalse(self.logs())

    def test_pty_editor_vertical_moves_keep_cells_and_do_not_browse_history(self):
        cases=[('0123456789\nx\nabcde',b'\x1b[A\x1b[A','01234!56789\nx\nabcde'),
               ('0123456789\n\n中e\u0301👩‍💻',b'\x1b[A\x1b[A','01234!56789\n\n中e\u0301👩‍💻'),
               ('ab中c\n123',b'\x1b[A','ab!中c\n123'),
               ('draft\nnext',b'\x1b[D\x10\x0e','draft\nnex!t'),
               ('abcdef\nx\n1234',b'\x1b[A\x1b[D\x1b[A','!abcdef\nx\n1234')]
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*len(cases))) as t:
            t.until(READY)
            for text,keys,_ in cases:
                t.send(b'\x1b[200~'+text.encode()+b'\x1b[201~'+keys+b'!\r')
                t.until('done:月'.encode());t.until(READY)
            t.send(b'\x04')
        sent=[e['body']['messages'][-1]['content'][0]['text'] for e in t.trace if e['type']=='request']
        self.assertEqual(sent,[expected for _,_,expected in cases])

    def test_pty_editor_marks_oversized_clusters_without_altering_submission(self):
        text='a'+'\u0301'*8192
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(text.encode());t.until(READY+b'?')
            t.send(b'\x01');t.until(READY+b'\x1b7?\x1b8')
            t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        request,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(request['messages'][-1]['content'][0]['text'],text)

    def test_pty_editor_width_round_trip_clears_clamped_column(self):
        for widths in ((9,80),(80,)):  # Coalesced SIGWINCH can report the original width.
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'\x1b[200~abcdef\nx\n123456\x1b[201~\x1b[A');t.until(b'x\x1b7')
                for width in widths:t.size(width);t.until(READY)
                t.send(b'\x1b[A!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            request,=[e['body'] for e in t.trace if e['type']=='request']
            self.assertEqual(request['messages'][-1]['content'][0]['text'],'a!bcdef\nx\n123456')

    def test_pty_editor_soft_wrap_reflows_on_resize(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.size(11);t.until(READY)
            t.send(b'abcdefghijklmn\x1b[A');t.until(b'abcdef\x1b7')
            t.size(8);t.until(READY);t.send(b'\x1b[B!\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        request,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(request['messages'][-1]['content'][0]['text'],'abcdefghijk!lmn')

    def test_pty_paste_shift_enter_cjk_history_undo_and_resize(self):
        with terminal(self,script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY)
            t.send(b'\x1b[?1;2c')
            t.until(b'\x1b[>4;2m')
            text='a中e\u0301👩‍💻'.encode()
            for b in text: t.send(bytes([b]))
            t.until(text)
            t.send(b'\x7f\x1b[D\x1b[3~\x1b[13;2u')
            t.send(b'\x1b[200');t.send(b'~b\r\nc\x1b[20');t.send(b'1~')
            t.until('a中↵b↵c'.encode())
            self.assertFalse(self.logs())
            t.size(9);t.until(READY)
            t.send(b'\r');t.until('done:月'.encode());t.until(READY)
            t.size(80);t.until(READY)
            t.send(b'\x1b[A\x7f\x1f!\r')
            t.until('done:月'.encode());t.until(READY)
            t.send(b'/quit\r')
        self.assertEqual(t.data.count(b'\x1b[>4;0m'),1)
        requests=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in requests],['a中\nb\nc','a中\nb\nc!'])
        self.assertEqual(len(self.logs()),1)

    def test_pty_abort_can_prompt_again_using_control_byte_or_signal(self):
        self.env['RHO_PROGRAM_STATUS']='1'
        for action in ('byte','signal','modify','kitty'):
            with Server(['',CASES['read'][1]]) as srv,terminal(self,'--no-session','--base-url',srv.url,'--model','m') as t:
                t.until(READY);t.send(b'wait\r')
                self.assertTrue(srv.entered.wait(4))
                if action=='signal': t.proc.send_signal(signal.SIGINT)
                else: t.send({'byte':b'\x03','modify':b'\x1b[?1;2c\x1b[27;5;99~','kitty':b'\x1b[?7u\x1b[1089::99;5u'}[action])
                t.until(b'[Cancelled]');t.until(READY)
                srv.release.set();t.send(b'next\r')
                t.until('done:月'.encode());t.until(READY);t.send(b'\x1b[27;5;100~' if action=='modify' else b'\x04')
            self.assertEqual([r['state'] for r in statuses(t)],['idle','working','idle','working','done','clear'])
            self.assertEqual(len(srv.requests),2)
            self.assertEqual(srv.requests[1]['messages'][-1]['content'][0]['text'],'next')

    def test_pty_large_paste_is_atomic_and_history_survives(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]]*2)) as t:
            t.until(READY);t.send(b'first\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'draft\x1b[200~')
            t.send(b'x'*(8*1024*1024)+b'\r/quit\r\x04\x1b[201~')
            t.until(b'edit rejected, draft kept',12);t.until(b'draft')
            t.send(b'\x1b[13;3uok\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        requests=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(len(requests),2)
        self.assertEqual([m['content'][0]['text'] for m in requests[1]['messages'] if m['role']=='user'],['first','draft\nok'])

    def test_pty_external_interrupt_discards_the_remainder_of_paste(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY)
            start=b'\x1b[200~'
            for cut in range(1,len(start)+1):
                t.send(b'draft'+start[:cut]);t.until(b'draft')
                t.proc.send_signal(signal.SIGINT);t.until(READY)
                t.send(start[cut:]+b'do not send\r/quit\r\x1b[201~');t.until(b'edit rejected');t.until(READY)
            t.send(b'only this\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        request,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(request['messages'][-1]['content'][0]['text'],'only this')

    def test_pty_resume_does_not_wait_for_a_marker_from_the_previous_stream(self):
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
            t.until(READY);t.send(b'draft\x1b[200~old');t.until(b'draft')
            t.proc.send_signal(signal.SIGTSTP);t.stopped()
            self.assertEqual(t.original,termios.tcgetattr(t.slave))
            t.send(b'tail\x1b[201~')  # stale bytes arriving while the shell owns the tty
            t.proc.send_signal(signal.SIGCONT);t.until(ENTER);t.until(b'draft')
            t.send(b' fresh\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
        request,=[e['body'] for e in t.trace if e['type']=='request']
        self.assertEqual(request['messages'][-1]['content'][0]['text'],'draft fresh')

    def test_pty_confirmed_tool_turn_does_not_report_unknown_post_on_exit(self):
        command='echo $$ > running; sleep 30'
        with Server([batch(('bash',dict(command=command)))]) as peer,terminal(self,'--no-session','--allow-effects','shell',
                    '--base-url',peer.url,'--model','m',status=143) as t:
            t.until(READY);t.send(b'run\r');t.until(b'[tool bash requested]')
            until=time.monotonic()+4
            while not (self.wd/'running').exists() and time.monotonic()<until: time.sleep(.01)
            self.assertTrue((self.wd/'running').exists())
            t.proc.terminate()
        self.assertNotIn(b'Check before retrying',t.errors)

    def test_pty_full_terminal_with_shared_stderr_has_bounded_exit(self):
        self.script.write_text(pack(dict(responses=[stream([dict(content='Z'*(1024*1024))])],chunk=8192)))
        master,slave=pty.openpty()
        before=termios.tcgetattr(slave)
        try:
            with sp.Popen([self.replay_app,'--no-session','large'],stdin=slave,stdout=slave,stderr=slave,
                           cwd=self.wd,env=dict(self.env,TERM='xterm')) as proc:
                try:
                    self.assertEqual(proc.wait(5),1)
                    self.assertEqual(before,termios.tcgetattr(slave))
                finally:
                    if proc.poll() is None: proc.kill()
        finally:
            os.close(master);os.close(slave)

    def test_pty_reports_uncertain_post_on_termination_and_preserves_visible_replacements(self):
        with Server(['']) as srv, terminal(self,'--base-url',srv.url,'--model','m',status=143,error=b'Check before retrying') as t:
            t.until(READY);t.send(b'wait\r');self.assertTrue(srv.entered.wait(4));t.proc.terminate()
        self.assertEqual(len(srv.requests),1)
        with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]],replacement_text='canonical')) as t:
            t.until(READY);t.send(b'question\r');t.until(b'[Final text updated]');t.until(b'canonical');t.until(READY);t.send(b'\x04')
        self.assertEqual(t.data.count(b'canonical'),1)

    def test_pty_repeated_termination_with_stalled_output_restores_kernel_modes(self):
        with terminal(self,'--no-session',script=dict(responses=[stream([dict(content='X'*(1024*1024))])],chunk=8192),status=143) as t:
            t.until(READY);t.send(b'\x1b]7501;?\x1b\\large\r');t.until(b'XXXX')
            t.proc.terminate();t.proc.terminate()
            self.assertEqual(t.proc.wait(2),143)

    def test_pty_suspend_restores_before_stop_and_preserves_draft(self):
        for external in (True,False):
            with terminal(self,'--no-session',script=dict(responses=[CASES['read'][1]])) as t:
                t.until(READY);t.send(b'draft');t.until(b'draft')
                if external: t.proc.send_signal(signal.SIGTSTP)
                else: t.send(b'\x1a')
                t.stopped()
                self.assertEqual(termios.tcgetattr(t.slave),t.original)
                t.send(b'for shell\n')
                self.assertTrue(select.select([t.slave],[],[],3)[0]);self.assertEqual(os.read(t.slave,99),b'for shell\n')
                t.proc.send_signal(signal.SIGCONT)
                t.until(ENTER);t.until(b'draft')
                t.send(b'\r');t.until('done:月'.encode());t.until(READY);t.send(b'\x04')
            for token in (ENTER,LEAVE,b'\x1b[<u'): self.assertEqual(t.data.count(token),2)
            for token in (b'\x1b[?25h',b'\x1b[?25l'): self.assertEqual(t.data.count(token),3)
            req,=[r['body'] for r in t.trace if r['type']=='request']
            self.assertEqual(req['messages'][-1]['content'][0]['text'],'draft')

    def test_pty_error_signal_early_exit_and_no_control_sequences_in_dumb_mode(self):
        for script,status,error in [(dict(exit_on_bind=True),73,None),(dict(fail_on_bind=1),1,b'ScriptedBindFailure')]:
            with terminal(self,'--no-session',script=script,status=status,error=error) as t: pass
            self.assertEqual((t.data.count(ENTER),t.data.count(LEAVE),t.data.count(b'\x1b[<u')),(1,1,1))
        for sig in (signal.SIGTERM,signal.SIGHUP):
            with terminal(self,'--no-session',status=128+sig) as t:
                t.until(READY);t.proc.send_signal(sig)
            self.assertEqual((t.data.count(ENTER),t.data.count(LEAVE)),(1,1))
        with terminal(self,'--no-session',term='dumb') as t:
            t.until(b'> ');t.send(b'\x04')
        self.assertNotIn(b'\x1b',t.data)

    def test_pty_lost_terminal_ends_without_waiting_forever(self):
        master,slave=pty.openpty()
        with sp.Popen([self.app,'--no-session'],stdin=slave,stdout=slave,stderr=sp.PIPE,cwd=self.wd,env=dict(self.env,TERM='xterm')) as proc:
            try:
                self.assertTrue(select.select([master],[],[],4)[0])
                os.close(master);master=-1
                self.assertIn(proc.wait(5),(1,129))
            finally:
                if proc.poll() is None: proc.kill()
                if master>=0: os.close(master)
                os.close(slave)
