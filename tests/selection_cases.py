"""Model identity, not credentials or metadata, selects an explicitly authorized route."""
import json
import socket
import subprocess as sp
from contract import Server,pack,stream
from context_cases import message
from fork_cases import ask
from inventory_cases import save
from session_cases import file_rows


def current(c):
    state=c.call('get_state');return state['model']['provider'],state['model']['id'],state['thinkingLevel']


class SelectionCases:
    def choices(self):
        state=self.resource_home()
        local=[dict(id=key) for key in ('one','two','shared','team/agent','tag:low','bracket[1m]','local/sub','x:tag')]
        local.extend([dict(id='image-only',type='image',api='openrouter-images'),
                      dict(id='classifier',type='classifier',api='openai-decisions'),dict(id='other-api',api='anthropic-messages')])
        save(state/'models.json',dict(providers=dict(local=dict(models=local),openai=dict(models=[dict(id='shared'),dict(id='cloud')]))))
        return state

    def test_selection_ambiguous_scope_is_sorted_offline_and_cannot_promote_a_provider(self):
        state=self.choices();self.env['OPENAI_API_KEY']='fixture-ambient'
        save(state/'auth.json',dict(openai=dict(type='api_key',key='fixture-stored')))
        for order in ('shared','shared:high'):
            error=self.manage('--models',order,'--mode','rpc',fail=True)
            self.assertEqual(error,'rho: ambiguous model; use --provider or choose one of: local/shared, openai/shared\n')
        self.assertIn('cannot choose',self.manage('--models','openai/cloud','--mode','rpc',fail=True))
        self.assertIn('cannot choose',self.manage('--provider','openai','--models','openai/cloud','--mode','rpc',fail=True))
        self.assertIn('UnsupportedProvider',self.manage('--provider','other','--model','other/x:high','--mode','rpc',fail=True))
        with self.rpc('--provider','local','--models','shared:low') as c:self.assertEqual(current(c),('local','shared','low'))
        with self.rpc('--model','openai/shared:low') as c:self.assertEqual(current(c),('openai','shared','low'))
        self.assertFalse(self.logs())

    def test_selection_full_ids_precede_levels_and_cli_override_distinguishes_custom(self):
        self.choices();self.manage('--set-settings',pack(dict(defaultThinkingLevel='low')))
        cases=[('team/agent:high',None,'team/agent','high',False),('team/agent:high','off','team/agent','off',False),
               ('tag:low:high','max','tag:low','max',False),('tag:low',None,'tag:low','low',False),
               ('bracket[1m]:xhigh',None,'bracket[1m]','xhigh',False),('x:tag:medium',None,'x:tag','medium',False),
               ('org/custom:high',None,'org/custom','high',True),('local/org/custom:high','off','org/custom:high','off',True),
               ('team/agent:banana',None,'team/agent:banana','low',True),('org/custom',None,'org/custom','low',True)]
        with Server([stream([dict(content='ok')])]*len(cases)) as srv:
            for text,explicit,model,thinking,custom in cases:
                flags=['--provider','local','--base-url',srv.url,'--models','one:medium,two','--model',text]
                if explicit:flags.extend(['--thinking',explicit])
                with self.rpc('--no-session',*flags,stderr=b'using custom model id' if custom else b'') as c:
                    self.assertEqual(current(c),('local',model,thinking));ask(c,'hello')
                    last=c.call('get_messages')['messages'][-1];self.assertEqual(last['model'],model)
                body=srv.requests[-1];self.assertEqual(body['model'],model)
                self.assertEqual(body.get('reasoning_effort'),None if thinking=='off' else thinking)
                self.assertIn('model '+model+' (provider: local)',body['messages'][0]['content'])
            self.assertEqual(len(srv.requests),len(cases))
        self.assertFalse(self.logs())

    def test_selection_direct_suffix_and_literal_prefix_are_consumed_once(self):
        self.choices()
        with self.rpc('--model','local/local/sub:high') as c:self.assertEqual(current(c),('local','local/sub','high'))
        with self.rpc('--model','local/new/path:medium',stderr=b'custom model id') as c:self.assertEqual(current(c),('local','new/path','medium'))
        with self.rpc('--model','local/new/path:bad') as c:self.assertEqual(current(c),('local','new/path:bad','off'))
        with self.rpc('--model','one:low:high') as c:self.assertEqual(current(c),('local','one','high'))
        with self.rpc('--model','one:off','--thinking','minimal') as c:self.assertEqual(current(c),('local','one','minimal'))
        self.assertIn('InvalidModel',self.manage('--model',':high','--mode','rpc',fail=True))

    def test_selection_continue_without_log_uses_fresh_scope_before_configured_default(self):
        self.choices();self.manage('--set-settings',pack(dict(defaultModel='fallback',defaultThinkingLevel='low')))
        with Server([stream([dict(content='ok')])]) as srv:
            self.assertEqual(self.manage('--continue','--models','one:high','--base-url',srv.url,'-p','fresh'),'ok\n')
        request,=srv.requests;self.assertEqual((request['model'],request['reasoning_effort']),('one','high'))

    def test_selection_reload_keeps_the_explicit_suffix_without_a_second_catalog_read(self):
        state=self.choices();self.manage('--set-settings',pack(dict(defaultThinkingLevel='low')))
        with self.rpc('--model','one:high',script=dict(responses=[stream([dict(content='ok')])])) as c:
            self.assertEqual(current(c),('local','one','high'))
            self.manage('--set-settings',pack(dict(defaultThinkingLevel='off')))
            (state/'models.json').write_text('{bad');c.call('rho_reload')
            self.assertEqual(current(c),('local','one','high'));ask(c,'after reload')
        req,=[e['body'] for e in c.trace if e['type']=='request']
        self.assertEqual((req['model'],req['reasoning_effort']),('one','high'))

    def test_selection_exact_spelling_beats_folded_candidates_before_provider_ties(self):
        state=self.resource_home();models=state/'models.json'
        save(models,dict(providers=dict(local=dict(models=[dict(id='agent')]),openai=dict(models=[dict(id='AGENT')]))))
        with self.rpc('--models','agent') as c:self.assertEqual(current(c),('local','agent','off'))
        self.assertIn('local/agent, openai/AGENT',self.manage('--models','Agent','--mode','rpc',fail=True))
        save(models,dict(providers=dict(local=dict(models=[dict(id=m) for m in ['AGENT','Agent','agent']]))))
        with self.rpc('--model','agent:low') as c:self.assertEqual(current(c),('local','agent','low'))
        self.assertIn('AmbiguousModelCase',self.manage('--model','AgEnT:low','--mode','rpc',fail=True))

    def test_selection_session_management_ignores_irrelevant_model_suffix(self):
        state=self.resource_home();(state/'models.json').write_text('{bad');(state/'models.json').chmod(0o600)
        self.assertEqual(self.manage('--list-sessions','--model','unused:low'),'')
        source=self.wd/'fixture.jsonl'
        source.write_text(pack(dict(type='session',version=3,id='imported',cwd=str(self.wd)))+'\n')
        self.assertEqual(self.manage('--import-session',source,'--model','unused:low'),'imported\n')

    def test_selection_restores_branch_without_forcing_scope_or_inheriting_its_thinking(self):
        self.choices();self.manage('--set-settings',pack(dict(defaultModel='fallback',defaultThinkingLevel='low')))
        self.context_log([message('u',None,'user','only user')],name='unbound')
        self.saved('--session-id','past','--model','two','--thinking','minimal')
        scope=['--models','local/one:high,two']
        for flags in (['--session','past'],['--continue']):
            with self.rpc(*scope,*flags) as c:self.assertEqual(current(c),('local','two','minimal'))
        with self.rpc(*scope,'--session','unbound') as c:self.assertEqual(current(c),('local','fallback','low'))
        with self.rpc(*scope,'--session','past',script=dict(responses=[stream([dict(content='ok')])]*3)) as c:
            c.call('rho_reload');ask(c,'saved');c.call('new_session');ask(c,'new')
            c.call('switch_session',sessionPath='unbound');ask(c,'unbound')
        bodies=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual([(b['model'],b['reasoning_effort']) for b in bodies],[('two','minimal'),('one','high'),('fallback','low')])
        for b in bodies:self.assertIn('model '+b['model']+' (provider: local)',b['messages'][0]['content'])
        with self.rpc(*scope,'--session','past','--model','team/agent:off') as c:self.assertEqual(current(c),('local','team/agent','off'))

    def test_selection_rpc_scope_globs_are_ordered_deduplicated_and_frozen(self):
        state=self.choices();peer='http://127.0.0.1:1/v1'
        flags=['--base-url',peer,'--models','t*:high,**/agent:low,local/[ot]??:off,bracket[1m]:max,**:medium']
        with self.rpc(*flags) as c:
            choices=c.call('get_available_models')['models']
            self.assertEqual([m['id'] for m in choices],['tag:low','two','team/agent','one','bracket[1m]','local/sub','shared','x:tag'])
            self.assertTrue(all(m['provider']=='local' and m['api']=='openai-completions' for m in choices))
            save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id='new')]))))
            c.call('rho_reload');self.assertEqual(c.call('get_available_models')['models'],choices)
            self.assertEqual(current(c),('local','tag:low','high'))
            for m,level in zip(choices[1:]+choices[:1],['high','low','off','max','medium','medium','medium','high']):
                self.assertEqual(c.call('cycle_model'),dict(model=m,thinkingLevel=level,isScoped=True))
                self.assertEqual(current(c),('local',m['id'],level))
            for id in ('new','other-api','image-only','classifier','team/agent:low','ONE'):
                self.assertEqual(c.call('set_model',provider='local',modelId=id,ok=False),'ModelNotFound')
            self.assertEqual(c.call('set_model',provider='openai',modelId='shared',ok=False),'ProviderMismatch')
            self.assertEqual(current(c),('local','tag:low','high'))
            self.assertEqual(c.call('get_entries')['entries'],[])
        self.assertFalse(self.logs())

    def test_selection_rpc_scope_switch_rebinds_request_not_raw_history_or_tools(self):
        self.choices()
        first=stream([dict(reasoning_content='private-thinking',content='answer')]);second=stream([dict(content='second')])
        for flags in (['--no-session'],['--session-id','scoped']):
            with Server([first,second]) as peer,self.rpc(*flags,'--base-url',peer.url,'--models','one:high,two:off') as c:
                ask(c,'initial');raw=c.call('get_entries')
                c.call('set_thinking_level',level='max')
                target=c.call('set_model',provider='local',modelId='two')
                self.assertEqual(target,c.call('get_state')['model']);self.assertEqual(current(c),('local','two','off'))
                self.assertEqual(c.call('get_entries'),raw)
                self.assertEqual(c.call('get_last_assistant_text')['text'],'answer')
                self.assertNotIn('model one (provider:',pack(c.call('get_messages')))
                ask(c,'next');self.assertEqual(len(peer.requests),2)
                a,b=peer.requests;self.assertEqual((a['model'],a['reasoning_effort'],b['model']),('one','high','two'))
                self.assertNotIn('reasoning_effort',b);self.assertNotIn('private-thinking',pack(b))
                self.assertIn('model two (provider: local)',b['messages'][0]['content']);self.assertNotIn('model one (provider:',pack(b))
                self.assertEqual(b['tools'],a['tools']);self.assertIn('answer',pack(b));self.assertIn('private-thinking',pack(c.call('get_entries')))
                c.call('rho_reload');self.assertEqual(current(c),('local','two','off'))
                c.call('new_session');self.assertEqual(current(c),('local','one','high'))
        log,=self.logs();self.assertEqual([r['modelId'] for r in file_rows(log) if r['type']=='model_change'],['one','two'])
        with self.rpc('--session','scoped','--models','one:high,two:off') as c:self.assertEqual(current(c),('local','two','off'))

    def test_selection_rpc_scope_only_allows_idle_changes_and_drops_warm_plan(self):
        from warming_cases import policy,relay,byok
        self.choices()
        with Server([relay(byok()),relay(byok())]) as peer,self.rpc('--models','one,two','--no-session','--model','one','--base-url',peer.url,
             '--cache-warming',policy(10000)) as c:
            ask(c,'armed');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'scheduled')
            self.assertEqual(c.call('set_model',provider='local',modelId='unknown',ok=False),'ModelNotFound')
            self.assertEqual(c.call('get_state')['cacheWarming']['state'],'scheduled')
            c.call('cycle_model');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive')
            ask(c,'other');self.assertEqual(c.call('get_state')['cacheWarming']['state'],'inactive')
            self.assertEqual([r['model'] for r in peer.requests],['one','two'])
            c.call('follow_up',message='wait')
            self.assertEqual(c.call('cycle_model',ok=False),'Busy');self.assertEqual(c.call('clear_queue')['followUp'],['wait'])
        with self.rpc('--models','one,two','--no-session',script=dict(wait_first_preflight=True)) as c:
            c.send('prompt',message='busy');self.assertTrue(c.call('get_state')['isPreflighting'])
            self.assertEqual(len(c.call('get_available_models')['models']),2)
            self.assertEqual(c.call('cycle_model',ok=False),'Busy')
            self.assertEqual(c.call('set_model',provider='local',modelId='two',ok=False),'Busy');c.call('abort')
            self.assertEqual(current(c),('local','one','off'))

    def test_selection_rpc_singleton_scope_and_unavailable_routes(self):
        self.choices()
        for flags in (['--provider','openai','--model','cloud'],['--models','one,two']):
            with self.rpc('--no-session',*flags) as c:
                self.assertEqual(c.call('get_available_models'),dict(models=[]));self.assertIsNone(c.call('cycle_model'))
                self.assertEqual(c.call('set_model',provider=current(c)[0],modelId='two',ok=False),'ModelNotFound')
        with self.rpc('--no-session','--model','one','--models','two:high','--thinking','low',script=dict(responses=[stream([dict(content='ok')])]*2)) as c:
            self.assertEqual(c.call('cycle_model')['model']['id'],'two');self.assertEqual(current(c),('local','two','low'))
            self.assertIsNone(c.call('cycle_model'));ask(c,'first');c.call('clone');self.assertEqual(current(c),('local','two','low'))
            ask(c,'second');c.call('new_session');self.assertEqual(current(c),('local','one','low'))
        with self.rpc('--model','literal','--no-session',script={}) as c:
            self.assertEqual(c.call('get_available_models')['models'],[c.call('get_state')['model']]);self.assertIsNone(c.call('cycle_model'))

    def test_selection_rpc_switch_does_not_transfer_cross_provider_restore_consent(self):
        self.choices()
        rows=[message('u',None,'user','root'),message('cloud','u','assistant','other account',stopReason='stop',provider='openai',model='other'),
              message('here','u','assistant','here',stopReason='stop',provider='local',model='one')]
        log=self.context_log(rows);before=log.read_bytes()
        with self.rpc('--session','context','--model','one','--models','one,two',script={}) as c:
            c.call('cycle_model');self.assertEqual(current(c),('local','two','off'))
            for summarize in (False,True):
                self.assertEqual(c.call('rho_navigate_tree',entryId='cloud',label='never',summarize=summarize,ok=False),'ExplicitModelRequired')
                self.assertEqual(c.call('get_entries')['leafId'],'here');self.assertNotIn('other account',pack(c.call('get_messages')))
                self.assertEqual(log.read_bytes(),before)
            c.call('set_model',provider='local',modelId='one');c.call('rho_navigate_tree',entryId='cloud')
            self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
            self.assertEqual(current(c),('local','one','off'))
            c.call('rho_navigate_tree',entryId='here');c.call('cycle_model')
            self.assertEqual(current(c),('local','two','off'))
        self.assertFalse([e for e in c.trace if e['type']=='request'])

    def test_selection_cross_provider_history_stays_restricted_after_local_answers_or_refusals(self):
        from transport_cases import endpoint
        from retry_cases import reject
        self.choices()
        for refused in (True,False):
            name='refused' if refused else 'answered'
            log=self.context_log([message('u',None,'user','root'),message('cloud','u','assistant','cloud content',
                    stopReason='stop',provider='openai',model='other')],name=name)
            def respond(peer,i):
                if refused:reject(peer)
                else:peer.reply(stream([dict(content='local response')]))
            with endpoint(respond) as peer,self.rpc('--session',name,'--model','one','--models','one,two','--base-url',peer.url) as c:
                ask(c,'new');before=log.read_bytes()
                self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
                self.assertEqual(log.read_bytes(),before);self.assertEqual(current(c),('local','one','off'))
                c.call('clone');self.assertEqual(c.call('set_model',provider='local',modelId='two',ok=False),'ExplicitModelRequired')
                self.assertEqual([r['model'] for r in peer.requests],['one'])
            with self.rpc('--session',name,'--model','one','--models','one,two',script={}) as c:
                self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
            self.assertIn('explicitly choose',self.manage('--session',name,'--models','two','--mode','rpc',fail=True))

    def test_selection_cross_provider_branch_summary_carries_the_source_restriction(self):
        self.choices()
        rows=[message('u',None,'user','branch root'),message('local','u','assistant','here',stopReason='stop',provider='local',model='one'),
              message('cloud','u','assistant','cloud details',stopReason='stop',provider='openai',model='other')]
        self.context_log(rows)
        flags=['--model','one','--models','one,two','--session','context']
        with self.rpc(*flags,script=dict(responses=[stream([dict(content='summary text')])])) as c:
            summary=c.call('rho_navigate_tree',entryId='local',summarize=True)
            self.assertIn('summary text',summary['summaryEntry']['summary'])
            self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
            c.call('clone');self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
        with self.rpc(*flags,script={}) as c:
            self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
            c.call('rho_navigate_tree',entryId='local');self.assertEqual(c.call('cycle_model')['model']['id'],'two')

    def test_selection_compaction_generated_by_openai_keeps_route_restriction_without_a_turn(self):
        from compaction_cases import answer,summary
        self.choices()
        src=self.prepare_summary([message('u',None,'user','earlier'),answer('a','u','response'),message('keep','a','user','continue')])
        with self.rpc('--session','context','--model','openai/remote',script=dict(responses=[summary('remote summary')])) as c:
            self.assertEqual(c.call('compact')['firstKeptEntryId'],'keep')
        self.assertFalse(any(row['type']=='model_change' for row in file_rows(src)))
        with self.rpc('--session','context','--model','one','--models','one,two',script={}) as c:
            self.assertIn('remote summary',pack(c.call('get_messages')))
            self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
            c.call('clone');self.assertEqual(c.call('cycle_model',ok=False),'ExplicitModelRequired')
            self.assertEqual(current(c),('local','one','off'))
        self.assertFalse([e for e in c.trace if e['type']=='request'])
        checkpoint=file_rows(src)[-1];self.assertIs(checkpoint['rhoOpenAIHistory'],True)
        with Server([stream([dict(content='unexpected')])]) as peer:
            before=src.read_bytes()
            err=self.manage('--session','context','--provider','local','--expect-model','m','--expect-leaf',checkpoint['id'],
                            '--base-url',peer.url,'-p','resume',fail=True)
            self.assertIn('explicitly choose',err);self.assertFalse(peer.requests);self.assertEqual(src.read_bytes(),before)

    def test_selection_globstar_after_slash_means_descendants_not_the_bare_id(self):
        state=self.resource_home();save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id='team'),dict(id='team/chat')]))))
        for expr,ids in [('team/**',['team/chat']),('team,team/**',['team','team/chat'])]:
            with self.rpc('--models',expr,script={}) as c:
                self.assertEqual([m['id'] for m in c.call('get_available_models')['models']],ids)

    def test_selection_rpc_failed_cycle_preserves_model_and_exact_scope_boundaries(self):
        state=self.choices();name='z'*1024
        save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id='a'),dict(id=name)]))))
        with self.rpc('--models','a,'+name+':high','--no-session',script={}) as c:
            before=c.call('get_state');huge='x'*(8*1024*1024-700)
            self.assertEqual(c.call('cycle_model',id=huge,ok=False),'LimitExceeded')
            self.assertEqual(c.call('get_state'),before)
            self.assertEqual(c.call('cycle_model')['model']['id'],name)
        self.assertFalse(self.logs())

    def test_selection_glob_limits_and_local_authority(self):
        state=self.choices()
        same=dict(models=[dict(id='name[x]')]);save(state/'models.json',dict(providers=dict(local=same,openai=same)))
        self.assertIn('local/name[x], openai/name[x]',self.manage('--models','name[x]','--mode','rpc',fail=True))
        for expression in ('[','[z-a]','!two*','p'*256+'*'):
            self.assertIn('invalid local model pattern',self.manage('--models',expression,'--mode','rpc',fail=True))
        self.assertIn('local provider',self.manage('--provider','openai','--model','cloud','--models','**','--mode','rpc',fail=True))
        save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id=f'{i:04d}'+'q'*1021) for i in range(1024)]))))
        self.assertIn('too large',self.manage('--models','**','--mode','rpc',fail=True))
        self.assertIn('too large',self.manage('--models','*'+'q'*128,'--mode','rpc',fail=True))
        self.assertFalse(self.logs())

    def test_selection_scope_keeps_unavailable_kinds_and_bad_metadata_out_of_requests(self):
        state=self.choices()
        with Server([]) as peer:
            for args,reason in [(['--model','image-only:low'],'not a chat model'),(['--models','classifier'],'not a chat model'),
                                (['--models','other-api'],'unavailable protocol'),(['--models','one,not-found'],'exact catalog'),
                                (['--models','one','--models','two'],'comma-separated'),(['--models',', '],'comma-separated'),
                                (['--models',','.join(['one']*33)],'comma-separated')]:
                self.assertIn(reason,self.manage('--base-url',peer.url,*args,'-p','never',fail=True))
            self.assertIn('unavailable protocol',self.manage('--model','openai/gpt-4o:high','--mode','rpc',fail=True))
            for args in (['--list-models'],['--list-sessions'],['--set-settings','{}']):
                self.assertIn('InvalidManagementOptions',self.manage('--models','one',*args,fail=True))
            save(state/'models.json',dict(providers=dict(local=dict(apiKey='!touch never'))))
            self.assertIn('catalog is incomplete',self.manage('--base-url',peer.url,'--model','one:low','-p','never',fail=True))
            # Plain literal selection is independent from an invalid metadata file.
            with self.rpc('--model','literal') as c:self.assertEqual(current(c),('local','literal','off'))
            self.assertFalse(peer.requests or self.logs() or (self.wd/'never').exists())

    def test_selection_uses_one_catalog_revision_and_never_reparses_a_saved_colon_id(self):
        state=self.choices();config=state/'models.json'
        self.saved('--model','tag:low','--session-id','tagged')
        log,=self.logs();self.assertEqual(file_rows(log)[1]['modelId'],'tag:low')
        a,b=socket.socketpair()
        with a,b,sp.Popen([self.replay_app,'--model','tag:low','--mode','rpc'],cwd=self.wd,
                 env=dict(self.env,RHO_TEST_INVENTORY_FD=str(b.fileno())),pass_fds=(b.fileno(),),
                 stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            b.close();a.settimeout(5)
            try:
                self.assertEqual(a.recv(1),b'!');save(config,dict(providers=dict(local=dict(models=[dict(id='tag')]))));a.close()
                out,err=proc.communicate(timeout=5);self.assertEqual((proc.returncode,out,err),(1,b'',b'rho: FileChanged\n'))
            finally:
                if proc.poll() is None:proc.kill()
        with self.rpc('--session','tagged','--models','tag:high') as c:self.assertEqual(current(c),('local','tag:low','off'))
