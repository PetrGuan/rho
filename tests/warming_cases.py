"""A one-shot RPC cache refresh is not a prompt or a license to run a returned tool."""
import json
import socket
import subprocess as sp
import threading
import time
from contract import CASES,Server,batch,pack
from fork_cases import ask
from rpc_cases import Client
from session_cases import file_rows
from transport_cases import endpoint
from usage_cases import byok,relay


def policy(delay=250,**fields):
    values=dict(ttlMs=10000+delay,input=100000,output=2,cacheRead=1,cacheWrite=0)
    values.update(fields);return pack(values)


def flags(peer,delay=250,**fields):
    return ['--model','m','--base-url',peer.url,'--cache-warming',policy(delay,**fields)]


def warm_reply():
    return relay(dict(prompt_tokens=10,completion_tokens=1,total_tokens=11,prompt_tokens_details=dict(cached_tokens=10),cost=.25,is_byok=False)).replace('"finish_reason":"stop"','"finish_reason":"length"')


class WarmingCases:
    def test_warm_requires_explicit_rpc_model_endpoint_and_prices_not_configuration(self):
        self.manage('--set-settings',pack(dict(cacheWarming='idle',defaultModel='m')))
        self.manage('--approve','--set-project-settings',pack(dict(cacheWarming=json.loads(policy(50)))))
        with Server([relay(byok())]) as peer:
            opts=['--cache-warming',policy()]
            for args in (['--mode','rpc','--base-url',peer.url],['--mode','rpc','--model','m'],['--mode','rpc','--model','openai/m'],
                         ['--base-url',peer.url,'--model','m','-p','never'],['--mode','json','--base-url',peer.url,'--model','m','never']):
                p=self.transport(*args,*opts);self.assertEqual(p.returncode,1);self.assertIn(b'InvalidCacheRoute',p.stderr)
            for raw in ('{}',policy(ttlMs=10000),policy(ttlMs=2000000),policy(extra=0),policy(output=-1),policy(cacheRead=None),policy(cacheWrite='5'),policy(input=1e100)):
                p=self.transport('--mode','rpc','--model','m','--base-url',peer.url,'--cache-warming',raw)
                self.assertEqual(p.returncode,1);self.assertIn(b'InvalidCacheWarming',p.stderr)
            with self.rpc('--model','m','--base-url',peer.url,'--approve','--no-session') as c:
                ask(c,'one');self.assertNotIn('cacheWarming',c.call('get_state'));time.sleep(.15)
            self.assertEqual(len(peer.requests),1)
        self.assertFalse(self.logs())

    def test_warm_receipt_is_raw_only_and_preserves_the_exact_prompt_and_actual_route(self):
        self.user_home()
        for mode in (['--no-session'],['--session-id','paid']):
            with Server([relay(byok()),warm_reply(),CASES['read'][1]]) as peer,self.rpc(*mode,*flags(peer),'--thinking','low') as c:
                state=c.call('get_state');self.assertEqual(state['cacheWarming'],dict(state='inactive'))
                ask(c,'question max_tokens=42');after=c.call('get_state');visible=c.call('get_messages');before=c.call('get_entries')
                self.assertEqual(after['cacheWarming']['state'],'scheduled');self.assertLessEqual(after['cacheWarming']['nextInMs'],250)
                at=len(c.seen);self.assertTrue(c.until('cache_warm_end')['success'])
                self.assertEqual([r['type'] for r in c.seen[at:]],['cache_warm_start','entry_appended','cache_warm_end'])
                record=c.seen[-2]['entry'];self.assertEqual(record,c.call('get_entries',since=before['leafId'])['entries'][0])
                self.assertEqual((record['type'],record['kind'],record['provider'],record['model']),('usage','cache_warm','local','physical'))
                self.assertEqual(record['usage']['totalTokens'],11);self.assertEqual(record['parentId'],before['leafId'])
                self.assertEqual(c.call('get_messages'),visible);self.assertEqual(c.call('get_state')['model']['id'],'m')
                self.assertEqual(c.call('get_state')['messageCount'],after['messageCount']);self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive')
                stats=c.call('get_session_stats');self.assertEqual(stats['tokens']['total'],25);self.assertEqual(stats['cacheWarm']['cost'],.25)
                self.assertEqual(stats['nonWarm']['cost'],6);self.assertEqual(stats['cost'],6.25);self.assertEqual(stats['contextUsage']['tokens'],14)
                self.assertEqual([b['key'] for b in stats['costBreakdown']],['local/physical']);self.assertEqual(stats['assistantMessages'],1)
                self.assertEqual(len(peer.requests),2);self.assertEqual(peer.requests[1],dict(peer.requests[0],max_tokens=1))
                self.assertEqual(peer.requests[1]['reasoning_effort'],'low')
                self.assertNotIn('answer',pack(peer.requests[1]));self.assertNotIn('cache_warm',pack(visible))
                c.call('clone');self.assertEqual(c.call('get_session_stats')['cost'],6.25)
                self.assertNotIn('cache_warm',pack(c.call('get_messages')));ask(c,'next');c.call('abort')
                self.assertNotIn('cache_warm',pack(peer.requests[-1]));self.assertEqual(len(peer.requests),3)
            if mode[0]=='--no-session':self.assertFalse(self.logs())
        log=next(f for f in self.logs() if f.stem=='paid');self.assertEqual(file_rows(log)[-1],record);before=log.read_bytes()
        with Server([]) as peer,self.rpc('--session','paid',*flags(peer,50)) as c:
            self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive');self.assertEqual(c.call('get_session_stats'),stats)
            self.assertEqual(c.call('get_state')['model']['id'],'m');time.sleep(.1)
        self.assertEqual(log.read_bytes(),before);self.assertFalse(peer.requests)

    def test_warm_abort_and_rebind_cancel_scheduled_work_not_ordinary_requests(self):
        for command in ('abort','new_session','rho_reload','set_thinking_level'):
            with Server([relay(byok())]) as peer,self.rpc('--no-session',*flags(peer,125)) as c:
                ask(c,'first');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'scheduled')
                c.call(command,**({'level':'high'} if command=='set_thinking_level' else {}));time.sleep(.18)
                self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive');self.assertEqual(len(peer.requests),1)
                self.assertFalse([v for v in c.seen if v['type']=='cache_warm_start'])
        with Server([relay(byok())]) as peer,self.rpc('--no-session',*flags(peer,50,input=1)) as c:
            ask(c,'one');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive');time.sleep(.11)
            self.assertEqual(len(peer.requests),1)

    def test_warm_new_prompt_or_abort_wins_against_a_late_response(self):
        for command in ('prompt','abort','new_session'):
            entered=threading.Event()
            def reply(peer,i):
                if i==1:
                    entered.set();peer.server.release.wait(4);peer.reply(warm_reply());return
                peer.reply(relay(byok()) if i==0 else relay(dict(prompt_tokens=1,completion_tokens=1)))
            with endpoint(reply) as peer,self.rpc('--no-session',*flags(peer,90)) as c:
                ask(c,'first');c.until('cache_warm_start');self.assertTrue(entered.wait(4));state=c.call('get_state')
                self.assertFalse(state['isStreaming'] or state['isCompacting']);self.assertEqual(state['cacheWarming']['state'],'refreshing')
                c.call('abort_retry');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'refreshing')
                key=c.send(command,**({'message':'replacement'} if command=='prompt' else {}));result=c.until('response',key)
                self.assertTrue(result['success']);end,=[r for r in c.seen if r['type']=='cache_warm_end']
                self.assertFalse(end['success']);self.assertTrue(end['aborted']);self.assertTrue(end['requestOutcomeUnknown'])
                peer.release.set()
                if command=='prompt':self.assertFalse(c.until('agent_settled')['aborted']);c.call('abort')
                self.assertEqual(len(peer.requests),3 if command=='prompt' else 2)
                self.assertNotIn('cacheWarm',c.call('get_session_stats'));self.assertNotIn('cache_warm',pack(c.call('get_entries')))
                self.assertFalse(any(r['type']=='entry_appended' for r in c.seen))

    def test_warm_oversize_queue_request_cannot_cancel_an_accepted_refresh(self):
        large='x'*((8<<20)-256)
        for active in (False,True):
            entered=threading.Event()
            def reply(peer,i):
                if i==1:
                    entered.set();peer.server.release.wait(6);peer.reply(warm_reply());return
                peer.reply(relay(byok()))
            with self.subTest(active=active),endpoint(reply) as peer,self.rpc('--no-session',*flags(peer,100 if active else 50000)) as c:
                ask(c,'test')
                if active:c.until('cache_warm_start');self.assertTrue(entered.wait(4))
                self.assertEqual(c.call('steer',message=large,ok=False),'LimitExceeded')
                state=c.call('get_state');self.assertEqual(state['pendingMessageCount'],0)
                self.assertEqual(state['cacheWarming']['state'],'refreshing' if active else 'scheduled')
                if active:
                    peer.release.set();self.assertTrue(c.until('cache_warm_end')['success'])
                    self.assertEqual(c.call('get_session_stats')['cacheWarm']['cost'],.25)
                else:c.call('abort')
                self.assertEqual(len(peer.requests),2 if active else 1)

    def test_warm_failed_switch_preflight_keeps_pending_and_inflight_work(self):
        self.user_home();entered=threading.Event()
        def reply(peer,i):
            if i==1:
                entered.set();peer.server.release.wait(5);peer.reply(warm_reply());return
            peer.reply(relay(byok()))
        with endpoint(reply) as peer,self.rpc('--session-id','source',*flags(peer,350)) as c:
            ask(c,'first')
            self.assertEqual(c.call('switch_session',sessionPath='absent',ok=False),'SessionNotFound')
            self.assertEqual(c.call('get_state')['cacheWarming']['state'],'scheduled')
            c.until('cache_warm_start');self.assertTrue(entered.wait(4))
            for target,err in [('source','SessionBusy'),('missing','SessionNotFound')]:
                self.assertEqual(c.call('switch_session',sessionPath=target,ok=False),err)
                self.assertEqual(c.call('get_state')['cacheWarming']['state'],'refreshing')
            peer.release.set();self.assertTrue(c.until('cache_warm_end')['success'])
            self.assertEqual(c.call('get_session_stats')['cacheWarm']['cost'],.25)
            self.assertEqual(len(peer.requests),2)

    def test_warm_known_prompt_without_output_can_qualify(self):
        with Server([relay(dict(prompt_tokens=200000)),warm_reply()]) as peer,self.rpc('--no-session',*flags(peer,100,input=5,cacheRead=.5,cacheWrite=6.25)) as c:
            ask(c,'first');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'scheduled')
            self.assertTrue(c.until('cache_warm_end')['success']);self.assertEqual(len(peer.requests),2)
        with Server([relay(dict(completion_tokens=3,total_tokens=300000))]) as peer,self.rpc('--no-session',*flags(peer,100)) as c:
            ask(c,'no input');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive')
            self.assertEqual(len(peer.requests),1)

    def test_warm_preemption_does_not_block_status_behind_storage_checks(self):
        self.user_home();self.saved('--session-id','destination')
        for command in ('prompt','steer','switch_session','new_session','rho_reload'):
            for cancel in (False,True):
                with self.subTest(command=command,cancel=cancel):self.handoff_after_check(command,cancel)

    def handoff_after_check(self,command,cancel):
        self.script.write_text(pack(dict(responses=[relay(byok()),relay(dict(prompt_tokens=1,completion_tokens=1))])))
        parent,child=socket.socketpair();source=command.replace('_','')+str(cancel)
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--model','m','--base-url','http://127.0.0.1:1/v1',
                '--session-id',source,'--cache-warming',policy(100)],env=dict(self.env,RHO_TEST_WARM_CHECK_FD=str(child.fileno())),
                pass_fds=(child.fileno(),),cwd=self.wd,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                ask(c,'initial');c.until('cache_warm_start');self.assertEqual(parent.recv(1),b'!')
                key=c.send(command,message='new input',sessionPath='destination')
                state=c.call('get_state');self.assertEqual(state['cacheWarming']['state'],'refreshing')
                self.assertEqual(state['sessionId'],source);self.assertFalse(any(r.get('id')==key for r in c.seen))
                self.assertEqual(c.call('prompt',message='cannot overtake',ok=False),'Busy')
                if cancel:
                    stop=c.send('abort');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'refreshing')
                parent.sendall(b'!');result=c.until('response',key)
                if cancel:
                    self.assertEqual(result['error'],'Aborted');self.assertTrue(c.until('response',stop)['success'])
                    self.assertEqual(c.call('get_state')['sessionId'],source)
                else:
                    self.assertTrue(result['success'],result)
                    if command=='prompt':
                        self.assertEqual(result['data']['disposition'],'started');c.until('agent_settled')
                        self.assertEqual(c.call('get_messages')['messages'][-2]['content'][0]['text'],'new input')
                    if command=='steer':self.assertEqual(c.call('clear_queue')['steering'],['new input'])
                    if command=='switch_session':self.assertEqual(c.call('get_state')['sessionId'],'destination')
                    if command=='new_session':self.assertNotEqual(c.call('get_state')['sessionId'],source)
                self.assertFalse(any(r['type']=='entry_appended' for r in c.seen))
                self.assertEqual(sum(r['type']=='agent_start' for r in c.seen),1+int(command=='prompt' and not cancel))
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_warm_sync_keeps_status_responsive_and_confirmed_usage_survives_late_abort(self):
        self.user_home();self.script.write_text(pack(dict(responses=[relay(byok()),warm_reply()])))
        for fail in (False,True):
            parent,child=socket.socketpair();env=dict(self.env,RHO_TEST_WARM_SYNC_FD=str(child.fileno()))
            if fail:env['RHO_TEST_FAIL_WARM_SYNC']='1'
            with self.subTest(fail=fail),parent,child,sp.Popen([self.replay_app,'--mode','rpc','--model','m','--base-url','http://127.0.0.1:1/v1',
                    '--session-id','sync'+str(fail),'--cache-warming',policy(120)],env=env,pass_fds=(child.fileno(),),cwd=self.wd,
                    stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                c=Client(proc);parent.settimeout(4)
                try:
                    ask(c,'first');before=c.call('get_messages');c.until('cache_warm_start')
                    self.assertEqual(parent.recv(1),b'!');key=c.send('abort');state=c.call('get_state')
                    self.assertEqual(state['cacheWarming']['state'],'refreshing');self.assertEqual(c.call('get_entries',ok=False),'Busy')
                    self.assertEqual(c.call('get_messages'),before)
                    self.assertEqual(c.call('prompt',message='not accepted',ok=False),'Busy')
                    self.assertEqual(c.call('new_session',ok=False),'Busy')
                    self.assertFalse([r for r in c.seen if r.get('id')==key or r['type']=='entry_appended'])
                    parent.sendall(b'!');end=c.until('cache_warm_end');ack=c.until('response',key)
                    receipts=[r['entry'] for r in c.seen if r['type']=='entry_appended']
                    if fail:
                        self.assertFalse(end['success']);self.assertEqual(end['errorMessage'],'SessionSyncFailed')
                        self.assertEqual(ack['error'],'SessionSyncFailed');self.assertFalse(receipts)
                        c.finish(1);self.assertIn(b'sync failed',proc.stderr.read())
                    else:
                        self.assertTrue(end['success'] and ack['success']);self.assertEqual(c.call('get_messages'),before)
                        self.assertEqual(receipts,[c.call('get_entries')['entries'][-1]]);self.assertEqual(receipts[0]['kind'],'cache_warm')
                        self.assertEqual(c.call('get_session_stats')['cost'],6.25);c.finish();self.assertFalse(proc.stderr.read())
                finally:
                    if proc.poll() is None:proc.kill()

    def test_warm_invalid_tool_error_or_empty_meter_cannot_retry_or_execute(self):
        for body,code in [(batch(('write',dict(path='forbidden',content='bad'))),200),(relay(),200),('rate limited',429),('bad',503)]:
            with endpoint(lambda p,i:p.reply(relay(byok())) if not i else p.reply(body,code)) as peer,self.rpc('--no-session',*flags(peer,80),'--allow-effects','write') as c:
                c.call('set_auto_retry',enabled=True);ask(c,'first');self.assertFalse(c.until('cache_warm_end')['success'])
                self.assertFalse(any(r['type'] in ('entry_appended','auto_retry_start','tool_execution_start') for r in c.seen))
                self.assertEqual(c.call('get_session_stats')['cost'],6);self.assertEqual(len(peer.requests),2)
                self.assertFalse((self.wd/'forbidden').exists());self.assertEqual(peer.auth,[[],[]])

    def test_warm_cap_replaces_the_real_limit_and_stale_log_prevents_refresh(self):
        self.auto_settings(enabled=True,contextWindow=12000,reserveTokens=1000,keepRecentTokens=100,maxTokens=42)
        with Server([relay(byok()),warm_reply()]) as peer,self.rpc('--no-session',*flags(peer,100)) as c:
            ask(c,'first');self.assertTrue(c.until('cache_warm_end')['success']);self.assertEqual(peer.requests[0]['max_tokens'],42)
            self.assertEqual(peer.requests[1],dict(peer.requests[0],max_tokens=1))
        with Server([relay(byok())]) as peer,self.rpc('--session-id','moved',*flags(peer,250)) as c:
            ask(c,'first');log,=self.logs();dest=log.with_suffix('.old');log.rename(dest);before=dest.read_bytes()
            self.assertEqual(c.until('cache_warm_end')['errorMessage'],'SessionChanged');self.assertEqual(len(peer.requests),1)
            self.assertEqual(before,dest.read_bytes());self.assertFalse(log.exists())
