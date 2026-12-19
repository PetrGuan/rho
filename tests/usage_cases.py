"""Session accounting is a read-only view of raw entries, not a second run."""
import json
import select
import socket
import subprocess as sp
from compaction_cases import answer,split
from rpc_cases import Client
from context_cases import compact,edit,message
from contract import Server,pack,stream
from fork_cases import ask
from session_cases import file_rows
from transport_cases import endpoint


def meter(n,cost,reported=True,**fields):
    usage=dict(input=n,output=0,cacheRead=0,cacheWrite=0)
    usage.update(fields);usage['totalTokens']=sum(usage[k] for k in ('input','output','cacheRead','cacheWrite'))
    if cost is not None:usage['cost']=dict(input=0,output=0,cacheRead=0,cacheWrite=0,total=cost,totalFromProvider=reported)
    return usage


def data(value):return 'data: '+pack(value)+'\n\n'


def relay(*usage,model='physical'):
    first=data(dict(model=model,choices=[dict(delta=dict(content='answer'),finish_reason='stop')]))
    return first+''.join(data(dict(choices=[],usage=u)) for u in usage)+'data: [DONE]\n\n'


def byok():
    return dict(prompt_tokens=10,completion_tokens=4,total_tokens=14,prompt_tokens_details=dict(cached_tokens=2,cache_write_tokens=1),
                completion_tokens_details=dict(reasoning_tokens=2,image_tokens=1),cost=1,is_byok=True,
                cost_details=dict(upstream_inference_cost=None,upstream_inference_prompt_cost=2,upstream_inference_completions_cost=3,server_tool_cost=1))


class UsageCases:
    def test_usage_cache_refresh_without_any_cache_counter_is_not_hit_evidence(self):
        rows=[answer('a',None,'one',usage=meter(200000,1)),
              dict(type='usage',id='warm',parentId='a',kind='cache_warm',provider='local',model='m',usage=meter(200000,1)),
              answer('b','warm','two',usage=meter(110000,1))]
        self.context_log(rows)
        with self.rpc('--session','context') as c:
            stats=c.call('get_session_stats');self.assertNotIn('cacheWaste',stats)
            self.assertEqual(stats['cacheWarm']['tokens']['total'],200000);self.assertEqual(stats['cost'],3)

    def test_usage_cache_timestamps_fall_back_to_rows_and_prefer_message_time(self):
        first=answer('a',None,'one',usage=meter(0,1,cacheRead=9000));second=answer('b','a','two',usage=meter(6000,1))
        first['timestamp']='2026-01-01T12:00:00.005Z';second['timestamp']='2026-01-01T12:00:05.005Z'
        for row in (first,second):del row['message']['timestamp']
        self.context_log([first,second])
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('get_session_stats')['cacheWaste']['lastMiss']['idleMs'],5000)
        first['message']['timestamp']=100;second['message']['timestamp']=260
        self.context_log([first,second],name='precise')
        with self.rpc('--session','precise') as c:
            self.assertEqual(c.call('get_session_stats')['cacheWaste']['lastMiss']['idleMs'],160)

    def test_usage_cache_miss_estimate_is_not_an_extra_charge_and_preserves_reset_boundaries(self):
        first=answer('one',None,'a',usage=meter(0,1,cacheWrite=100000),responseModel='served')
        second=answer('two','one','b',usage=meter(0,1,cacheRead=100000,cacheWrite=5000),responseModel='served')
        u=meter(19000,3,cacheWrite=90000,cacheRead=1000);u['cost'].update(input=.07125,cacheWrite=.3375,cacheRead=.0003)
        third=answer('three','two','c',usage=u,responseModel='other');third['message']['timestamp']=540100
        rows=[first,second,third,compact('cp','three','three','short'),answer('four','cp','d',usage=meter(0,1,cacheWrite=30000))]
        rows[3]['usage']=meter(1,2)
        log=self.context_log(rows);before=log.read_bytes()
        with self.rpc('--session','context') as c:
            stats=c.call('get_session_stats');self.assertEqual(stats,c.call('get_session_stats'))
            waste=stats['cacheWaste'];self.assertEqual(stats['cost'],8);self.assertEqual(waste['missCount'],1)
            self.assertEqual(waste['missedTokens'],104000);self.assertAlmostEqual(waste['missedCost'],.3588)
            self.assertEqual(waste['lastMiss']['idleMs'],540000);self.assertTrue(waste['lastMiss']['modelChanged'])
            self.assertEqual(stats['tokens']['total'],345001)
        self.assertEqual(log.read_bytes(),before)

    def test_usage_cache_warm_timestamp_and_response_model_survive_resume(self):
        from warming_cases import flags
        def charge(n,hits,bill):
            return relay(dict(prompt_tokens=n,completion_tokens=1,prompt_tokens_details=dict(cached_tokens=hits),is_byok=False,cost=bill))
        self.user_home()
        for mode in (['--no-session'],['--session-id','cold']):
            with Server([charge(200000,0,.25),charge(200000,200000,.125),charge(110000,1024,.5)]) as peer,self.rpc(
                    *mode,*flags(peer,120,input=5,cacheRead=.5,cacheWrite=6.25)) as c:
                ask(c,'one');self.assertTrue(c.until('cache_warm_end')['success'])
                self.assertNotIn('cacheWaste',c.call('get_session_stats'));ask(c,'two')
                stats=c.call('get_session_stats');waste=stats['cacheWaste']
                self.assertEqual(waste['missedTokens'],108976);self.assertEqual(waste['missCount'],1)
                self.assertIsNone(waste['missedCost']);self.assertIsNone(waste['lastMiss']['missedCost'])
                self.assertIs(waste['lastMiss']['modelChanged'],False);self.assertGreaterEqual(waste['lastMiss']['idleMs'],0)
                self.assertEqual(stats['cost'],.875);self.assertEqual(stats['cacheWarm']['cost'],.125);self.assertEqual(stats['nonWarm']['cost'],.75)
                self.assertEqual(len(peer.requests),3);self.assertEqual(c.call('get_state')['model']['id'],'m')
        with self.rpc('--session','cold','--model','m') as c:self.assertEqual(c.call('get_session_stats'),stats)

    def test_usage_raw_branches_hidden_attempts_tools_warm_and_summaries_once(self):
        call=dict(type='toolCall',id='call',name='read',arguments=dict(path='x'))
        rows=[message('user',None,'user','task'),
              message('a','user','assistant',[call],provider='local',model='m',responseModel='actual',stopReason='toolUse',
                      usage=meter(1,.5,output=2,cacheRead=3,cacheWrite=4,cacheWrite1h=2,reasoning=1,imageOutput=1)),
              message('r','a','toolResult','result',toolName='read',toolCallId='call',usage=meter(5,1),details=dict(nestedToolCalls=[dict(usage=meter(4,1))])),
              answer('side','r','not on active branch',usage=meter(9,.75)),
              answer('hidden','r','invisible',usage=meter(7,0)),edit('hide','hidden','hidden',None),
              dict(type='usage',id='warm',parentId='hide',kind='cache_warm',provider='local',model='actual',usage=meter(2,.25,output=1,cacheRead=97)),
              dict(type='usage',id='zero',parentId='warm',kind='other',provider='local',model='empty',usage=meter(0,0)),
              message('later','zero','user','more'),dict(compact('cp','later','later','brief'),usage=meter(2,2)),
              dict(type='branch_summary',id='branch',parentId='cp',fromId='side',summary='handoff',usage=meter(3,3,False))]
        log=self.context_log(rows);before=log.read_bytes()
        for _ in range(2):
            with self.rpc('--session','context','--model','m') as c:
                s=c.call('get_session_stats');self.assertEqual(s,c.call('get_session_stats'))
                self.assertEqual(s['sessionId'],'context');self.assertEqual(s['sessionFile'],str(log))
                self.assertEqual([s[k] for k in ('userMessages','assistantMessages','toolCalls','toolResults','totalMessages')],[2,3,1,1,6])
                self.assertEqual(s['tokens'],dict(input=29,output=3,cacheRead=100,cacheWrite=4,reasoning=1,imageOutput=1,cacheWrite1h=2,total=136))
                self.assertEqual(s['cost'],7.5);self.assertFalse(s['totalFromProvider'])
                self.assertEqual(s['cacheWarm']['tokens']['total'],100);self.assertEqual(s['cacheWarm']['cost'],.25)
                self.assertTrue(s['cacheWarm']['totalFromProvider']);self.assertEqual(s['nonWarm']['tokens']['total'],36)
                self.assertEqual([(g['key'],g['tokens'],g['cost'],g['totalFromProvider']) for g in s['costBreakdown']],
                                 [('Tools/summaries',10,6,False),('local/actual',110,.75,True),('local/m',16,.75,True)])
                self.assertEqual(s['contextUsage'],dict(tokens=None,percent=None,contextWindow=128000))
                self.assertEqual(c.call('get_state')['model']['id'],'m')
                c.call('rho_navigate_tree',entryId='side');again=c.call('get_session_stats')
                self.assertEqual(again['costBreakdown'],s['costBreakdown']);self.assertIsNotNone(again['contextUsage']['tokens'])
                c.call('clone');clone=c.call('get_session_stats')
                self.assertEqual(clone['tokens']['total'],24);self.assertEqual(clone['cost'],2.25);self.assertTrue(clone['totalFromProvider'])
                self.assertNotIn('cacheWarm',clone);self.assertNotEqual(clone['sessionId'],s['sessionId'])
        self.assertEqual(log.read_bytes(),before)

    def test_usage_local_relay_cumulative_byok_prices_survive_resume_without_billing_again(self):
        self.user_home();bill=byok();estimate=meter(3,1,False)
        log=self.context_log([message('u',None,'user','first'),answer('a','u','estimated',usage=estimate)])
        with Server([relay(bill,bill)]) as peer,self.rpc('--session','context','--base-url',peer.url,'--model','m') as c:
            ask(c,'second');s=c.call('get_session_stats');self.assertEqual(s['cost'],7);self.assertFalse(s['totalFromProvider'])
            self.assertEqual(s['tokens'],dict(input=10,output=4,cacheRead=2,cacheWrite=1,total=17,reasoning=2,imageOutput=1))
            self.assertEqual(s['contextUsage']['tokens'],14);self.assertEqual(s['contextUsage']['percent'],14/128000*100)
            self.assertEqual([(b['key'],b['cost'],b['totalFromProvider']) for b in s['costBreakdown']],[('local/physical',6,True),('local/m',1,False)])
            last=c.call('get_messages')['messages'][-1];self.assertEqual(last['usage']['cost'],dict(total=6,totalFromProvider=True))
            self.assertEqual(last['responseModel'],'physical');self.assertEqual(c.call('get_state')['model']['id'],'m')
            self.assertEqual(len(peer.requests),1);self.assertNotIn('totalFromProvider',pack(peer.requests))
        before=log.read_bytes();self.assertEqual(file_rows(log)[-1]['message'],last)
        with self.rpc('--session','context','--model','m') as c:
            self.assertEqual(c.call('get_session_stats'),s);self.assertEqual(c.call('get_messages')['messages'][-1],last)
        self.assertEqual(log.read_bytes(),before)

    def test_usage_memory_checkpoint_keeps_all_charges_and_context_needs_new_meter(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        priced=relay(byok());zero=relay(dict(byok(),is_byok=False,cost=0));unpriced=stream([dict(content='done')])
        for mode in (['--no-session'],['--session-id','durable']):
            with self.rpc(*mode,'--model','m',script=dict(responses=[priced,zero,priced,priced,unpriced])) as c:
                empty=c.call('get_session_stats');self.assertEqual(empty['cost'],0);self.assertFalse(empty['totalFromProvider'])
                self.assertEqual(empty['totalMessages'],0);self.assertFalse(empty['costBreakdown']);self.assertNotIn('sessionFile',empty)
                ask(c,'first');ask(c,'second');initial=c.call('get_session_stats')
                self.assertTrue(initial['totalFromProvider']);self.assertEqual(initial['cost'],6);self.assertEqual(initial['tokens']['total'],28)
                cp=c.call('compact');self.assertEqual(cp['usage']['cost'],dict(total=12,totalFromProvider=True))
                self.assertEqual(cp['usage']['imageOutput'],2);self.assertEqual(cp['usage']['reasoning'],4)
                s=c.call('get_session_stats');self.assertEqual(s['totalMessages'],initial['totalMessages'])
                self.assertEqual(s['cost'],18);self.assertEqual(s['tokens']['total'],56);self.assertIsNone(s['contextUsage']['tokens'])
                self.assertEqual(s['costBreakdown'][0]['key'],'Tools/summaries');self.assertEqual(s['costBreakdown'][0]['tokens'],28)
                c.call('clone');self.assertEqual(c.call('get_session_stats')['cost'],18)
                ask(c,'third');s=c.call('get_session_stats');self.assertEqual(s['tokens']['total'],68)
                self.assertIsNone(s['cost']);self.assertFalse(s['totalFromProvider']);self.assertEqual(s['contextUsage']['tokens'],12)
                self.assertIsNone(s['costBreakdown'][-1]['cost']);self.assertEqual(s['costBreakdown'][0]['cost'],12)
                c.call('new_session');self.assertEqual(c.call('get_session_stats')['tokens']['total'],0)
            self.assertEqual(len([r for r in c.trace if r['type']=='request']),5)
            if mode[0]=='--no-session':self.assertFalse(self.logs())

    def test_usage_split_total_only_is_not_overwritten_by_the_other_segment(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        billed=relay(byok());total_only=relay(dict(total_tokens=100,cost=2,is_byok=False))
        for mode in (['--no-session'],['--session-id','saved']):
            with self.rpc(*mode,'--model','m',script=dict(responses=[billed,billed,total_only,billed])) as c:
                ask(c,'first');ask(c,'second');cp=c.call('compact')
                self.assertEqual(cp['usage']['totalTokens'],114);self.assertEqual(cp['usage']['cost']['total'],8)
                s=c.call('get_session_stats');self.assertEqual(s['tokens']['total'],142)
                self.assertEqual(next(g for g in s['costBreakdown'] if g['key']=='Tools/summaries')['tokens'],114)
        with self.rpc('--session','saved','--model','m') as c:self.assertEqual(c.call('get_session_stats'),s)

    def test_usage_old_unmetered_summaries_leave_model_groups_priced_but_total_unknown(self):
        for kind in ('branch_summary','compaction'):
            with self.subTest(kind=kind):
                checkpoint=compact('cp','a','u','history') if kind=='compaction' else dict(type=kind,id='bs',parentId='a',fromId='side',summary='old')
                self.context_log([message('u',None,'user','old'),answer('a','u','priced',usage=meter(8,1)),checkpoint],name=kind)
                with self.rpc('--session',kind) as c:
                    s=c.call('get_session_stats');self.assertIsNone(s['cost']);self.assertFalse(s['totalFromProvider'])
                    self.assertEqual(s['costBreakdown'][0]['cost'],1);self.assertTrue(s['costBreakdown'][0]['totalFromProvider'])

    def test_usage_summary_second_post_timeout_invalidates_first_total_not_tokens(self):
        log=self.prepare_summary(split());before=log.read_bytes()
        with Server([relay(byok()),'']) as peer,self.rpc('--session','context','--model','m','--base-url',peer.url,'--header-timeout-ms','200') as c:
            self.assertEqual(c.call('compact',ok=False),'HttpHeadersTimeout')
            end,=[r for r in c.seen if r['type']=='compaction_end'];self.assertTrue(end['requestOutcomeUnknown'])
            self.assertEqual(end['usage']['totalTokens'],14);self.assertNotIn('cost',end['usage'])
        self.assertEqual(len(peer.requests),2);self.assertEqual(log.read_bytes(),before)

    def test_usage_filtered_second_summary_is_a_known_response_with_unknown_price(self):
        log=self.prepare_summary(split());before=log.read_bytes()
        filtered=data(dict(choices=[dict(delta={},finish_reason='content_filter')]))+'data: [DONE]\n\n'
        with Server([relay(byok()),filtered]) as peer,self.rpc('--session','context','--model','m','--base-url',peer.url) as c:
            self.assertEqual(c.call('compact',ok=False),'InvalidFinishReason')
            end,=[r for r in c.seen if r['type']=='compaction_end'];self.assertNotIn('requestOutcomeUnknown',end)
            self.assertEqual(end['usage']['totalTokens'],14);self.assertNotIn('cost',end['usage'])
        self.assertEqual(len(peer.requests),2);self.assertEqual(log.read_bytes(),before)

    def test_usage_short_http_body_cannot_certify_an_interim_charge(self):
        def short(peer,_):
            raw=relay(byok()).encode();peer.headers_for(size=len(raw)+10);peer.wfile.write(raw)
        with endpoint(short) as peer,self.rpc('--no-session','--model','m','--base-url',peer.url) as c:
            c.call('prompt',message='test');c.until('agent_settled')
            m=c.call('get_messages')['messages'][-1];self.assertTrue(m['requestOutcomeUnknown']);self.assertNotIn('cost',m['usage'])
            s=c.call('get_session_stats');self.assertIsNone(s['cost']);self.assertFalse(s['totalFromProvider']);self.assertEqual(s['tokens']['total'],14)
        self.assertEqual(len(peer.requests),1)

    def test_usage_unmetered_summary_segment_cannot_inherit_a_billed_total(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        priced=relay(byok());unpriced=relay()
        for halves in ([priced,unpriced],[unpriced,priced]):
            with self.rpc('--no-session','--model','m',script=dict(responses=[priced,priced,*halves])) as c:
                ask(c,'first');ask(c,'second');cp=c.call('compact')
                self.assertEqual(cp['usage']['totalTokens'],14);self.assertNotIn('cost',cp['usage'])
                s=c.call('get_session_stats');self.assertIsNone(s['cost']);self.assertFalse(s['totalFromProvider'])
                self.assertEqual(s['tokens']['total'],42)

    def test_usage_known_zero_missing_invalid_and_stale_totals_are_distinct(self):
        whole=dict(byok(),cost_details=dict(upstream_inference_cost=.25,upstream_inference_prompt_cost=13,upstream_inference_completions_cost=12))
        cases=[([whole],1.25),([dict(byok(),cost=0,is_byok=False)],0),([dict(byok(),cost_details=None)],None),
               ([dict(byok(),cost_details={})],None),([dict(byok(),cost=-1)],None),([dict(prompt_tokens=3,cost=1)],None),
               ([whole,dict(completion_tokens=5)],None),([whole,dict(reasoning_tokens=3)],1.25),([whole,dict(cost=None)],None)]
        with self.rpc('--no-session',script=dict(responses=[relay(*parts) for parts,_ in cases])) as c:
            for parts,want in cases:
                c.call('new_session');ask(c,'go');stats=c.call('get_session_stats');self.assertEqual(stats['cost'],want,parts)
                self.assertEqual(stats['totalFromProvider'],want is not None);self.assertEqual(stats['costBreakdown'][0]['cost'],want)
                if 'reasoning_tokens' in parts[-1]:self.assertEqual(stats['tokens']['reasoning'],3)

    def test_usage_response_keys_do_not_alias_and_split_zero_is_preserved(self):
        rows=[]
        for i,(p,m) in enumerate([('a/b','c'),('a','b/c'),('Tools','summaries')]):
            rows.append(dict(type='usage',id=str(i),parentId=None if not i else str(i-1),kind='other',provider=p,model=m,usage=meter(3,0,imageOutput=0)))
        rows.append(dict(compact('cp','2','cp','cp'),usage=meter(2,1)))
        self.context_log(rows)
        with self.rpc('--session','context') as c:
            s=c.call('get_session_stats');self.assertEqual(len(s['costBreakdown']),4)
            self.assertEqual([b.get('provider') for b in s['costBreakdown']],[None,'a/b','a','Tools'])
            self.assertEqual(s['totalMessages'],0);self.assertEqual(s['tokens']['imageOutput'],0);self.assertNotIn('cacheWrite1h',s['tokens'])
            self.assertEqual(s['tokens']['total'],11)

    def test_usage_overflow_and_incomplete_logs_are_not_silent(self):
        cap=2**63-1
        log=self.context_log([answer('a',None,'a',usage=meter(cap,1e308)),answer('b','a','b',usage=meter(2,1e308))])
        with self.rpc('--session','context') as c:
            s=c.call('get_session_stats');self.assertEqual(s['tokens']['total'],cap);self.assertTrue(s['tokens']['overflowed'])
            self.assertIsNone(s['cost']);self.assertFalse(s['totalFromProvider']);self.assertIsNone(s['costBreakdown'][0]['cost'])
        with log.open('ab') as f:f.write(b'{')
        with self.rpc('--session','context',stderr=b'ignored malformed') as c:
            self.assertEqual(c.call('get_session_stats',ok=False),'IncompleteSessionStats');self.assertEqual(c.call('get_state')['messageCount'],2)

    def test_usage_invalid_new_split_never_redirects_continue_to_another_log(self):
        self.context_log([answer('a',None,'old',usage=meter(5,1))],name='old')
        log=self.context_log([answer('a',None,'new',usage=meter(3,1,imageOutput=1))],name='new')
        log.write_bytes(log.read_bytes().replace(b'"imageOutput":1',b'"imageOutput":-1'))
        self.assertIn('InvalidUsageSplit',self.manage('-c','--mode','rpc',fail=True))

    def test_usage_excessive_unique_groups_are_recoverable(self):
        rows=[dict(type='usage',id=str(i),parentId=None if not i else str(i-1),kind='other',provider='local',model=str(i),usage=meter(1,.125)) for i in range(1025)]
        self.context_log(rows)
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('get_session_stats',ok=False),'LimitExceeded')
            self.assertEqual(c.call('get_state')['messageCount'],0);c.call('new_session')
            self.assertEqual(c.call('get_session_stats')['tokens']['total'],0)

    def test_usage_controller_serves_state_and_waits_for_cancelled_reader(self):
        log=self.context_log([answer('a',None,'done',usage=meter(2,.5))]);before=log.read_bytes()
        self.script.write_text(pack(dict(responses=[])));parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session','context'],env=dict(self.env,RHO_TEST_STATS_FD=str(child.fileno())),
                cwd=self.wd,pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                key=c.send('get_session_stats');self.assertEqual(parent.recv(1),b'!')
                state=c.call('get_state');self.assertTrue(state['isReadingStats']);self.assertFalse(state['isCompacting'] or state['isStreaming'])
                for name in ('new_session','get_session_stats','prompt','rho_reload'):
                    self.assertEqual(c.call(name,ok=False),'Busy')
                abort=c.send('abort');self.assertTrue(c.call('get_state')['isReadingStats'])
                self.assertFalse(any(e.get('id') in (abort,key) for e in c.seen));parent.sendall(b'!')
                self.assertEqual(c.until('response',key)['error'],'Aborted');self.assertTrue(c.until('response',abort)['success'])
                self.assertNotIn('isReadingStats',c.call('get_state'));key=c.send('get_session_stats')
                self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!');self.assertEqual(c.until('response',key)['data']['cost'],.5)
                self.assertEqual(c.call('new_session'),dict(cancelled=False));c.finish();self.assertFalse(proc.stderr.read())
                self.assertEqual({r['type'] for r in c.seen},{'response'})
            finally:
                if proc.poll() is None:proc.kill()
        self.assertEqual(log.read_bytes(),before)

    def test_usage_eof_under_state_backpressure_is_not_an_explicit_abort(self):
        self.script.write_text(pack(dict(responses=[])))
        for cancel in (False,True):
            parent,child=socket.socketpair()
            with self.subTest(cancel=cancel),parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session'],
                    env=dict(self.env,RHO_TEST_STATS_FD=str(child.fileno())),cwd=self.wd,pass_fds=(child.fileno(),),
                    stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                parent.settimeout(4)
                try:
                    proc.stdin.write(b'{"type":"get_session_stats","id":"first"}\n');proc.stdin.flush()
                    self.assertEqual(parent.recv(1),b'!')
                    large='a'*(1<<20);proc.stdin.write(pack(dict(type='get_state',id=large)).encode()+b'\n');proc.stdin.flush()
                    self.assertTrue(select.select([proc.stdout],[],[],4)[0])
                    if cancel:proc.stdin.write(b'{"type":"abort","id":"stop"}\n')
                    proc.stdin.close();proc.stdin=None
                    state=json.loads(proc.stdout.readline());self.assertEqual(state['id'],large);self.assertTrue(state['data']['isReadingStats'])
                    parent.sendall(b'!');out,err=proc.communicate(timeout=6);self.assertEqual((proc.returncode,err),(0,b''))
                    replies=list(map(json.loads,out.splitlines()));self.assertEqual([r['id'] for r in replies],['first','stop'] if cancel else ['first'])
                    if cancel:self.assertEqual(replies[0]['error'],'Aborted');self.assertTrue(replies[1]['success'])
                    else:self.assertTrue(replies[0]['success'],replies[0])
                finally:
                    if proc.poll() is None:proc.kill()

    def test_usage_rpc_eof_answers_the_read_only_request(self):
        log=self.context_log([answer('a',None,'done',usage=meter(2,.5))]);before=log.read_bytes()
        p=sp.run([self.app,'--mode','rpc','--session','context'],env=self.env,cwd=self.wd,
                 input=b'{"type":"get_session_stats","id":"last"}',capture_output=True,timeout=6,check=True)
        self.assertEqual(json.loads(p.stdout)['data']['cost'],.5);self.assertFalse(p.stderr);self.assertEqual(log.read_bytes(),before)

    def test_usage_busy_and_changed_file_do_not_return_partial_accounting(self):
        log=self.context_log([answer('a',None,'done',usage=meter(2,.5))])
        with Server(['']) as peer,self.rpc('--session','context','--base-url',peer.url,'--model','m') as c:
            c.call('steer',message='waiting');self.assertEqual(c.call('get_session_stats',ok=False),'Busy');c.call('clear_queue')
            c.call('prompt',message='go');self.assertTrue(peer.entered.wait(4));self.assertEqual(c.call('get_session_stats',ok=False),'Busy')
            c.call('abort');peer.release.set();self.assertEqual(len(peer.requests),1)
            with log.open('ab') as f:f.write(b'\n')
            self.assertEqual(c.call('get_session_stats',ok=False),'SessionChanged');self.assertTrue(c.call('get_state')['sessionId'])
