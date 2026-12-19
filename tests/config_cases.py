"""Settings and project trust. User state lives in a second, private temporary root."""
import json
from pathlib import Path
import subprocess
import tempfile

from contract import CASES, Server, batch, pack, stream


class ConfigCases:
    def user_home(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.env['HOME'] = str(Path(home.name).resolve())
        return Path(self.env['HOME'])/'.rho/agent'

    def manage(self, *args, directory=None, fail=False):
        p = subprocess.run([self.app,*args], input=b'', cwd=directory or self.wd, env=self.env, capture_output=True,timeout=4)
        self.assertEqual(p.returncode, 1 if fail else 0, (p.stdout,p.stderr))
        if fail:
            self.assertEqual(p.stdout,b'')
            return p.stderr.decode()
        self.assertEqual(p.stderr,b'')
        return p.stdout.decode()

    def test_user_project_cli_precedence_and_approval_is_not_a_tool_grant(self):
        state = self.user_home()
        self.assertEqual(self.manage('--trust-project','status'),'undecided\n')
        self.assertFalse(state.parent.exists())
        self.manage('--set-settings',pack(dict(defaultModel='user',defaultThinkingLevel='low',defaultTools=['read'])))
        self.assertEqual((state.stat().st_mode & 0o777,(state/'settings.json').stat().st_mode & 0o777),(0o700,0o600))
        local = self.wd/'.rho'
        local.mkdir()
        (local/'settings.json').write_text(pack(dict(defaultModel='project',defaultThinkingLevel='high', defaultTools=['+ls','+bash','+write'],allowEffects=['shell','write'],defaultProjectTrust='always')))
        (local/'extensions').mkdir()
        (local/'extensions/probe.js').write_text('require("fs").writeFileSync("loaded", "bad")')
        for flags,model,thinking,tools in [([], 'user','low',['read']), (['--approve'],'project','high',['read','ls']),
                (['--no-approve','--approve'],'user','low',['read']),
                (['--approve','--model','cli','--thinking','off','--exclude-tools','read'],'cli','off',['ls']),
                (['--approve','-t','read'],'project','high',['read'])]:
            answer = batch(('bash',dict(command='touch loaded')))
            p, req, _ = self.replay([answer,CASES['read'][1]], [*flags,'--no-session','-p','inspect'])
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertEqual(req[0]['model'],model)
            self.assertEqual(req[0].get('reasoning_effort','off'),thinking)
            self.assertEqual([t['function']['name'] for t in req[0]['tools']],tools)
            self.assertEqual(req[1]['messages'][-1]['content'],'ShellNotAuthorized')
        self.assertFalse((state/'trust.json').exists())
        self.assertFalse((self.wd/'loaded').exists())

    def test_remembered_nearest_trust_and_one_run_override(self):
        state=self.user_home()
        child=self.wd/'nested'
        child.mkdir()
        self.assertEqual(self.manage('--trust-project','no'),'denied\n')
        self.assertEqual(self.manage('--trust-project','status',directory=child),'denied\n')
        self.assertEqual(self.manage('--trust-project','yes',directory=child),'trusted\n')
        self.assertEqual(self.manage('--trust-project','status'),'denied\n')
        self.assertEqual(self.manage('--trust-project','clear',directory=child),'denied\n')
        self.assertEqual((state/'trust.json').stat().st_mode & 0o777,0o600)
        patch=pack(dict(defaultModel='trusted-only'))
        self.assertIn('ProjectNotTrusted',self.manage('--set-project-settings',patch,fail=True))
        self.assertFalse((self.wd/'.rho').exists())
        self.manage('--approve','--set-project-settings',patch)
        self.assertEqual(self.manage('--trust-project','status'),'denied\n')
        self.manage('--trust-project','yes')
        self.assertIn('ProjectNotTrusted',self.manage('-na','--set-project-settings',patch,fail=True))
        _, req, _ = self.replay([CASES['read'][1]],['--no-session','-p','inspect'])
        self.assertEqual(req[0]['model'],'trusted-only')
        self.manage('--trust-project','clear')
        self.assertEqual(self.manage('--trust-project','status'),'undecided\n')

    def test_settings_reread_under_lock_migrate_and_only_save_dirty_keys(self):
        state=self.user_home()
        state.mkdir(mode=0o700,parents=True)
        raw=dict(queueMode='all',showCacheMissNotices=False,notices=dict(reasoningDrops=True),
                 websockets=False,retry=dict(maxDelayMs=42,enabled=False),unknown=dict(future='preserved'))
        config=state/'settings.json'
        config.write_bytes(b'\xef\xbb\xbf'+pack(raw).encode())
        config.chmod(0o600)
        before=config.read_bytes()
        self.manage('--mode','rpc')
        self.assertEqual(config.read_bytes(),before)
        workers=[dict(theme='dark'),dict(enabledModels=['example']),dict(retry=dict(maxRetries=3)),
                 dict(retry=dict(provider=dict(timeoutMs=12000))),dict(retry=dict(baseDelayMs=123))]
        processes=[subprocess.Popen([self.app,'--set-settings',pack(patch)],cwd=self.wd,env=self.env,stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE,stderr=subprocess.PIPE) for patch in workers]
        for p in processes:
            out,err=p.communicate(timeout=5)
            self.assertEqual((p.returncode,out,err),(0,b'',b''))
        data=json.loads(config.read_bytes())
        self.assertEqual(data['retry'],dict(enabled=False,provider=dict(maxRetryDelayMs=42,timeoutMs=12000),baseDelayMs=123,maxRetries=3))
        self.assertEqual(data['unknown'],raw['unknown'])
        self.assertEqual((data['theme'],data['enabledModels'],data['steeringMode'],data['transport']),('dark',['example'],'all','sse'))
        self.assertEqual(data['notices'],dict(reasoningDrops=True,cacheWarming=False,cacheMisses=False,compactionCosts=False))
        self.manage('--set-settings',pack(dict(theme='light')))
        self.assertEqual(json.loads(config.read_bytes())['theme'],'light')
        after=config.read_bytes()
        self.manage('--set-settings','{}')
        self.assertEqual(config.read_bytes(),after)
        self.assertEqual(list(state.iterdir()),[config])

    def test_bad_layers_are_identified_and_never_overwritten(self):
        state=self.user_home()
        self.manage('--set-settings','{"defaultModel":"good"}')
        config=state/'settings.json'
        original=config.read_bytes()
        local=self.wd/'.rho/settings.json'
        local.parent.mkdir()
        broken=b'{"private-message":"must not be logged"'
        local.write_bytes(broken)
        self.manage('--mode','rpc')
        for command in (('--mode','rpc'),('--set-project-settings','{}')):
            err=self.manage('--approve',*command,fail=True)
            self.assertIn('project .rho/settings.json',err)
            self.assertNotIn('must not',err)
            self.assertEqual((local.read_bytes(),config.read_bytes()),(broken,original))
        self.manage('--trust-project','yes')
        trust=state/'trust.json'
        trust.write_bytes(broken)
        self.assertIn('trust.json',self.manage('--trust-project','no',fail=True))
        self.assertEqual(trust.read_bytes(),broken)
        config.write_bytes(broken)
        self.assertIn('user settings.json',self.manage('--set-settings','{}',fail=True))
        self.assertEqual(config.read_bytes(),broken)
        self.assertIn('rho ',self.manage('--version'))
        self.assertIn('--trust-project',self.manage('--help'))

    def test_settings_location_and_endpoint_cannot_be_selected_by_project(self):
        state=self.user_home()
        custom=state.parent.parent/'custom'
        self.env['RHO_CODING_AGENT_DIR']=str(custom)
        with Server([stream([dict(content='user')])]) as srv:
            self.manage('--set-settings',pack(dict(localBaseUrl=srv.url,defaultModel='mock')))
            self.assertFalse(state.exists())
            self.manage('--agent-dir',str(state),'--set-settings',pack(dict(defaultModel='elsewhere')))
            self.assertTrue((state/'settings.json').exists())
            local=self.wd/'.rho'
            local.mkdir()
            (local/'settings.json').write_text(pack(dict(localBaseUrl='http://127.0.0.1:1/v1',defaultModel='chosen')))
            self.assertEqual(self.manage('--approve','--no-session','-p','go'),'user\n')
            self.assertEqual(srv.requests[0]['model'],'chosen')
        for patch in (dict(localBaseUrl='http://example.com/v1'),dict(allowEffects=['write']),dict(defaultModel=12),dict(defaultTools=['-read','ls'])):
            self.assertIn('user settings.json',self.manage('--set-settings',pack(patch),fail=True))

    def test_grants_cannot_cover_default_or_custom_state(self):
        self.env['HOME']=str(self.wd)
        self.env.pop('PI_CODING_AGENT_DIR',None)
        for flags in ([], ['--agent-dir',str(self.wd.parent/'external')]):
            self.assertIn('outside the project',self.manage(*flags,'--allow-effects','write','--mode','rpc',fail=True))
        self.manage('--no-tools','--allow-effects','write','--mode','rpc')
        self.assertFalse((self.wd/'.rho').exists())
        external = self.user_home()
        self.env['RHO_CODING_AGENT_DIR']=str(self.wd/'state')
        self.assertIn('outside the project',self.manage('--agent-dir',str(external),'--allow-effects','write','--mode','rpc',fail=True))
        self.env.pop('RHO_CODING_AGENT_DIR')
        link = self.wd.parent/'alias'
        link.symlink_to(self.wd)
        self.env['PI_CODING_AGENT_DIR']=str(link/'not-created')
        self.assertIn('PiStateIsReadOnly',self.manage('--allow-effects','write','--mode','rpc',fail=True))

    def test_model_file_tools_never_edit_private_state_components(self):
        for path in ('.pi/settings.json','x/.PI/agent/auth.json','.rho/./agent/trust.json'):
            op=batch(('write',dict(path=path,content='never')))
            p, _, events=self.replay([op,CASES['read'][1]],['--allow-effects','write','--no-session','-p','go'])
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'))
            self.assertFalse((self.wd/path).exists())

    def test_pi_dir_aliases_and_unknown_legacy_skills_are_not_overwritten(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as private:
            original=Path(private)/'agent'
            original.mkdir(mode=0o700)
            self.env['PI_CODING_AGENT_DIR']=str(original)
            self.assertIn('PiStateIsReadOnly',self.manage('--agent-dir',str(original),'--set-settings','{}',fail=True))
            alias=Path(private)/'alias'
            alias.symlink_to(original)
            self.env['PI_CODING_AGENT_DIR']=str(alias)
            self.assertIn('PiStateIsReadOnly',self.manage('--agent-dir',str(original/'nested'),'--set-settings','{}',fail=True))
            self.env['PI_CODING_AGENT_DIR']=str(alias/'future')
            self.assertIn('PiStateIsReadOnly',self.manage('--agent-dir',str(original/'future'),'--set-settings','{}',fail=True))
            self.assertFalse(list(original.iterdir()))
        self.env.pop('PI_CODING_AGENT_DIR')
        state=self.user_home()
        state.mkdir(parents=True,mode=0o700)
        cfg=state/'settings.json'
        data=pack(dict(skills=dict(customDirectories=['s'],futureOption=True))).encode()
        cfg.write_bytes(data)
        cfg.chmod(0o600)
        self.manage('--mode','rpc')
        self.assertIn('user settings.json',self.manage('--set-settings','{"theme":"other"}',fail=True))
        self.assertEqual(cfg.read_bytes(),data)

    def test_absent_pi_volume_does_not_block_unrelated_read_only_startup(self):
        state=self.user_home()
        self.manage('--set-settings','{"defaultModel":"example"}')
        alias=state.parent.parent/'offline'
        alias.symlink_to('missing/agent')
        self.env['PI_CODING_AGENT_DIR']=str(alias)
        self.manage('--mode','rpc')
        future=state.parent.parent/'missing/agent'
        err=self.manage('--agent-dir',str(future),'--set-settings','{}',fail=True)
        self.assertIn('PiStateIsReadOnly',err)
        self.assertFalse(future.parent.exists())
        current = alias.parent/'current'
        current.symlink_to('future')
        for suffix in ('/','//','/.'):
            alias.unlink()
            alias.symlink_to(str(current)+suffix)
            target = alias.parent/'future'
            err = self.manage('--agent-dir',str(target),'--set-settings','{}',fail=True)
            self.assertIn('PiStateIsReadOnly',err)
            self.assertFalse(target.exists())

    def test_rpc_reports_configured_independent_queue_modes(self):
        self.user_home()
        for s,f in [('all','one-at-a-time'),('one-at-a-time','all')]:
            self.manage('--set-settings',pack(dict(steeringMode=s,followUpMode=f)))
            reply=subprocess.run([self.app,'--mode','rpc'],input=b'{"type":"get_state"}\n',cwd=self.wd,env=self.env,
                                 capture_output=True,check=True,timeout=4)
            data=json.loads(reply.stdout)['data']
            self.assertEqual((data['steeringMode'],data['followUpMode']),(s,f))

    def test_state_rejects_links_project_paths_and_pi_data(self):
        state=self.user_home()
        pi=state.parent.parent/'.pi/agent'
        pi.mkdir(mode=0o700,parents=True)
        (pi/'settings.json').write_text('{}')
        (pi/'settings.json').chmod(0o600)
        before=(pi/'settings.json').read_bytes()
        self.assertEqual(self.manage('--trust-project','status',directory=pi),'undecided\n')
        home=self.env.pop('HOME')
        pi_env=self.env.pop('PI_CODING_AGENT_DIR')
        self.assertEqual(self.manage('--agent-dir',str(state),'--trust-project','status',directory=pi),'undecided\n')
        err=self.manage('--agent-dir',str(state),'--allow-effects','write','--mode','rpc',directory=pi,fail=True)
        self.assertIn('PiStateIsReadOnly',err)
        self.env.update(HOME=home,PI_CODING_AGENT_DIR=pi_env)
        alias=state.parent.parent/'link'
        alias.symlink_to(pi)
        for path in (self.wd/'fake',pi,alias):
            self.manage('--agent-dir',str(path),'--set-settings','{"theme":"new"}',fail=True)
        self.assertEqual((pi/'settings.json').read_bytes(),before)
        self.assertFalse((self.wd/'fake').exists())
        state.mkdir(mode=0o700,parents=True)
        (state/'settings.json').symlink_to(pi/'settings.json')
        self.assertIn('user settings.json',self.manage('--mode','rpc',fail=True))
        self.manage('--set-settings','{}',fail=True)
        self.assertEqual((pi/'settings.json').read_bytes(),before)
