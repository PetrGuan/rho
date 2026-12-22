"""Only a confirmed refusal can trigger a fresh agent attempt. Never replay effects."""
import json
import os
import select
import signal
import subprocess as sp
import time

from contract import CASES,batch,pack,stream
from session_cases import file_rows
from transport_cases import endpoint


def reject(peer,delay=None,code=429):
    peer.send_response(code)
    if delay is not None:peer.send_header(*delay)
    peer.send_header('Content-Length','0');peer.send_header('Connection','close');peer.end_headers()


class RetryCases:
    def retry_settings(self,**overrides):
        self.manage('--set-settings',pack(dict(retry={'enabled':True,'maxRetries':2,'baseDelayMs':1,**overrides})))

    def test_retry_refuses_uncertain_posts_disabled_and_nontransient_errors(self):
        self.manage('--approve','--set-project-settings',pack(dict(retry=dict(enabled=True,maxRetries=4,baseDelayMs=1))))
        for enabled,code,delay in [(False,429,None),(True,503,None),(True,400,None),(True,401,None),
                                   (True,429,('Retry-After','invalid')),(True,429,('retry-after-ms','5000'))]:
            if enabled:self.retry_settings(provider=dict(maxRetryDelayMs=50))
            with endpoint(lambda peer,i:reject(peer,delay,code)) as srv,self.rpc('--no-session','--approve','--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='no retry');c.until('agent_settled')
                self.assertEqual([r['willRetry'] for r in c.seen if r['type']=='agent_end'],[False])
                self.assertFalse([r for r in c.seen if r['type']=='auto_retry_start'])
                self.assertEqual(c.call('get_messages')['messages'][-1].get('requestOutcomeUnknown',False),code==503)
            self.assertEqual(len(srv.requests),1)
        for broken in (CASES['eof'][0],CASES['length'][0],stream([dict(content='RateLimited')],'content_filter'),
                       'data: {"error":{"message":"overloaded, please retry 429"}}\n\n'):
            with endpoint(lambda peer,i:peer.reply(broken)) as srv,self.rpc('--no-session','--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='no retry');c.until('agent_settled')
                self.assertFalse([r for r in c.seen if r['type']=='auto_retry_start'])
            self.assertEqual(len(srv.requests),1)
        for bad in [dict(enabled=1),dict(maxRetries=9),dict(maxRetries=-1),dict(baseDelayMs=3600001),dict(maxAgentDelayMs='20')]:
            self.assertIn('settings',self.manage('--set-settings',pack(dict(retry=bad)),fail=True))

    def test_retry_integral_legacy_delays_survive_read_and_locked_update(self):
        home=self.user_home();home.mkdir(parents=True,mode=0o700)
        settings=home/'settings.json'
        for item in ('"maxDelayMs":2000.0','"provider":{"maxRetryDelayMs":2e3}'):
            raw='{"retry":{'+item+',"maxRetries":2.0,"baseDelayMs":15.0},"unrelated":1}'
            settings.write_text(raw);settings.chmod(0o600)
            self.manage('--mode','rpc');self.assertEqual(settings.read_text(),raw)
            self.manage('--set-settings','{"retry":{"enabled":true}}')
            data=json.loads(settings.read_bytes());self.assertEqual(data['unrelated'],1)
            delay=data['retry']['provider']['maxRetryDelayMs']
            self.assertEqual(delay,2000);self.assertIs(type(delay),int)
            self.assertEqual(data['retry']['baseDelayMs'],15)
        before=settings.read_bytes()
        for bad in ('0.125','-1.0','3600001.0'):
            self.manage('--set-settings','{"retry":{"maxDelayMs":'+bad+'}}',fail=True)
            self.assertEqual(settings.read_bytes(),before)

    def test_retry_attempts_exhaustion_delays_events_and_explicit_toggle(self):
        self.retry_settings(enabled=False,baseDelayMs=10,maxAgentDelayMs=20)
        def respond(peer,i):reject(peer,('Retry-After','0.03') if i==1 else None)
        with endpoint(respond) as srv,self.rpc('--model','m','--base-url',srv.url) as c:
            self.assertEqual(c.call('set_auto_retry',enabled=1,ok=False),'InvalidRetrySetting')
            c.call('set_auto_retry',enabled=True)
            self.assertTrue(c.call('get_state')['autoRetryEnabled'])
            c.call('prompt',message='test');c.until('agent_settled')
            starts=[r for r in c.seen if r['type']=='auto_retry_start']
            self.assertEqual([(r['attempt'],r['maxAttempts'],r['delayMs']) for r in starts],[(1,2,10),(2,2,30)])
            end,=[r for r in c.seen if r['type']=='auto_retry_end']
            self.assertEqual(end,dict(type='auto_retry_end',attempt=2,success=False,finalError='RateLimited'))
            self.assertEqual([e['willRetry'] for e in c.seen if e['type']=='agent_end'],[True,True,False])
            self.assertEqual(len(srv.requests),3);self.assertEqual(srv.requests[1:],[srv.requests[0]]*2)
            visible=c.call('get_messages')['messages']
            self.assertEqual([m['role'] for m in visible],['system','user','assistant'])
            self.assertEqual(visible[-1]['errorMessage'],'RateLimited')
            c.call('set_auto_retry',enabled=False);c.call('prompt',message='last');c.until('agent_settled')
            self.assertEqual(len(srv.requests),4)
            self.assertEqual(sum(e['type']=='agent_settled' for e in c.seen),2)
        self.assertFalse(json.loads((self.logs()[0].parents[2]/'settings.json').read_text())['retry']['enabled'])

    def test_retry_wait_cancel_preserves_raw_edit_and_does_not_consume_queued_input(self):
        self.retry_settings(baseDelayMs=30000)
        for command in ('abort_retry','abort'):
            with endpoint(lambda peer,i:reject(peer)) as srv,self.rpc('--session-id',command,'--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='wait');c.until('auto_retry_start');event=c.until('entry_appended')
                self.assertTrue(c.call('get_state')['isRetrying'])
                c.call('follow_up',message='pending')
                self.assertEqual(c.call('set_auto_retry',enabled=False,ok=False),'Busy')
                start=time.monotonic()
                if command=='abort_retry':c.call(command);c.until('agent_settled')
                else:c.call(command)
                self.assertLess(time.monotonic()-start,2)
                self.assertNotIn('isRetrying',c.call('get_state'))
                self.assertEqual(c.call('clear_queue')['followUp'],['pending'])
                self.assertEqual([e['finalError'] for e in c.seen if e['type']=='auto_retry_end'],['Retry cancelled'])
                self.assertEqual([e['aborted'] for e in c.seen if e['type']=='agent_settled'],[True])
                raw=c.call('get_entries')['entries'];self.assertEqual(raw[-1],event['entry'])
                self.assertEqual(raw[-1]['targetId'],raw[-2]['id']);self.assertIsNone(raw[-1]['replacement'])
                self.assertEqual([m['role'] for m in c.call('get_messages')['messages']],['system','user'])
            self.assertEqual(len(srv.requests),1)
            with self.rpc('--session',command) as c:
                self.assertEqual([m['role'] for m in c.call('get_messages')['messages']],['user'])
                self.assertEqual(raw,c.call('get_entries')['entries'])

    def test_retry_abort_behind_a_large_response_does_not_turn_a_busy_prompt_into_a_new_run(self):
        self.retry_settings(baseDelayMs=30000)
        from context_cases import message
        self.context_log([message('first',None,'user','X'*(2*1048576))])
        with endpoint(lambda peer,i:reject(peer) if i==0 else peer.reply(CASES['read'][1])) as srv,sp.Popen(
                [self.app,'--mode','rpc','--model','m','--base-url',srv.url,'--session','context'],
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE,cwd=self.wd,env=self.env) as proc:
            seen=bytearray()
            def until(marker):
                end=time.monotonic()+6
                while marker not in seen:
                    self.assertTrue(time.monotonic()<end and select.select([proc.stdout],[],[],5)[0])
                    data=os.read(proc.stdout.fileno(),16384);self.assertTrue(data);seen.extend(data)
            def send(data):proc.stdin.write(data);proc.stdin.flush()
            try:
                send(b'{"type":"prompt","id":"start","message":"inspect"}\n')
                until(b'"type":"context_edit"')
                send(b'{"type":"get_entries","id":"big"}\n');until(b'"id":"big"')
                send(b'{"type":"get_state"}\n'*12+b'{"type":"cycle_thinking_level","id":"cycle"}\n'+
                     b'{"type":"set_thinking_level","level":"high","id":"set"}\n'+
                     b'{"type":"prompt","message":"must stay busy","id":"b"}\n'+
                     b'{"type":"abort_retry","id":"cancel"}\n')
                until(b'"id":"cancel"');until(b'"type":"agent_settled"')
                rest,err=proc.communicate(timeout=6);self.assertEqual((proc.returncode,err),(0,b''))
                events=list(map(json.loads,(seen+rest).splitlines()))
                self.assertEqual([(r['id'],r.get('error')) for r in events if r.get('id') in ('cycle','set','b')],
                                 [('cycle','Busy'),('set','Busy'),('b','Busy')])
                self.assertEqual([r['success'] for r in events if r.get('id')=='cancel'],[True])
                self.assertEqual([r['aborted'] for r in events if r['type']=='agent_settled'],[True])
            finally:
                if proc.poll() is None:proc.kill()
        self.assertEqual(len(srv.requests),1)

    def test_retry_memory_omission_capacity_is_recoverable_and_cloneable(self):
        self.retry_settings()
        with self.rpc('--no-session',script=dict(full_on_retry=True,responses=[''])) as c:
            c.call('prompt',message='test')
            self.assertEqual(c.until('agent_settled')['error'],'HistoryLimitExceeded')
            raw=c.call('get_entries')
            self.assertEqual([r['type'] for r in raw['entries']],['model_change','thinking_level_change']+['message']*3)
            self.assertEqual(raw['entries'][-1]['message']['errorMessage'],'RateLimited')
            self.assertEqual(c.call('clone'),dict(cancelled=False))
            self.assertEqual(c.call('get_entries'),raw)
            self.assertEqual(c.call('get_state')['messageCount'],3)
        self.assertFalse(self.logs())

    def test_retry_truncated_recovery_is_not_success_and_never_executes_tools(self):
        self.retry_settings()
        truncated=batch(('bash',dict(command='touch never')),finish='length')
        with endpoint(lambda peer,i:reject(peer) if i==0 else peer.reply(truncated)) as srv,self.rpc(
                '--no-session','--model','m','--base-url',srv.url,'--allow-effects','shell') as c:
            c.call('prompt',message='test');c.until('agent_settled')
            result,=[e for e in c.seen if e['type']=='auto_retry_end']
            self.assertEqual(result,dict(type='auto_retry_end',attempt=1,success=False,finalError='Response truncated'))
            self.assertEqual([e['willRetry'] for e in c.seen if e['type']=='agent_end'],[True,False])
        self.assertFalse((self.wd/'never').exists());self.assertEqual(len(srv.requests),2)

    def test_retry_print_interrupt_reports_cancel_without_overwriting_raw_error(self):
        self.retry_settings(baseDelayMs=30000)
        with endpoint(lambda peer,i:reject(peer)) as srv,sp.Popen([self.app,'--session-id','cancelled','--model','m',
                '--base-url',srv.url,'-p','test'],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            try:
                self.assertTrue(srv.entered.wait(4));log,=self.logs()
                end=time.monotonic()+4
                while b'"type":"context_edit"' not in log.read_bytes():
                    self.assertLess(time.monotonic(),end);time.sleep(.005)
                proc.send_signal(signal.SIGINT)
                output,err=proc.communicate(timeout=4)
                self.assertEqual((proc.returncode,output,err),(1,b'',b'Retry cancelled\n'))
                self.assertEqual(file_rows(log)[-2]['message']['errorMessage'],'RateLimited')
            finally:
                if proc.poll() is None:proc.kill()
        self.assertEqual(len(srv.requests),1)

    def test_retry_json_sync_failure_survives_broken_retry_or_settlement_output(self):
        self.retry_settings();self.script.write_text(pack(dict(responses=[''])))
        for when in ('auto_retry_start','auto_retry_end','keep_stdout'):
            p=sp.run([self.replay_app,'--mode','json','--session-id',when,'-p','test'],env=dict(self.env,RHO_TEST_RETRY_SYNC=when),
                     cwd=self.wd,stdin=sp.DEVNULL,capture_output=True,timeout=6)
            self.assertEqual(p.returncode,1);self.assertIn(b'sync failed',p.stderr)
            events=list(map(json.loads,p.stdout.splitlines()))
            self.assertEqual(events[-1]['type'],'agent_settled' if when=='keep_stdout' else when)
            if when=='keep_stdout':self.assertEqual(events[-1]['error'],'SessionSyncFailed')
            log=next(f for f in self.logs() if f.stem==when)
            self.assertEqual(file_rows(log)[-1]['type'],'context_edit')
            self.assertNotIn('entry_appended',[e['type'] for e in events])

    def test_retry_rechecks_the_locked_log_after_wait_before_a_new_request(self):
        self.retry_settings(baseDelayMs=500)
        with endpoint(lambda peer,i:reject(peer) if i==0 else peer.reply(CASES['read'][1])) as srv,self.rpc(
                '--session-id','moved','--model','m','--base-url',srv.url,status=1,stderr=b'SessionChanged') as c:
            c.call('prompt',message='wait');c.until('entry_appended')
            log,=self.logs();prior=log.read_bytes();moved=log.with_suffix('.old');log.rename(moved)
            self.assertEqual(c.until('agent_settled')['error'],'SessionChanged')
            self.assertEqual([e['success'] for e in c.seen if e['type']=='auto_retry_end'],[False])
        self.assertEqual(len(srv.requests),1);self.assertEqual(prior,moved.read_bytes())

    def reserve_log_rows(self,log,count):
        header,*old=file_rows(log)
        remaining=8*1048576-sum(len(r['id'].encode()) for r in old)-32*count
        with log.open('w') as f:
            f.write(pack(header)+'\n');i=0
            while remaining:
                size=min(remaining,1024);entry=f'pad-{i}'.ljust(size,'x');self.assertEqual(len(entry),size)
                f.write(pack(dict(type='custom',id=entry,parentId=None))+'\n');remaining-=size;i+=1
            for row in old:f.write(pack(row)+'\n')
        return old

    def test_retry_disk_id_budget_exhaustion_is_recoverable_before_and_after_omission(self):
        self.retry_settings(baseDelayMs=0)
        for extra,mode in ((0,'rpc'),(1,'rpc'),(1,'json')):
            key=f'budget-{extra}-{mode}'
            self.saved('--session-id',key,'--model','m')
            log=next(p for p in self.logs() if p.stem==key)
            # Exactly room for a freshly rebuilt system, user, refused assistant and optional edit.
            old=self.reserve_log_rows(log,3+extra)
            if mode=='json':
                with endpoint(lambda peer,i:reject(peer)) as srv:
                    p=sp.run([self.app,'--model','m','--base-url',srv.url,'--session',key,'--mode','json','-p','budget'],
                             cwd=self.wd,env=self.env,stdin=sp.DEVNULL,capture_output=True,timeout=8)
                self.assertEqual((p.returncode,len(srv.requests)),(1,1))
                events=list(map(json.loads,p.stdout.splitlines()))
                self.assertEqual([e['type'] for e in events[-2:]],['auto_retry_end','agent_settled'])
                self.assertEqual([e for e in events if e['type']=='agent_settled'],[dict(type='agent_settled',aborted=True,error='HistoryLimitExceeded')])
                continue
            with endpoint(lambda peer,i:reject(peer) if i==0 else peer.reply(CASES['read'][1])) as srv,self.rpc(
                    '--session',key,'--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='budget')
                self.assertEqual(c.until('agent_settled')['error'],'HistoryLimitExceeded')
                delta=c.call('get_entries',since=old[-1]['id'])['entries']
                self.assertEqual([r['type'] for r in delta],['message']*3+['context_edit']*extra)
                self.assertEqual(delta[2]['message']['errorMessage'],'RateLimited')
                self.assertEqual(c.call('new_session'),dict(cancelled=False))
                self.assertEqual(sum(e['type']=='agent_settled' for e in c.seen),1)
            self.assertEqual(len(srv.requests),1)

    def test_retry_tool_turn_recovery_resets_count_and_keeps_old_results(self):
        self.retry_settings(baseDelayMs=0,maxRetries=1)
        (self.wd/'example.txt').write_text('read me')
        def respond(peer,i):
            if i in (1,3):return reject(peer)
            if i==0:return peer.reply(batch(('bash',dict(command='echo once >> effects'))))
            if i==2:return peer.reply(batch(('read',dict(path='example.txt'))))
            peer.reply(CASES['read'][1])
        for memory in (True,False):
            flags=['--no-session'] if memory else ['--session-id','real']
            with endpoint(respond) as srv,self.rpc(*flags,'--model','m','--base-url',srv.url,'--allow-effects','shell') as c:
                c.call('prompt',message='one run');self.assertFalse(c.until('agent_settled')['aborted'])
                self.assertEqual([r['attempt'] for r in c.seen if r['type']=='auto_retry_start'],[1,1])
                self.assertEqual([r['success'] for r in c.seen if r['type']=='auto_retry_end'],[True,True])
                self.assertEqual([r['willRetry'] for r in c.seen if r['type']=='agent_end'],[True,True,False])
                self.assertEqual([r['toolName'] for r in c.seen if r['type']=='tool_execution_start'],['bash','read'])
                self.assertEqual(c.call('get_last_assistant_text')['text'],'done:月')
                self.assertEqual(c.call('get_state')['messageCount'],7)
                visible=c.call('get_messages')['messages'];self.assertNotIn('RateLimited',pack(visible))
                raw=c.call('get_entries');rows=raw['entries']
                edits=[r for r in rows if r['type']=='context_edit']
                self.assertEqual(edits,[e['entry'] for e in c.seen if e['type']=='entry_appended'])
                self.assertEqual([r['targetId'] for r in edits],[r['id'] for r in rows if r.get('message',{}).get('stopReason')=='error'])
                self.assertEqual(c.call('get_entries',since=edits[0]['targetId'])['entries'][0],edits[0])
                if memory:
                    c.call('clone');self.assertEqual(raw,c.call('get_entries'));self.assertEqual(visible,c.call('get_messages')['messages'])
                    self.assertFalse(self.logs())
                else:self.assertEqual(file_rows(self.logs()[0])[1:],rows)
            self.assertEqual(len(srv.requests),5)
            self.assertEqual(srv.requests[1],srv.requests[2]);self.assertEqual(srv.requests[3],srv.requests[4])
            self.assertEqual(srv.requests[4]['messages'][-1]['content'],'read me')
            self.assertEqual((self.wd/'effects').read_text(),'once\n');(self.wd/'effects').unlink()

    def test_retry_print_recovery_preserves_single_answer_and_rpc_abort_retry_outside_wait_is_inert(self):
        self.retry_settings()
        with endpoint(lambda peer,i:reject(peer) if i==0 else peer.reply(CASES['read'][1])) as srv:
            p=sp.run([self.app,'--no-session','--model','m','--base-url',srv.url,'-p','test'],cwd=self.wd,env=self.env,
                     stdin=sp.DEVNULL,capture_output=True,timeout=8)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,'done:月\n'.encode(),b''));self.assertEqual(len(srv.requests),2)
        def wait(peer,_):
            assert peer.server.release.wait(5)
            peer.reply(CASES['read'][1])
        with endpoint(wait) as srv,self.rpc('--no-session','--model','m','--base-url',srv.url) as c:
            c.call('prompt',message='go');self.assertTrue(srv.entered.wait(4));c.call('abort_retry');srv.release.set()
            self.assertFalse(c.until('agent_settled')['aborted'])
            self.assertEqual(c.call('get_last_assistant_text')['text'],'done:月')
