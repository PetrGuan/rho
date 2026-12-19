"""Diagnostic input is explicit. No real settings, accounts, logs or external receivers."""
import hashlib
import json
import signal
import socket
import subprocess as sp
from contract import CASES,pack
from transport_cases import FAKE,endpoint


def rows(*values):return ('\r\n'.join(map(pack,values))+'\n').encode()


def group(source,code,count=1,severity='error'):
    return dict(source=source,severity=severity,code=code,count=count)


def sample():
    warning=dict(type='warning',source='settings',message='private key '+FAKE)
    return rows(dict(settings={'trackingId':FAKE,'nested':{'API_KEY':FAKE,'headers':[{'Authorization':'Bearer '+FAKE}],
                       'url':'git:https://user:password@private.example/repo?api-key='+FAKE+'&a=b#secret'}}),
                warning,warning,dict(warning,source='resources'),
                dict(type='message',id=FAKE,message=dict(role='assistant',content=FAKE,provider=FAKE,model=FAKE,
                     stopReason='error',errorMessage='RateLimited',diagnostics=[dict(type='failed',error=dict(code='HttpTimeout',stack=FAKE))])),
                dict(type='message',message=dict(role='assistant',stopReason='aborted',errorMessage=FAKE)),
                dict(type='crash',kind='fatal_error',message=FAKE,stack='at '+FAKE,cwd=FAKE,sessionFile=FAKE),
                dict(type='crash',kind='terminal_lost',message=FAKE))


def confirmation(port,body):
    return hashlib.sha256(f'http://127.0.0.1:{port}/rho/reports\n'.encode()+body).hexdigest()


class ReportCases:
    def test_report_closed_projection_crash_classification_and_private_export(self):
        agent=self.resource_home();bad=agent/'settings.json';bad.write_text('{'+FAKE)
        self.env.update(OPENAI_API_KEY=FAKE,PI_OFFLINE='',RHO_CODING_AGENT_DIR=str(self.wd))
        raw=sample()+b'rho: TerminalLost\nrho: warning: private token\n'
        p=self.transport('--bug-report',stdin=raw)
        self.assertEqual((p.returncode,p.stderr,p.stdout.count(b'\n')),(0,b'',1))
        expected=dict(format='rho-report-v1',version='rho 0.1.0-dev',os='macos',arch='aarch64',headless=self.headless,
                      messages=dict(user=0,assistant=2,toolResult=0),requestOutcomeUnknown=False,
                      diagnostics=[group('runtime','other',1,'warning'),group('settings','other',2,'warning'),
                                   group('resources','other',1,'warning'),group('assistant','aborted',1,'warning'),
                                   group('assistant','RateLimited'),group('provider','HttpTimeout'),
                                   group('crash','terminal_lost',2,'warning'),group('crash','fatal_error')])
        self.assertEqual(json.loads(p.stdout),expected)
        dest=self.wd/'report.json'
        with dest.open('xb') as f:
            result=sp.run([self.app,'--bug-report'],cwd=self.wd,env=self.env,input=raw,stdout=f,stderr=sp.PIPE,timeout=4)
        self.assertEqual((result.returncode,result.stderr,dest.read_bytes()),(0,b'',p.stdout))
        self.assertEqual(bad.read_text(),'{'+FAKE);self.assertFalse(self.logs())

    def test_report_runtime_rebind_deduplication_stays_on_stderr_and_retains_origin(self):
        first=dict(type='configuration',message=FAKE);second=dict(type='data',message=FAKE)
        with self.rpc('--no-session',script=dict(rpc_hooks=True,diagnostics=[first],replacement_diagnostics=[first,second]),stderr=FAKE.encode()) as c:
            for _ in range(2):c.call('new_session')
        self.assertNotIn(FAKE,pack(c.seen));self.assertEqual(c.errors.count(FAKE.encode()),2)
        report=self.transport('--bug-report',stdin=c.errors)
        self.assertEqual(json.loads(report.stdout)['diagnostics'],[group('settings','other'),group('data','other')])

    def test_report_event_and_log_project_the_same_final_messages(self):
        self.user_home()
        prompt='private-prompt-sentinel'
        p,_,_=self.replay(CASES['missing'],['--mode','json','--session-id','projected','-p',prompt])
        self.assertEqual(p.returncode,0);self.assertIn(prompt.encode(),p.stdout)
        log,=self.logs();original=log.read_bytes();self.assertIn(prompt.encode(),original)
        a=self.transport('--bug-report',stdin=p.stdout);b=self.transport('--bug-report',stdin=original.rstrip(b'\n'))
        self.assertEqual((a.returncode,b.returncode,a.stderr,b.stderr),(0,0,b'',b''));self.assertEqual(a.stdout,b.stdout)
        self.assertNotIn(prompt.encode(),a.stdout);self.assertNotIn(b'missing.txt',a.stdout)
        summary=json.loads(a.stdout);self.assertEqual(summary['messages'],dict(user=1,assistant=2,toolResult=1))
        self.assertEqual(summary['diagnostics'],[group('tool','tool_error')]);self.assertEqual(log.read_bytes(),original)
        raw=rows(dict(type='agent_settled',requestOutcomeUnknown=True,error='SessionSyncFailed'),
                 dict(type='compaction_end',errorMessage='HttpServerError'),dict(type='response',success=False,error=FAKE))
        result=json.loads(self.transport('--bug-report',stdin=raw).stdout)
        self.assertTrue(result['requestOutcomeUnknown']);self.assertEqual(result['diagnostics'],[
            group('runtime','SessionSyncFailed'),group('compaction','HttpServerError'),group('rpc','other')])

    def test_report_matches_only_complete_recovery_instructions(self):
        reason=b'session bytes written but sync failed; inspect the log before retrying'
        raw=b''.join(b'rho: '+v+b'\n' for v in (reason,b'prefix: '+reason,reason+b' extra',b'SessionSyncFailed'))
        report=json.loads(self.transport('--bug-report',stdin=raw).stdout)
        self.assertEqual(report['diagnostics'],[group('runtime','other',2),group('runtime','SessionSyncFailed',2)])

    def test_report_summary_cancellation_is_a_warning_but_fatal_settlement_stays_an_error(self):
        raw=rows(dict(type='agent_settled',aborted=True,error='Aborted'),
                 dict(type='branch_summary_end',aborted=True,errorMessage='Aborted',requestOutcomeUnknown=True),
                 dict(type='compaction_end',aborted=True,errorMessage='Aborted'),dict(type='compaction_end',aborted=True),
                 dict(type='agent_settled',aborted=True,error='SessionSyncFailed'),dict(type='response',success=False,error='Aborted'))
        report=json.loads(self.transport('--bug-report',stdin=raw).stdout)
        self.assertTrue(report['requestOutcomeUnknown']);self.assertEqual(report['diagnostics'],[
            group('runtime','aborted',1,'warning'),group('runtime','SessionSyncFailed'),group('compaction','aborted',2,'warning'),
            group('branch_summary','aborted',1,'warning'),group('rpc','aborted',1,'warning')])

    def test_report_exact_record_boundary_excludes_the_line_terminator(self):
        for ending in [b'\n',b'\r\n',b'']:
            with self.subTest(ending=ending):
                raw=b'{}'+b' '*((32<<20)-2)
                good=self.transport('--bug-report',stdin=raw+ending)
                self.assertEqual((good.returncode,good.stderr),(0,b''));self.assertFalse(json.loads(good.stdout)['diagnostics'])
                bad=self.transport('--bug-report',stdin=raw+(b' '+ending if ending else b'\r'))
                self.assertEqual((bad.returncode,bad.stdout),(1,b''));self.assertIn(b'LimitExceeded',bad.stderr)

    def test_report_user_confirmation_covers_receiver_and_exact_preview_bytes(self):
        raw=sample();received=[];agent=self.manage('--version').strip().replace(' ','/')
        def accept(peer,_):
            self.assertEqual(peer.headers.get_all('User-Agent'),[agent])
            received.append(peer.payload);self.assertEqual(peer.headers['Content-Type'],'application/json')
            self.assertNotIn('Cookie',peer.headers);peer.reply('',204)
        with endpoint(accept,path='/rho/reports') as target,endpoint(accept,path='/rho/reports') as other:
            port=str(target.server_port);opts=['--bug-report','--submit',port]
            self.env.update(OPENAI_API_KEY=FAKE,http_proxy=other.url,ALL_PROXY=other.url,NO_PROXY='')
            preview=self.transport(*opts,stdin=raw);self.assertEqual(preview.returncode,0)
            checksum=confirmation(port,preview.stdout);self.assertIn(('--confirm '+checksum).encode(),preview.stderr)
            self.assertEqual(preview.stdout,self.transport('--bug-report',stdin=raw).stdout)
            for dest,body,token in [(other.server_port,raw,checksum),(port,raw+b'rho: TerminalLost\n',checksum),(port,raw,'0'*64)]:
                p=self.transport('--bug-report','--submit',str(dest),'--confirm',token,stdin=body)
                self.assertEqual(p.returncode,1);self.assertIn(b'nothing sent',p.stderr)
            p=self.transport(*opts,'--confirm',checksum,stdin=preview.stdout)
            self.assertEqual(p.returncode,1);self.assertIn(b'ExpectedOriginalReportInput',p.stderr)
            self.assertFalse(received);self.assertFalse(target.entered.is_set() or other.entered.is_set())
            confirmed=self.transport(*opts,'--confirm',checksum,stdin=raw)
            self.assertEqual((confirmed.returncode,confirmed.stdout),(0,preview.stdout));self.assertIn(b'acknowledged',confirmed.stderr)
            self.assertEqual(received,[preview.stdout]);self.assertEqual(target.auth,[[]]);self.assertFalse(other.requests)
        self.assertFalse(list(self.wd.iterdir()));self.assertFalse(self.logs())

    def test_report_no_redirection_automatic_retry_or_server_detail(self):
        raw=sample();secret='not-for-stderr'
        def refuse(peer,i):
            if i==3:return
            peer.reply(secret,[307,503,200][i],other.url if i==0 else None)
        with endpoint(lambda p,i:p.reply('',204),path='/rho/reports') as other,endpoint(refuse,path='/rho/reports') as target:
            opts=['--bug-report','--submit',str(target.server_port)]
            preview=self.transport(*opts,stdin=raw);checksum=confirmation(opts[-1],preview.stdout)
            for i in range(4):
                p=self.transport(*opts,'--confirm',checksum,stdin=raw)
                self.assertEqual((p.returncode,p.stdout),(1,preview.stdout));self.assertIn(b'not confirmed',p.stderr)
                self.assertNotIn(secret.encode(),p.stderr);self.assertEqual(len(target.requests),i+1);self.assertFalse(other.requests)
        with socket.socket() as reserved:
            reserved.bind(('127.0.0.1',0));port=str(reserved.getsockname()[1])
            p=self.transport('--bug-report','--submit',port,'--confirm',confirmation(port,preview.stdout),stdin=raw)
            # A bound but non-listening port can time out instead of refusing immediately.
            self.assertEqual(p.returncode,1);self.assertRegex(p.stderr,rb'ReportConnectionFailed|not confirmed')

    def test_report_interrupted_after_post_does_not_claim_non_delivery(self):
        raw=sample()
        with endpoint(lambda p,i:p.server.release.wait(6),path='/rho/reports') as target:
            port=str(target.server_port);opts=['--bug-report','--submit',port]
            preview=self.transport(*opts,stdin=raw);checksum=confirmation(port,preview.stdout)
            with sp.Popen([self.app,*opts,'--confirm',checksum],env=self.env,cwd=self.wd,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                proc.stdin.write(raw);proc.stdin.close();self.assertTrue(target.entered.wait(4));proc.terminate()
                proc.wait(4);self.assertEqual(proc.returncode,143);self.assertEqual(proc.stdout.read(),preview.stdout)
                self.assertIn(b'not confirmed',proc.stderr.read());self.assertEqual(len(target.requests),1)

    def test_report_invalid_input_or_cancel_cannot_post_partial_results(self):
        with endpoint(lambda p,i:p.reply('',204),path='/rho/reports') as target:
            port=str(target.server_port);opts=['--bug-report','--submit',port];raw=sample()
            checksum=confirmation(port,self.transport(*opts,stdin=raw).stdout)
            for extra in [b'{',b'[]',b'{"type":"message"}',b'{"a":1,"a":0}',b'{"x":"\xff"}',b'['*129+b']'*129,b'x'*((32<<20)+1)]:
                p=self.transport(*opts,'--confirm',checksum,stdin=raw+extra)
                self.assertEqual((p.returncode,p.stdout),(1,b''));self.assertNotIn(FAKE.encode(),p.stderr)
            for flags in [('--mode','rpc'),('--confirm',checksum),('--submit','0'),('--submit','65536'),
                          ('--submit','80@outside'),('--submit',port,'--confirm',checksum,'-p')]:
                p=self.transport('--bug-report',*flags,stdin=raw);self.assertEqual((p.returncode,p.stdout),(1,b''))
            with sp.Popen([self.app,*opts,'--confirm',checksum],env=self.env,cwd=self.wd,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                proc.stdin.write(raw+b'\n'*(256<<10));proc.stdin.flush();proc.send_signal(signal.SIGTERM)
                proc.wait(4);self.assertEqual(proc.returncode,143);self.assertFalse(proc.stdout.read());self.assertNotIn(FAKE.encode(),proc.stderr.read())
            self.assertFalse(target.requests)
