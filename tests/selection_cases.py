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
