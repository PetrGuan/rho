"""Virtual selection vs actual requests, journal branches and local-only replay."""
import json
import socket
import time
import subprocess as sp
from contract import CASES,pack,stream,Server
from fork_cases import ask
from recovery_cases import completion,events
from session_cases import file_rows
from usage_cases import relay,byok

TARGETS=[dict(id='small',contextWindow=1024,maxTokens=192,maxThinking='off',images=False),
         dict(id='large',contextWindow=50000,maxThinking='high'),
         dict(id='second-router',contextWindow=2048,virtual=True),
         dict(id='unavailable',contextWindow=4096,available=False)]
FLAGS=['--model','auto','--thinking','max']


def script(decisions,responses,**extra):
    choices=[dict(id=entry) if isinstance(entry,str) else entry for entry in decisions]
    return dict(routing=dict(id='auto',targets=TARGETS,decisions=choices),responses=responses,**extra)


def routes(c):return [event for event in c.trace if event['type']=='route']
def requests(c):return [event['body'] for event in c.trace if event['type']=='request']
def states(rows):return [row for row in rows if row.get('customType')=='rho.virtual-model-state']
def choice(model,turn):return dict(id=model,state=dict(tokenCount=turn,category='router-only'))


def selected(c):
    row=c.call('get_state')
    assert row['model']==dict(provider='local',id='auto',api='rho-virtual') and row['thinkingLevel']=='max'


class VirtualCases:
    def test_virtual_retry_and_tool_continuation_use_physical_identity_and_independent_levels(self):
        self.retry_settings();(self.wd/'example.txt').write_text('isolated sample')
        answers=['',CASES['read'][0].replace('"mock"','"large"'),relay(byok(),model='small')]
        fixture=script([choice('large',1),choice('large',1),choice('small',2)],answers,refused_at=1)
        for flags in (['--no-session'],['--session-id','routed']):
            with self.rpc(*FLAGS,*flags,script=fixture) as c:
                selected(c);ask(c,'inspect');selected(c)
                messages=c.call('get_messages')['messages'];records=c.call('get_entries')['entries']
                stats=c.call('get_session_stats');self.assertEqual(stats['contextUsage']['contextWindow'],1024)
                self.assertEqual({item['model'] for item in stats['costBreakdown']},{'large','small'})
                self.assertEqual([(m['model'],m['thinkingLevel']) for m in messages if m['role']=='assistant'],[('large','high'),('small','off')])
                self.assertNotIn('router-only',pack(messages));self.assertNotIn('router-only',pack(events(c,'agent_end')))
                published=states([e['entry'] for e in events(c,'entry_appended')])
                self.assertEqual(states(records),published);self.assertEqual([r['data']['state']['tokenCount'] for r in published],[1,2])
            first,retry,continuation=routes(c)
            self.assertEqual([r['reason'] for r in routes(c)],['user','retry','continuation'])
            self.assertEqual((retry['failed'],retry['stop'],continuation['previous']),('large','error','large'))
            self.assertNotIn('state',first);self.assertEqual(retry['state'],continuation['state'])
            bodies=requests(c);self.assertEqual([b['model'] for b in bodies],['large','large','small'])
            self.assertEqual(bodies[0],bodies[1]);self.assertNotIn('router-only',pack(bodies))
            self.assertEqual(bodies[0]['reasoning_effort'],'high');self.assertNotIn('reasoning_effort',bodies[-1]);self.assertEqual(bodies[-1]['max_tokens'],192)
            self.assertEqual(bodies[-1]['messages'][-1]['content'],'isolated sample')
            self.assertEqual(len(events(c,'tool_execution_start')),1)
        log,=self.logs();change,=[r for r in file_rows(log) if r['type']=='model_change'];self.assertEqual((change['modelId'],change['rhoVirtual']),('auto',True))

    def test_virtual_failure_keeps_previous_limits_and_never_reports_a_fake_request(self):
        bad=[('unknown','UnknownPhysicalModel'),('auto','RecursiveModelRoute'),('second-router','RecursiveModelRoute'),
             ('unavailable','PhysicalModelUnavailable'),(dict(id='small',fail=True),'ModelRoutingFailed'),
             (dict(id='small',state='x'*16385),'InvalidRouteState')]
        for flags in (['--no-session'],['--session-id','failed']):
            fixture=script(['large']+[dict(id=v,state=1) if isinstance(v,str) else v for v,_ in bad],[relay(byok(),model='large')])
            with self.rpc(*FLAGS,*flags,script=fixture) as c:
                ask(c,'first');before=c.call('get_session_stats')
                for _,problem in bad:
                    ask(c,'again');selected(c);m=c.call('get_messages')['messages'][-1]
                    self.assertEqual((m['model'],m['api'],m['stopReason'],m['errorMessage']),('auto','rho-virtual','error',problem))
                    self.assertNotIn('usage',m);self.assertNotIn('requestOutcomeUnknown',m)
                    updated=c.call('get_session_stats');self.assertEqual(updated['contextUsage']['contextWindow'],50000)
                    for field in ('cost','costBreakdown','tokens'):self.assertEqual(updated[field],before[field])
                self.assertEqual(states(c.call('get_entries')['entries']),[])
            self.assertEqual(len(requests(c)),1)
            self.assertTrue(all(r['previous']=='large' and 'failed' not in r for r in routes(c)[1:]))

    def test_virtual_smaller_physical_window_compacts_once_without_rerouting_or_losing_input(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=1024)
        for flags in (['--no-session'],['--session-id','threshold']):
            fixture=script([choice('large',1),choice('small',2),choice('large',99)],
                           [completion('x'*8000),completion('summary'),completion('final')])
            with self.rpc(*FLAGS,*flags,'--no-tools',script=fixture) as c:
                ask(c,'initial');self.assertFalse(events(c,'compaction_start'))
                self.assertEqual(c.call('get_session_stats')['contextUsage']['contextWindow'],50000)
                ask(c,'next');selected(c)
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
                self.assertEqual([r['data']['state']['tokenCount'] for r in states(c.call('get_entries')['entries'])],[1,2])
                self.assertEqual(c.call('get_session_stats')['contextUsage']['contextWindow'],1024)
            self.assertEqual([r['reason'] for r in routes(c)],['user','user','direct'])
            self.assertNotIn('state',routes(c)[2]);bodies=requests(c)
            self.assertEqual([row['model'] for row in bodies],['large','large','small'])
            self.assertNotIn('x'*100,pack(bodies[-1]));self.assertIn('summary',pack(bodies[-1]));self.assertIn('next',pack(bodies[-1]))
            self.assertEqual(sum(m['role']=='system' for m in bodies[-1]['messages']),1)

    def test_virtual_smaller_tool_continuation_window_keeps_the_pair(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=1024)
        (self.wd/'example.txt').write_text('from tool')
        for flags in (['--no-session'],['--session-id','tools']):
            fixture=script(['large','small','large'],[CASES['read'][0].replace('"mock"','"large"'),completion('tool context'),completion('ok')])
            with self.rpc(*FLAGS,*flags,script=fixture) as c:
                ask(c,'x'*8000);selected(c);self.assertEqual(len(events(c,'tool_execution_start')),1)
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
            self.assertEqual([r['reason'] for r in routes(c)],['user','continuation','direct'])
            body=requests(c)[-1];self.assertEqual(body['model'],'small');call,result=body['messages'][-2:]
            self.assertEqual((result['role'],result['tool_call_id'],result['content']),('tool',call['tool_calls'][0]['id'],'from tool'))

    def test_virtual_compact_and_retry_delivers_the_failed_physical_response_once(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=50000)
        for flags in (['--no-session'],['--session-id','recovery']):
            fixture=script([choice('large',1),choice('large',2),'large',choice('small',3)],
                           [completion('earlier'),'',completion('handoff'),completion('final')],overflow_at=2)
            with self.rpc(*flags,*FLAGS,'--no-tools',script=fixture) as c:
                ask(c,'earlier question '*100);ask(c,'latest');selected(c)
                self.assertEqual([e['willRetry'] for e in events(c,'compaction_end')],[True])
                self.assertEqual(c.call('get_last_assistant_text')['text'],'final')
                self.assertEqual(len(states(c.call('get_entries')['entries'])),3)
            self.assertEqual([r['reason'] for r in routes(c)],['user','user','direct','retry'])
            retry=routes(c)[-1];self.assertEqual((retry['failed'],retry['stop'],retry['state']['tokenCount']),('large','error',2))
            self.assertEqual([r['model'] for r in requests(c)],['large','large','large','small'])
            self.assertIn('latest',pack(requests(c)[-1]));self.assertNotIn('ContextLengthExceeded',pack(requests(c)[-1]))

    def test_virtual_state_survives_split_direct_summary_and_resumes_without_changing_selection(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        for flags in (['--no-session'],['--session-id','split']):
            fixture=script([choice('small',1),choice('large',2),choice('large',99),'small'],
                           list(map(completion,['first','second','history','prefix','third'])))
            with self.rpc(*FLAGS,*flags,script=fixture) as c:
                ask(c,'one');ask(c,'two');c.call('compact');ask(c,'three');selected(c)
                self.assertEqual(len(states(c.call('get_entries')['entries'])),2)
            self.assertEqual([r['reason'] for r in routes(c)],['user','user','direct','user'])
            self.assertEqual([r['model'] for r in requests(c)],['small','large','large','large','small'])
            self.assertNotIn('state',routes(c)[2]);self.assertEqual(routes(c)[-1]['state']['tokenCount'],2)
        with self.rpc('--session','split',script=script(['large'],[completion('again')])) as c:
            selected(c);ask(c,'again');selected(c)
        self.assertEqual(routes(c)[0]['state']['tokenCount'],2)
        with Server([]) as peer:
            self.assertIn('VirtualModelUnavailable',self.manage('--session','split','--base-url',peer.url,'-p','no',fail=True))
            self.assertFalse(peer.requests)
        with self.rpc() as c:
            before=c.call('get_state');self.assertEqual(c.call('switch_session',sessionPath='split',ok=False),'VirtualModelUnavailable')
            self.assertEqual(c.call('get_state'),before)
        from inventory_cases import save
        from pathlib import Path
        save(Path(self.env['HOME'])/'.rho/agent/models.json',dict(providers=dict(local=dict(models=[dict(id='auto'),dict(id='other')]))))
        with Server([]) as peer,self.rpc('--session','split','--model','other','--models','other,auto','--base-url',peer.url) as c:
            self.assertEqual(c.call('cycle_model',ok=False),'VirtualModelUnavailable')
            self.assertEqual(c.call('get_state')['model']['id'],'other');self.assertFalse(peer.requests)

    def test_virtual_branch_state_follows_parent_links_and_new_session_clears_it(self):
        for flags in (['--no-session'],['--session-id','scoped']):
            fixture=script([choice('large',1),choice('small',2),choice('large',3),choice('small',4)],[completion('answer')]*4)
            with self.rpc(*FLAGS,*flags,script=fixture) as c:
                ask(c,'one');leaf=c.call('get_entries')['leafId'];ask(c,'two')
                c.call('fork',position='at',entryId=leaf);ask(c,'fork');selected(c)
                self.assertEqual([r['data']['state']['tokenCount'] for r in states(c.call('get_entries')['entries'])],[1,3])
                c.call('new_session');ask(c,'fresh');selected(c)
            self.assertEqual([r.get('state',{}).get('tokenCount') for r in routes(c)],[None,1,1,None])

    def test_virtual_truncation_recovery_keeps_the_physical_failed_model_and_state(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=50000)
        fixture=script(['large',choice('small',1),'large','large'],[completion('old'),completion('',1014,0,'length'),completion('handoff'),completion('ok')])
        with self.rpc(*FLAGS,'--no-session','--no-tools',script=fixture) as c:
            ask(c,'previous '*100);ask(c,'retry this');selected(c)
            self.assertEqual(c.call('get_last_assistant_text')['text'],'ok')
        self.assertEqual([r['reason'] for r in routes(c)],['user','user','direct','retry'])
        last=routes(c)[-1];self.assertEqual((last['failed'],last['stop'],last['state']['tokenCount']),('small','length',1))
        self.assertIn('retry this',pack(requests(c)[-1]))

    def test_virtual_route_failure_during_threshold_never_sends_the_uncompacted_question(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=10000)
        fixture=script(['large','small','unknown','large'],[completion('x'*8000),completion('later')])
        with self.rpc(*FLAGS,'--no-session','--no-tools',script=fixture) as c:
            ask(c,'before');c.call('prompt',message='next')
            result=c.until('agent_settled');self.assertEqual(result['error'],'AutoCompactionFailed')
            self.assertEqual(events(c,'compaction_end')[-1]['errorMessage'],'UnknownPhysicalModel')
            selected(c);ask(c,'new question')
        self.assertEqual([r['model'] for r in requests(c)],['large','large'])
        self.assertEqual([r['reason'] for r in routes(c)],['user','user','direct','user'])

    def test_virtual_non_image_route_only_changes_the_request_projection(self):
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=')
        with self.rpc(*FLAGS,'--no-session',script=script(['small','large'],[completion('ok')]*2)) as c:
            c.call('prompt',message='image',images=[image]);c.until('agent_settled');ask(c,'again')
            self.assertIn(image['data'],pack(c.call('get_messages')))
        first,second=requests(c);self.assertNotIn(image['data'],pack(first));self.assertIn(image['data'],pack(second))

    def test_virtual_import_of_a_literal_local_question_requires_explicit_reselection(self):
        from pathlib import Path
        self.user_home()
        with Server([completion('ok')]) as peer,self.rpc('--base-url',peer.url,'--model','auto','--no-session') as c:
            ask(c,'original');user,=c.call('get_fork_messages')['messages']
            c.call('fork',position='at',entryId=user['entryId'])
            path=Path(c.call('rho_export_jsonl')['path']);rows=file_rows(path)[1:]
            self.assertEqual(rows,c.call('get_entries')['entries']);self.assertEqual(rows[-1]['id'],user['entryId'])
            self.assertEqual(rows[0]['modelId'],'auto');self.assertNotIn('rhoVirtual',rows[0])
        name=self.manage('--import-session',path).strip()
        with self.rpc(script=script([],[])) as c:
            self.assertEqual(c.call('switch_session',sessionPath=name,ok=False),'ExplicitModelRequired')
        self.assertFalse(routes(c) or requests(c))

    def test_virtual_import_cannot_dispatch_a_remote_memory_fork_ending_at_the_question(self):
        from pathlib import Path
        self.user_home()
        with self.rpc('--model','openai/remote','--no-session',script=dict(responses=[completion('answer')])) as c:
            ask(c,'private input');user,=c.call('get_fork_messages')['messages']
            self.assertNotIn('model_change',pack(events(c,'agent_end')))
            c.call('fork',position='at',entryId=user['entryId'])
            self.assertEqual([m['role'] for m in c.call('get_messages')['messages']],['system','user'])
            path=Path(c.call('rho_export_jsonl')['path']);rows=file_rows(path)[1:]
            self.assertEqual(rows,c.call('get_entries')['entries']);self.assertEqual(rows[0]['provider'],'openai')
            self.assertEqual(rows[-1]['id'],user['entryId'])
        name=self.manage('--import-session',path).strip()
        with self.rpc(*FLAGS,script=script([],[])) as c:
            self.assertEqual(c.call('switch_session',sessionPath=name,ok=False),'ExplicitModelRequired')
        self.assertFalse(routes(c) or requests(c))

    def test_virtual_import_checks_physical_answer_metadata_before_keeping_the_selection(self):
        from context_cases import message
        source=self.wd/'bad.jsonl'
        for field,bad,reason in [('model','m'*4097,'InvalidSavedModel'),('thinkingLevel','bogus','InvalidSavedThinking')]:
            with self.subTest(field=field):
                row=message('answer','v','assistant','text',provider='local',model='small',stopReason='stop')
                row['message'][field]=bad
                rows=[dict(type='session',version=3,id='invalid',cwd=str(self.wd)),
                      dict(type='model_change',id='v',parentId=None,provider='local',modelId='auto',rhoVirtual=True),row]
                source.write_text('\n'.join(map(pack,rows)))
                self.assertIn(reason,self.manage('--import-session',source,fail=True))
                self.assertFalse(self.logs())

    def test_virtual_activation_is_not_a_cross_provider_history_grant(self):
        self.saved('--model','openai/remote','--session-id','cloud')
        with self.rpc(*FLAGS,script=script([],[])) as c:
            before=c.call('get_state');self.assertEqual(c.call('switch_session',sessionPath='cloud',ok=False),'ExplicitModelRequired')
            self.assertEqual(c.call('get_state'),before)
        self.assertFalse(routes(c) or requests(c))

    def test_virtual_navigation_keeps_the_saved_virtual_id_until_the_next_commit(self):
        from context_cases import message
        from inventory_cases import save
        state=self.resource_home();save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id='auto'),dict(id='other')]))))
        log=self.context_log([dict(type='model_change',id='v',parentId=None,provider='local',modelId='auto',rhoVirtual=True),
                 message('routed','v','assistant','one',stopReason='stop',provider='local',model='large'),
                 message('latest',None,'assistant','two',stopReason='stop',provider='local',model='other')])
        with Server([]) as peer,self.rpc('--session','context','--model','other','--models','other,auto','--base-url',peer.url) as c:
            before=log.read_bytes();c.call('rho_navigate_tree',entryId='routed')
            self.assertEqual(c.call('cycle_model',ok=False),'VirtualModelUnavailable')
            self.assertEqual(c.call('get_state')['model']['id'],'other');self.assertFalse(peer.requests)
            self.assertEqual(log.read_bytes(),before)

    def test_virtual_restoring_a_literal_of_the_same_name_requires_explicit_reselection(self):
        self.saved('--session-id','old','--model','auto');log,=self.logs();before=log.read_bytes()
        fixture=script(['large'],[completion('ok')]);self.script.write_text(pack(fixture))
        expected=['--provider','local','--expect-model','auto','--expect-leaf',file_rows(log)[-1]['id']]
        for flags in ([],expected):
            p=sp.run([self.replay_app,'--session','old','--mode','rpc',*flags],env=self.env,cwd=self.wd,input=b'',capture_output=True,timeout=5)
            self.assertEqual((p.returncode,p.stdout),(1,b''));self.assertIn(b'explicitly choose',p.stderr)
        with self.rpc(script=fixture) as c:
            self.assertEqual(c.call('switch_session',sessionPath='old',ok=False),'ExplicitModelRequired')
        self.assertEqual(log.read_bytes(),before)
        with self.rpc('--session','old',*FLAGS,script=fixture) as c:
            selected(c);ask(c,'explicit')
        self.assertEqual([r.get('rhoVirtual',False) for r in file_rows(log) if r['type']=='model_change'],[False,True])

    def test_virtual_export_without_router_state_preserves_selection_on_import(self):
        from pathlib import Path
        self.user_home()
        with self.rpc(*FLAGS,'--no-session',script=script(['small'],[completion('first')])) as c:
            ask(c,'start');selected(c);raw=c.call('get_entries')['entries']
            self.assertFalse(states(raw));path=Path(c.call('rho_export_jsonl')['path'])
            self.assertEqual(file_rows(path)[1:],raw)
        name=self.manage('--import-session',path).strip()
        with self.rpc('--session',name,script=script(['large'],[completion('after')])) as c:
            selected(c);ask(c,'second');selected(c)
        self.assertEqual([req['model'] for req in requests(c)],['large'])
        self.assertEqual(routes(c)[0]['previous'],'small')
        self.assertEqual([r['modelId'] for r in raw if r['type']=='model_change' and r.get('rhoVirtual')],['auto'])

    def test_virtual_abort_of_a_pre_request_summary_is_not_a_compaction_failure(self):
        from rpc_cases import Client
        self.auto_settings(reserveTokens=1,keepRecentTokens=1)
        self.script.write_text(pack(script(['large','small',dict(id='large',wait=True)],[completion('x'*8000)])))
        a,b=socket.socketpair()
        with a,b,sp.Popen([self.replay_app,'--mode','rpc',*FLAGS,'--no-tools','--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_HOLD_FD=str(b.fileno())),pass_fds=(b.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(4);c=Client(p)
            try:
                ask(c,'first');c.call('prompt',message='next');c.until('compaction_start')
                self.assertEqual(a.recv(1),b'!');c.call('abort')
                self.assertTrue(events(c,'compaction_end')[-1]['aborted'])
                self.assertEqual(events(c,'agent_settled')[-1]['error'],'Aborted');c.finish()
            finally:
                if p.poll() is None:p.kill()
                c.reader.join(4)

    def test_virtual_multiline_state_is_the_same_single_record_on_disk_and_in_memory(self):
        from rpc_cases import Client
        self.script.write_text(json.dumps(script([choice('large',1)]*2,[completion('one'),completion('two')]),indent=2))
        for flags in (['--no-session'],['--session-id','format']):
            with sp.Popen([self.replay_app,'--mode','rpc',*FLAGS,*flags],cwd=self.wd,env=self.env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                c=Client(p)
                try:
                    ask(c,'one');ask(c,'two');rows=states(c.call('get_entries')['entries'])
                    self.assertEqual(len(rows),1);self.assertEqual(len(events(c,'entry_appended')),1)
                    c.finish();self.assertFalse(p.stderr.read())
                finally:
                    if p.poll() is None:p.kill()
                    c.reader.join(4)

    def test_virtual_continuation_check_refuses_without_closing_rpc_or_losing_steer(self):
        (self.wd/'example.txt').write_text('synthetic')
        fixture=script(['large'],[CASES['read'][0]],continuation_check='reject')
        with self.rpc(*FLAGS,'--no-session',script=fixture) as c:
            c.call('prompt',message='inspect')
            self.assertEqual(c.until('agent_settled')['error'],'NotAvailable')
            self.assertEqual(c.call('clear_queue')['steering'],['held'])
            self.assertFalse(c.call('get_state')['isStreaming'])
            self.assertEqual(c.call('get_messages')['messages'][-1]['role'],'toolResult')
            c.call('new_session');selected(c)
        self.assertEqual(len(requests(c)),1)

    def test_virtual_queued_continuation_refusal_releases_claimed_prefix(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1)
        fixture=script(['large'],[completion('first')],continuation_check='reject',reject_input='held')
        with self.rpc(*FLAGS,'--no-session',script=fixture) as c:
            c.call('follow_up',message='later');c.call('prompt',message='first')
            self.assertEqual(c.until('agent_settled')['error'],'NotAvailable')
            self.assertEqual(c.call('clear_queue'),dict(steering=['held'],followUp=['later']))
            self.assertEqual(c.call('get_last_assistant_text')['text'],'first')
        self.assertEqual(len(requests(c)),1)

    def test_virtual_queued_continuation_can_clear_input_before_model_preflight_finishes(self):
        (self.wd/'example.txt').write_text('synthetic')
        for enabled in (False,True):
            self.auto_settings(enabled=enabled,reserveTokens=1,keepRecentTokens=1)
            for terminated in (False,True):
                with self.subTest(enabled=enabled,terminated=terminated):self.clear_before_model_check(terminated)

    def clear_before_model_check(self,terminated):
        from rpc_cases import Client
        from tempfile import TemporaryFile
        first=CASES['read'][0] if terminated else completion('first')
        self.script.write_text(pack(script(['large'],[first,completion('extra')],continuation_check='wait',terminate_tools=terminated)))
        a,b=socket.socketpair()
        with a,b,TemporaryFile() as log,sp.Popen([self.replay_app,'--mode','rpc',*FLAGS,'--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_HOLD_FD=str(b.fileno()),RHO_TEST_TRACE_FD=str(log.fileno())),
                pass_fds=(b.fileno(),log.fileno()),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(4);c=Client(p)
            try:
                c.call('follow_up',message='later');c.call('prompt',message='first');self.assertEqual(a.recv(1),b'!')
                self.assertEqual(c.call('clear_queue'),dict(steering=['held'],followUp=['later']))
                a.sendall(b'+');self.assertFalse(c.until('agent_settled')['aborted'])
                last=c.call('get_messages')['messages'][-1];c.finish();self.assertFalse(p.stderr.read())
                log.seek(0);c.trace=[json.loads(line) for line in log]
                self.assertEqual([r['model'] for r in requests(c)],['large'])
                self.assertEqual(last['role'],'toolResult' if terminated else 'assistant')
                self.assertEqual(last['content'][0]['text'],'synthetic' if terminated else 'first')
                self.assertEqual(len(events(c,'turn_start')),1)
            finally:
                if p.poll() is None:p.kill()
                c.reader.join(4)

    def test_virtual_continuation_infrastructure_failure_still_terminates_rpc(self):
        (self.wd/'example.txt').write_text('synthetic')
        for mode in ('fatal','routed_fatal','stalled'):
            with self.subTest(mode=mode):
                reason,diagnostic=('OutputStalled',b'OutputStalled') if mode=='stalled' else ('SessionSyncFailed',b'sync failed')
                fixture=script(['large','small'],[CASES['read'][0]],continuation_check=mode)
                with self.rpc(*FLAGS,'--no-session',script=fixture,status=1,stderr=diagnostic) as c:
                    c.call('prompt',message='inspect')
                    self.assertEqual(c.until('agent_settled').get('error'),reason)
                    self.assertEqual(c.proc.wait(4),1)
                self.assertEqual(len(requests(c)),1)

    def test_virtual_manual_summary_probe_propagates_output_failure(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        fixture=script(['large','large','small'],[completion('one'),completion('two')],continuation_check='stalled')
        with self.rpc(*FLAGS,'--no-session',script=fixture,status=1,stderr=b'OutputStalled') as c:
            ask(c,'a');ask(c,'b')
            self.assertEqual(c.call('compact',ok=False),'OutputStalled')
        self.assertEqual([r['reason'] for r in routes(c)],['user','user','direct'])
        self.assertEqual(len(requests(c)),2)

    def test_virtual_continuation_check_remains_cancellable_after_tool_result(self):
        from rpc_cases import Client
        (self.wd/'example.txt').write_text('synthetic')
        self.script.write_text(pack(script(['large'],[CASES['read'][0]],continuation_check='wait')))
        a,b=socket.socketpair()
        with a,b,sp.Popen([self.replay_app,'--mode','rpc',*FLAGS,'--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_HOLD_FD=str(b.fileno())),pass_fds=(b.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(4);c=Client(p)
            try:
                c.call('prompt',message='inspect');self.assertEqual(a.recv(1),b'!')
                state=c.call('get_state');self.assertTrue(state['isStreaming']);self.assertEqual(state['model']['id'],'literal')
                c.call('abort');self.assertEqual(events(c,'agent_settled')[-1]['error'],'Aborted')
                self.assertEqual(c.call('clear_queue')['steering'],['held']);c.finish();self.assertFalse(p.stderr.read())
            finally:
                if p.poll() is None:p.kill()
                c.reader.join(4)

    def test_virtual_final_agent_end_does_not_accept_a_stranded_followup(self):
        from rpc_cases import Client
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=50000)
        self.script.write_text(pack(script(['large','large'],[completion('first'),completion('second')])))
        a,b=socket.socketpair()
        with a,b,sp.Popen([self.replay_app,'--mode','rpc',*FLAGS,'--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_SETTLE_FD=str(b.fileno())),pass_fds=(b.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(4);c=Client(p)
            try:
                c.call('prompt',message='one');c.until('agent_end');self.assertEqual(a.recv(1),b'!')
                key=c.send('prompt',message='two',streamingBehavior='followUp')
                try:
                    time.sleep(.08);self.assertTrue(c.incoming.empty())
                finally:a.close()
                self.assertEqual(c.next()['type'],'agent_settled');reply=c.until('response',key)
                self.assertEqual(reply['data']['disposition'],'started');c.until('agent_settled')
                self.assertEqual(c.call('get_last_assistant_text')['text'],'second');c.finish()
            finally:
                if p.poll() is None:p.kill()
                c.reader.join(4)

    def test_virtual_direct_route_after_agent_end_is_cancellable(self):
        self.auto_settings(reserveTokens=1,keepRecentTokens=1,contextWindow=50000)
        self.wait_route(script(['large',dict(id='large',wait=True),'large'],[completion('before',50000,0),completion('ok')]),True)

    def test_virtual_state_capacity_is_checked_before_claiming_steering_input(self):
        fixture=script([dict(id='large',state='x'*12000)],[completion('unexpected')],history_room=8192)
        with self.rpc(*FLAGS,'--no-tools','--no-session',script=fixture) as c:
            c.call('steer',message='held');c.call('prompt',message='first')
            self.assertEqual(c.until('agent_settled')['error'],'HistoryLimitExceeded')
            self.assertEqual(c.call('clear_queue')['steering'],['held'])
            self.assertFalse(c.call('get_entries')['entries'])
        self.assertFalse(routes(c) or requests(c))

    def test_virtual_router_is_cancellable_without_sending_a_request(self):
        self.wait_route(script([dict(id='small',wait=True),'large'],[completion('ok')]),False)

    def wait_route(self,fixture,direct):
        from rpc_cases import Client
        self.script.write_text(pack(fixture))
        a,b=socket.socketpair()
        with a,b,sp.Popen([self.replay_app,'--mode','rpc',*FLAGS,'--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_HOLD_FD=str(b.fileno())),pass_fds=(b.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(4);c=Client(p)
            try:
                c.call('prompt',message='waiting');self.assertEqual(a.recv(1),b'!');start=time.monotonic();selected(c);c.call('abort')
                self.assertLess(time.monotonic()-start,2);self.assertTrue(events(c,'agent_settled')[-1]['aborted'])
                if direct:c.call('set_auto_compaction',enabled=False)
                ask(c,'again')
                self.assertEqual(c.call('get_last_assistant_text')['text'],'ok');c.finish();self.assertFalse(p.stderr.read())
            finally:
                if p.poll() is None:p.kill()
                c.reader.join(4)
