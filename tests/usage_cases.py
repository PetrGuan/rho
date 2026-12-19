"""Session accounting is a read-only view of raw entries, not a second run."""
from compaction_cases import answer
from context_cases import compact,edit,message
from contract import Server,pack,stream
from fork_cases import ask
from session_cases import file_rows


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

    def test_usage_busy_and_changed_file_do_not_return_partial_accounting(self):
        log=self.context_log([answer('a',None,'done',usage=meter(2,.5))])
        with Server(['']) as peer,self.rpc('--session','context','--base-url',peer.url,'--model','m') as c:
            c.call('steer',message='waiting');self.assertEqual(c.call('get_session_stats',ok=False),'Busy');c.call('clear_queue')
            c.call('prompt',message='go');self.assertTrue(peer.entered.wait(4));self.assertEqual(c.call('get_session_stats',ok=False),'Busy')
            c.call('abort');peer.release.set();self.assertEqual(len(peer.requests),1)
            with log.open('ab') as f:f.write(b'\n')
            self.assertEqual(c.call('get_session_stats',ok=False),'SessionChanged');self.assertTrue(c.call('get_state')['sessionId'])
