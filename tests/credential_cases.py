"""Only synthetic, temporary, private credential metadata. Never expose or resolve a credential."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess as sp
from check_catalog import stamp
from contract import CASES,Server,batch,pack
from inventory_cases import save


MARKER='fixture-private-auth'


class CredentialCases:
    def auth_list(self,*extra,err=None):
        p=sp.run([self.app,'auth','list',*extra],cwd=self.wd,env=self.env,input=b'ignored',capture_output=True,timeout=4)
        self.assertNotIn(MARKER.encode(),p.stdout+p.stderr)
        if err:
            self.assertEqual((p.returncode,p.stdout),(1,b''));self.assertIn(err.encode(),p.stderr);return
        self.assertEqual((p.returncode,p.stderr),(0,b''))
        rows=json.loads(p.stdout)
        for row in rows:self.assertEqual(set(row),{'providerId','type'})
        return rows

    def test_credential_check_distinguishes_stored_environment_missing_and_invalid_offline(self):
        state=self.user_home();path=state/'auth.json'
        def check(status,code,**extra):
            for flags in ([],['--json','--no-refresh','--agent-dir',str(state)]):
                p=sp.run([self.app,'auth','check',*flags,'--provider','openai'],env=self.env,cwd=self.wd,
                         input=MARKER.encode(),capture_output=True,timeout=4)
                self.assertNotIn(MARKER.encode(),p.stdout+p.stderr)
                self.assertEqual((p.returncode,p.stderr),(code,b''))
                if flags:self.assertEqual(json.loads(p.stdout),dict(status=status,provider='openai',**extra))
                else:self.assertEqual(p.stdout,(status+'\n').encode())
        with Server([]) as peer:
            self.env.update(OPENAI_BASE_URL=peer.url,HTTP_PROXY=peer.url,HTTPS_PROXY=peer.url)
            check('not_ready',1,reason='credentials_not_configured');self.assertFalse(state.exists())
            self.env['OPENAI_API_KEY']=MARKER;check('ready',0,authType='api_key',source='environment')
            state.mkdir(mode=0o700,parents=True);(state/'settings.json').write_text('{bad')
            save(state/'models.json',dict(providers=dict(openai=dict(apiKey='!touch executed'))))
            project=self.wd/'.rho';project.mkdir();save(project/'auth.json',dict(openai=dict(type='api_key',key=MARKER+'-project')))
            save(path,dict(google=dict(type='api_key',key=MARKER)));check('ready',0,authType='api_key',source='environment')
            save(path,dict(openai=dict(type='api_key',key=MARKER+'-stored')));before=stamp(path)
            self.env['OPENAI_API_KEY']='bad key';check('ready',0,authType='api_key',source='stored')
            self.assertEqual(stamp(path),before);self.env['OPENAI_API_KEY']=MARKER
            for item in (dict(type='api_key',key='!touch executed'),dict(type='api_key',key='$OPENAI_API_KEY'),
                         dict(type='oauth',access=MARKER,refresh=MARKER,expires=0)):
                save(path,dict(openai=item));check('not_ready',1,reason='credential_not_available',source='stored')
            save(path,dict(openai=dict(type='api_key',key=MARKER+' with spaces')));check('invalid',2,reason='invalid_state')
            path.write_text('{'+MARKER);check('invalid',2,reason='invalid_state');path.chmod(0o644)
            check('invalid',2,reason='invalid_state');path.unlink()
            marker=state/'.auth-openai.lock';marker.write_bytes(b'\0');marker.chmod(0o600);before=stamp(marker)
            check('invalid',2,reason='invalid_state');self.assertEqual(stamp(marker),before)
            self.assertFalse(peer.requests or self.logs() or (self.wd/'executed').exists())

    def test_credential_check_unavailable_cwd_is_invalid_not_missing(self):
        for flags in ([],['--json']):
            gone=self.wd/'removed';gone.mkdir()
            p=sp.run([self.app,'auth','check','--provider','openai',*flags],cwd=gone,preexec_fn=gone.rmdir,
                     env=self.env,stdin=sp.DEVNULL,capture_output=True,timeout=4)
            self.assertEqual((p.returncode,p.stderr),(2,b''))
            if flags:self.assertEqual(json.loads(p.stdout),dict(status='invalid',reason='invalid_state',provider='openai'))
            else:self.assertEqual(p.stdout,b'invalid\n')

    def test_credential_check_refuses_extra_inputs_and_invalid_scopes(self):
        args=['auth','check','--provider','openai']
        for flags in [[],['--provider'],['--provider','local'],['--provider',MARKER],['--json'],
                      *[['--provider','openai',*tail] for tail in [['--provider','openai'],['--credentials'],['--api-key',MARKER],
                        ['--json','--json'],['--no-refresh','--no-refresh'],['--base-url','http://127.0.0.1:9/v1'],
                        ['--mode','rpc'],['@file'],['-p',MARKER],['--agent-dir','--json']]]]:
            p=sp.run([self.app,'auth','check',*flags],env=self.env,cwd=self.wd,input=b'',capture_output=True,timeout=3)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(1,b'',b'rho: InvalidAuthCommand\n'))
        for extra in (['--agent-dir',str(self.wd)],['--agent-dir',self.env['PI_CODING_AGENT_DIR']]):
            p=sp.run([self.app,*args,*extra],env=dict(self.env,OPENAI_API_KEY=MARKER),cwd=self.wd,input=b'',capture_output=True,timeout=3)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(2,b'invalid\n',b''))
        self.assertFalse(list(self.wd.iterdir()))

    def test_credential_metadata_ignores_ambient_values_commands_and_project_config(self):
        state=self.user_home();project=self.wd/'.rho';project.mkdir(mode=0o700)
        save(project/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        self.env.update(OPENAI_API_KEY=MARKER,ANTHROPIC_API_KEY=MARKER)
        self.assertEqual(self.auth_list(),[]);self.assertFalse(state.exists())
        state.mkdir(parents=True,mode=0o700)
        with Server([]) as server:
            save(state/'settings.json',dict(defaultProvider='openai',defaultModel=MARKER,localBaseUrl=server.url))
            save(state/'models.json',dict(providers=dict(local=dict(apiKey='!touch executed'))))
            path=save(state/'auth.json',dict(openai=dict(type='api_key',key='!touch executed'),
                      google=dict(type='api_key',key='$OPENAI_API_KEY'),
                      anthropic=dict(type='oauth',access=MARKER,refresh=MARKER+'-other',expires=10)))
            path.write_bytes(b'\xef\xbb\xbf'+path.read_bytes());before=stamp(path)
            want=[dict(providerId='openai',type='api_key'),dict(providerId='google',type='api_key'),dict(providerId='anthropic',type='oauth')]
            self.assertEqual(self.auth_list(),want)
            self.assertEqual(self.auth_list('--agent-dir',str(state)),want)
            self.assertFalse(server.requests);self.assertEqual(stamp(path),before)
            self.assertEqual({p.name for p in state.iterdir()},{'auth.json','settings.json','models.json'})
        self.assertFalse((self.wd/'executed').exists())

    def test_credential_invalid_store_and_auth_arguments_do_not_echo_or_send(self):
        state=self.resource_home();path=state/'auth.json'
        for bad in ('{'+MARKER,pack({MARKER:dict(type='api_key',key=MARKER)}),pack({'openai':dict(type=MARKER)}),
                    pack(dict(openai=dict(type='api_key',key=MARKER+'\n'))),
                    pack(dict(openai=dict(type='api_key',key=MARKER,env={'OTHER':MARKER}))),
                    pack(dict(openai=dict(type='oauth',access=MARKER,refresh=MARKER,expires=-1))),
                    '{"openai":{},"openai":{}}'):
            path.write_text(bad);path.chmod(0o600);before=stamp(path)
            self.auth_list(err='InvalidCredentialStore');self.assertEqual(stamp(path),before)
        with path.open('wb') as f:f.truncate(256*1024+1)
        self.auth_list(err='LimitExceeded')
        with Server([]) as server:
            self.assertIn('InvalidAuthCommand',self.manage('--base-url',server.url,'--model','mock','auth','list',fail=True))
            for args in [['print-api-key'],['print-bearer-token'],['list','--credentials'],['list','--base-url',server.url],['list','--mode','rpc'],['list',MARKER]]:
                p=sp.run([self.app,'auth',*args],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,capture_output=True,timeout=3)
                self.assertEqual((p.returncode,p.stdout,p.stderr),(1,b'',b'rho: InvalidAuthCommand\n'))
            self.assertFalse(server.requests)
        self.assertFalse(self.logs())

    def test_credential_permissions_links_and_pi_state_are_never_loaded(self):
        state=self.resource_home();path=save(state/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        path.chmod(0o644);self.auth_list(err='UnsafeStateFile');path.chmod(0o600)
        state.chmod(0o755);self.auth_list(err='UnsafeStateDirectory');state.chmod(0o700)
        saved=state/'saved';path.rename(saved);path.symlink_to(saved)
        self.auth_list(err='InvalidStateFile');path.unlink();os.link(saved,path)
        self.auth_list(err='InvalidStateFile');path.unlink();saved.rename(path)
        before=stamp(path)
        self.env['PI_CODING_AGENT_DIR']='/System/Volumes/Data'+str(state)
        self.auth_list(err='PiStateIsReadOnly');self.assertEqual(stamp(path),before)
        del self.env['PI_CODING_AGENT_DIR'];default=state.parent.parent/'.pi/agent';default.parent.mkdir(mode=0o700);default.symlink_to(state)
        self.auth_list(err='PiStateIsReadOnly');self.assertEqual(stamp(path),before)

    def test_credential_default_and_explicit_pi_file_targets_are_not_rho_credentials(self):
        state=self.resource_home();path=save(state/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        before=stamp(path)
        for pi in (state.parent.parent/'.pi/agent',Path(self.env['PI_CODING_AGENT_DIR'])):
            pi.mkdir(mode=0o700,parents=True,exist_ok=True);alias=pi/'auth.json'
            alias.symlink_to('/System/Volumes/Data'+str(path))
            self.auth_list('--agent-dir',str(state),err='PiStateIsReadOnly')
            self.assertEqual(stamp(path),before);alias.unlink()

    def test_credential_unresolvable_link_does_not_hide_unrelated_project_files(self):
        state=self.resource_home();pi=state.parent.parent/'.pi/agent';pi.mkdir(mode=0o700,parents=True)
        alias=pi/'auth.json';alias.symlink_to('auth.json')
        (self.wd/'README.md').write_text('visible')
        p,req,_=self.replay([batch(('read',dict(path='README.md'))),CASES['read'][1]],['--no-session','-p','inspect'])
        self.assertEqual(p.returncode,0);self.assertEqual(req[-1]['messages'][-1]['content'],'visible')
        self.assertEqual(self.search('grep',path='README.md',pattern='visible'),('README.md:1: visible',{},False))

    def test_credential_default_store_inside_cwd_is_excluded_from_model_content(self):
        self.env['HOME']=str(self.wd)
        state=self.wd/'.rho/agent';state.mkdir(parents=True,mode=0o700)
        raw=dict(openai=dict(type='api_key',key=MARKER));secret=save(state/'auth.json',raw)
        stage=state/('.rho-'+'0'*32);stage.mkdir(mode=0o700);save(stage/'data',raw)
        save(self.wd/'auth.json',dict(project='visible'))
        pi=self.wd/'.pi/agent';pi.mkdir(parents=True,mode=0o700);other=save(pi/'auth.json',raw)
        paths=[str(f.relative_to(self.wd)) for f in (secret,other,stage/'data')]+[secret.as_uri(),'~/.rho/agent/auth.json']
        if (state/'AUTH.JSON').exists():paths.append('.rho/agent/AUTH.JSON')
        for path in paths:
            p,requests,events=self.replay([batch(('read',dict(path=path))),CASES['read'][1]],['--no-session','-p','inspect'])
            self.assertEqual(p.returncode,0);self.assertEqual(len(requests),2)
            self.assertFalse(MARKER in pack([requests,events]))
            self.assertEqual(requests[-1]['messages'][-1]['content'],'ProtectedCredential')
        p,requests,_=self.replay([batch(('read',dict(path='auth.json'))),CASES['read'][1]],['--no-session','-p','inspect'])
        self.assertEqual(p.returncode,0);self.assertEqual(json.loads(requests[-1]['messages'][-1]['content']),dict(project='visible'))

    def test_credential_grep_skips_protected_fds_but_returns_other_matches(self):
        self.env['HOME']=str(self.wd)
        state=self.wd/'.rho/agent';state.mkdir(parents=True,mode=0o700)
        secret=save(state/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        (self.wd/'normal.txt').write_text('fixture-visible')
        text,_,failed=self.search('grep',path=str(secret),pattern='fixture')
        self.assertTrue(failed);self.assertEqual(text,'ProtectedCredential')
        for path in ('.',str(state)):
            text,_,failed=self.search('grep',path=path,pattern='fixture',glob='*.json' if path!='.' else '*')
            self.assertFalse(failed);self.assertNotIn(MARKER,text)
            if path=='.':self.assertIn('normal.txt',text)

    def test_credential_model_reads_check_configured_hardlink_aliases_by_identity(self):
        state=self.resource_home();src=save(state/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        alias=self.wd/'other.txt';os.link(src,alias)
        rg=shutil.which('rg')
        if not rg:self.skipTest('optional ripgrep not installed')
        self.env['PATH']=str(Path(rg).resolve().parent)
        alternate=state.parent.parent/'alternate';alternate.mkdir(mode=0o700)
        for custom in (False,True):
            if custom:
                self.env['RHO_CODING_AGENT_DIR']='/System/Volumes/Data'+str(state)
                flags=['--agent-dir',str(alternate)]
            else:
                self.env['HOME']=str(alternate)
                flags=['--agent-dir',str(state)]
            p,requests,events=self.replay([batch(('read',dict(path='other.txt')),('grep',dict(path='other.txt',pattern='fixture'))),CASES['read'][1]],
                                          [*flags,'--no-session','-t','read,grep','-p','inspect'])
            self.assertEqual((p.returncode,len(requests)),(0,2))
            self.assertFalse(MARKER in pack([requests,events]))
            self.assertEqual([r['content'] for r in requests[-1]['messages'] if r['role']=='tool'],['ProtectedCredential']*2)

        allowed=save(self.wd/'ordinary',dict(project='visible'));os.link(allowed,self.wd/'source')
        text,_,failed=self.search('grep',path='.',pattern='fixture|visible')
        self.assertFalse(failed);self.assertNotIn(MARKER,text);self.assertIn('source:',text)

    def test_credential_excludes_symlink_destination_even_with_an_unrelated_basename(self):
        state=self.resource_home();other=state.parent.parent/'.pi/agent';other.mkdir(parents=True,mode=0o700)
        folder=self.wd/'dotfiles';folder.mkdir(mode=0o700)
        path=save(folder/'credentials.json',dict(openai=dict(type='api_key',key=MARKER)))
        (folder/'visible.txt').write_text('fixture-visible')
        for root in (state,other):
            link=root/'auth.json';link.symlink_to(path)
            self.assertEqual(path.stat().st_nlink,1)
            p,req,events=self.replay([batch(('read',dict(path=str(path)))),CASES['read'][1]],['--no-session','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2));self.assertFalse(MARKER in pack([req,events]))
            self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
            text,_,failed=self.search('grep',path=str(path),pattern='fixture')
            self.assertTrue(failed);self.assertEqual(text,'ProtectedCredential')
            text,_,failed=self.search('grep',path=str(folder),pattern='fixture')
            self.assertFalse(failed);self.assertNotIn(MARKER,text);self.assertIn('visible.txt:',text)
            link.unlink()

    def test_credential_linked_instruction_or_template_is_not_model_context(self):
        state=self.resource_home();link=state/'auth.json'
        for name in ('AGENTS.md','prompts/book.md','skills/hello/SKILL.md'):
            f=state/name;f.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
            save(f,dict(openai=dict(type='api_key',key=MARKER)));link.symlink_to(f)
            with Server([]) as server:
                p=sp.run([self.app,'--base-url',server.url,'--model','mock','-p','inspect'],env=self.env,cwd=self.wd,
                         input=b'',capture_output=True,timeout=5)
                self.assertFalse(bool(server.requests));self.assertEqual(p.returncode,1)
                self.assertNotIn(MARKER.encode(),p.stdout+p.stderr)
            link.unlink();f.unlink()

    def test_credential_dangling_link_protected_before_creating_any_parent(self):
        state=self.resource_home();pi=state.parent.parent/'.pi/agent';pi.mkdir(mode=0o700,parents=True)
        for root in (pi,state):
            alias=root/'auth.json';target=self.wd/'dotfiles'/'keys.json'
            alias.symlink_to('/System/Volumes/Data'+str(target))
            write=('write',dict(path='dotfiles/./keys.json',content='x'))
            for ops in ([write],[('write',dict(path='sibling',content='x')),write]):
                p,req,_=self.replay([batch(*ops),CASES['read'][1]],['--no-session','--allow-effects','write','-p','inspect'])
                self.assertEqual((p.returncode,len(req)),(0,2))
                self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
                self.assertFalse(target.parent.exists());self.assertFalse((self.wd/'sibling').exists())
            alias.unlink()

    def test_credential_future_parent_and_descendant_are_not_project_write_targets(self):
        state=self.resource_home();alias=state/'auth.json';target=self.wd/'dotfiles'/'keys'
        alias.symlink_to(target)
        for name in ('dotfiles','dotfiles/keys/more','dotfiles2','dotfiles/keys2'):
            write=batch(('write',dict(path=name,content='ok')))
            p,req,_=self.replay([write,CASES['read'][1]],['--no-session','--allow-effects','write','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2))
            if name.endswith('2'):self.assertEqual((self.wd/name).read_text(),'ok')
            else:
                self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
                self.assertFalse(target.parent.exists())

    def test_credential_guard_uses_relative_descriptors_beyond_absolute_path_limit(self):
        state=self.resource_home();self.wd=self.wd/('w'*230);self.wd.mkdir(mode=0o700)
        parts=[letter*205 for letter in 'abcd'];path='/'.join([*parts,'note'])
        limit=os.pathconf(self.wd,'PC_PATH_MAX');self.assertLess(len(path),limit);self.assertGreater(len(str(self.wd/path)),limit)
        flags=['--no-session','--allow-effects','write','-p','inspect']
        write=('write',dict(path=path,content='first'))
        alias=state/'auth.json';alias.symlink_to(self.wd/parts[0])
        p,req,_=self.replay([batch(write),CASES['read'][1]],flags)
        self.assertEqual((p.returncode,len(req)),(0,2));self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
        self.assertFalse((self.wd/parts[0]).exists());alias.unlink()
        for leaf in ('note','data','auth.json'):
            path='/'.join([*parts,leaf])
            ops=batch(('write',dict(path=path,content='first')),('edit',dict(path=path,oldText='first',newText='later')))
            p,req,_=self.replay([ops,batch(('read',dict(path=path))),CASES['read'][1]],flags)
            self.assertEqual((p.returncode,len(req)),(0,3));self.assertEqual(req[-1]['messages'][-1]['content'],'later')

    def test_credential_long_relative_link_protects_only_its_future_destination(self):
        parent=self.wd/('p'*200)/('q'*82);state=parent/'state';state.mkdir(mode=0o700,parents=True)
        self.wd=parent/'work';self.wd.mkdir(mode=0o700)
        path='/'.join([*(letter*198 for letter in 'abcd'),'future'])
        link='../work/'+path;self.assertLess(len(link),1024);self.assertGreater(len(str(state/link)),1024)
        (state/'auth.json').symlink_to(link)
        flags=['--agent-dir',str(state),'--no-session','--allow-effects','write','-p','inspect']
        for name in ('README.md',path):
            p,req,_=self.replay([batch(('write',dict(path=name,content='ok'))),CASES['read'][1]],flags)
            self.assertEqual((p.returncode,len(req)),(0,2))
            result=req[-1]['messages'][-1]['content']
            if name==path:self.assertEqual(result,'ProtectedCredential')
            else:self.assertEqual(result,'Successfully wrote to README.md')
        self.assertFalse((self.wd/path.split('/')[0]).exists())
        # Set up the same long target without passing its absolute spelling to the OS.
        fd=os.open(self.wd,os.O_RDONLY)
        try:
            for part in path.split('/')[:-1]:
                os.mkdir(part,mode=0o700,dir_fd=fd);child=os.open(part,os.O_RDONLY,dir_fd=fd);os.close(fd);fd=child
            with os.fdopen(os.open('future',os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600,dir_fd=fd),'w') as f:f.write(MARKER)
        finally:os.close(fd)
        p,req,events=self.replay([batch(('read',dict(path=path))),CASES['read'][1]],flags)
        self.assertEqual((p.returncode,len(req)),(0,2));self.assertFalse(MARKER in pack([req,events]))
        self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')

    def test_credential_leaf_past_path_max_uses_the_active_or_overridden_directory(self):
        state=self.resource_home();old=state.parent.parent
        for letter in 'abcd':old=old/(letter*200)
        old=old/('x'*(1017-len(bytes(old))));old.mkdir(parents=True,mode=0o700)
        self.assertEqual(len(bytes(old)),1018)
        target=save(self.wd/'keys.json',dict(openai=dict(type='api_key',key=MARKER)))
        fd=os.open(old,os.O_RDONLY)
        try:os.symlink(target,'auth.json',dir_fd=fd)
        finally:os.close(fd)
        (self.wd/'visible').write_text('normal')
        rg=shutil.which('rg')
        if not rg:self.skipTest('optional ripgrep not installed')
        self.env.update(PATH=str(Path(rg).resolve().parent),RHO_CODING_AGENT_DIR=str(old))
        ops=batch(('read',dict(path='keys.json')),('grep',dict(path='keys.json',pattern='fixture')),('read',dict(path='visible')))
        for active in (state,old):
            p,req,events=self.replay([ops,CASES['read'][1]],['--agent-dir',str(active),'--no-session','-t','read,grep','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2));self.assertFalse(MARKER in pack([req,events]))
            self.assertEqual([m['content'] for m in req[-1]['messages'] if m['role']=='tool'],['ProtectedCredential']*2+['normal'])
        fd=os.open(old,os.O_RDONLY)
        try:
            os.unlink('auth.json',dir_fd=fd)
            with os.fdopen(os.open('auth.json',os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600,dir_fd=fd),'wb') as f:f.write(target.read_bytes())
        finally:os.close(fd)
        self.assertEqual(self.auth_list('--agent-dir',str(old)),[dict(providerId='openai',type='api_key')])

    def test_credential_resumes_physical_resolution_after_a_missing_component_is_cancelled(self):
        state=self.resource_home();(self.wd/'other/sub').mkdir(parents=True,mode=0o700)
        (self.wd/'alias').symlink_to('other/sub');(state/'auth.json').symlink_to(self.wd/'pending/../alias/../keys')
        for name in ('keys','other/keys'):
            p,req,_=self.replay([batch(('write',dict(path=name,content='ok'))),CASES['read'][1]],
                                ['--no-session','--allow-effects','write','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2))
            want='Successfully wrote to keys' if name=='keys' else 'ProtectedCredential'
            self.assertEqual(req[-1]['messages'][-1]['content'],want)
        self.assertFalse((self.wd/'other/keys').exists())

    def test_credential_edit_preflight_checks_the_selected_future_target_before_sibling_effects(self):
        state=self.resource_home();(self.wd/'other/sub').mkdir(parents=True,mode=0o700)
        (self.wd/'alias').symlink_to('other/sub');target=self.wd/'other/key’s'
        target.write_text('initial');before=stamp(target)
        (state/'auth.json').symlink_to(self.wd/'pending/../alias/../key’s')
        request="other/key's";self.assertFalse((self.wd/request).exists())
        ops=batch(('write',dict(path='note',content='x')),('edit',dict(path=request,oldText='initial',newText='changed')))
        p,req,_=self.replay([ops,CASES['read'][1]],['--no-session','--allow-effects','write','-p','inspect'])
        self.assertEqual((p.returncode,len(req)),(0,2));self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
        self.assertEqual(stamp(target),before);self.assertFalse((self.wd/'note').exists())

    def test_credential_unsearchable_link_target_only_ignored_for_obsolete_environment_root(self):
        rg=shutil.which('rg')
        if not rg:self.skipTest('optional ripgrep not installed')
        state=self.resource_home();old=state.parent.parent/'old';old.mkdir(mode=0o700)
        archive=old/'archive';archive.mkdir(mode=0o700);(old/'auth.json').symlink_to('archive/keys')
        (archive/'keys').write_text(MARKER);(self.wd/'README.md').write_text('visible')
        self.env.update(PATH=str(Path(rg).resolve().parent),RHO_CODING_AGENT_DIR=str(old))
        ops=batch(('read',dict(path='README.md')),('grep',dict(path='README.md',pattern='visible')))
        archive.chmod(0)
        try:
            for current in (state,old):
                flags=['--agent-dir',str(current),'--no-session','-t','read,grep','-p','inspect']
                p,req,_=self.replay([ops,CASES['read'][1]],flags)
                self.assertEqual((p.returncode,len(req)),(0,2))
                want=['visible','README.md:1: visible'] if current==state else ['CredentialLookupFailed']*2
                self.assertEqual([m['content'] for m in req[-1]['messages'] if m['role']=='tool'],want)
        finally:archive.chmod(0o700)

    def test_credential_projected_denial_respects_only_the_overridden_root_exception(self):
        state=self.resource_home();old=state.parent.parent/'old';old.mkdir(mode=0o700)
        archive=old/'archive';archive.mkdir(mode=0o700);alias=old/'auth.json';alias.symlink_to('pending/../archive/keys')
        self.env['RHO_CODING_AGENT_DIR']=str(old)
        readme=self.wd/'README.md';note=self.wd/'note';readme.write_text('before')
        ops=batch(('write',dict(path='note',content='ok')),('edit',dict(path='README.md',oldText='before',newText='after')))
        archive.chmod(0)
        try:
            for current in (old,state):
                flags=['--agent-dir',str(current),'--no-session','--allow-effects','write','-p','inspect']
                p,req,events=self.replay([ops,CASES['read'][1]],flags)
                self.assertEqual((p.returncode,len(req)),(0,2))
                self.assertEqual([e['isError'] for e in events if e['type']=='tool_execution_end'],[current==old]*2)
                if current==old:
                    self.assertEqual([m['content'] for m in req[-1]['messages'] if m['role']=='tool'],['CredentialLookupFailed']*2)
                    self.assertEqual(readme.read_text(),'before');self.assertFalse(note.exists())
                else:
                    self.assertEqual(readme.read_text(),'after');self.assertEqual(note.read_text(),'ok')
        finally:archive.chmod(0o700)

    def test_credential_future_targets_use_the_destination_volumes_case_policy(self):
        state=self.resource_home();alias=state/'auth.json';alias.symlink_to(self.wd/'Keys')
        probe=self.wd/'UPPER';probe.touch();sensitive=not (self.wd/'upper').exists();probe.unlink()
        for name in ('Keys','keys'):
            p,req,_=self.replay([batch(('write',dict(path=name,content='ok'))),CASES['read'][1]],
                                ['--no-session','--allow-effects','write','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2))
            if sensitive and name=='keys':self.assertEqual((self.wd/name).read_text(),'ok')
            else:self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
            self.assertFalse((self.wd/'Keys').exists())

    def test_credential_obsolete_environment_file_does_not_block_writes_with_explicit_state(self):
        state=self.resource_home();obsolete=state.parent.parent/'old';obsolete.write_text('obsolete')
        self.env['RHO_CODING_AGENT_DIR']=str(obsolete)
        ops=batch(('write',dict(path='README.md',content='before')),('edit',dict(path='README.md',oldText='before',newText='after')))
        p,_,events=self.replay([ops,CASES['read'][1]],['--agent-dir',str(state),'--no-session','--allow-effects','write','-p','inspect'])
        self.assertEqual(p.returncode,0)
        self.assertEqual([e['isError'] for e in events if e['type']=='tool_execution_end'],[False,False])
        self.assertEqual((self.wd/'README.md').read_text(),'after');self.assertEqual(obsolete.read_text(),'obsolete')

    def test_credential_link_appearing_during_file_sync_prevents_model_publication(self):
        self.resource_home();pi=Path(self.env['PI_CODING_AGENT_DIR']);pi.mkdir(mode=0o700)
        target=self.wd/'keys.json';alias=pi/'auth.json'
        for tool in ('write','edit'):
            if tool=='edit':target.write_text('initial')
            prior=stamp(target) if target.exists() else None
            args=dict(path=target.name,**(dict(content='x') if tool=='write' else dict(oldText='initial',newText='x')))
            self.script.write_text(pack(dict(responses=[batch((tool,args)),CASES['read'][1]])))
            parent,child=socket.socketpair();env=dict(self.env,RHO_TEST_STORE_SYNC_FD=str(child.fileno()))
            with parent,child,sp.Popen([self.replay_app,'--no-session','--mode','json','--allow-effects','write','-p','inspect'],
                    cwd=self.wd,env=env,pass_fds=(child.fileno(),),stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                child.close();parent.settimeout(4)
                try:
                    self.assertEqual(parent.recv(1),b'!');self.assertTrue(list(self.wd.glob('.rho-*/data')))
                    alias.symlink_to(target);parent.close();out,err=p.communicate(timeout=5)
                    self.assertEqual((p.returncode,err),(0,b''));self.assertIn(b'ProtectedCredential',out)
                finally:
                    if p.poll() is None:p.kill()
            self.assertEqual(stamp(target) if target.exists() else None,prior)
            self.assertFalse(list(self.wd.glob('.rho-*')));alias.unlink()

    def test_credential_emergency_writeback_is_not_a_model_file(self):
        self.env['HOME']=str(self.wd)
        state=self.wd/'.rho/agent';state.mkdir(mode=0o700,parents=True)
        marker=state/'.auth-openai.lock';marker.write_bytes(b'\0'+MARKER.encode());marker.chmod(0o600)
        for path in (marker,self.wd/'other'):
            if path!=marker:os.link(marker,path)
            p,req,events=self.replay([batch(('read',dict(path=str(path)))),CASES['read'][1]],['--no-session','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2));self.assertFalse(MARKER in pack([req,events]))
            self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
            self.assertEqual(self.search('grep',path=path,pattern='fixture')[0],'ProtectedCredential')

    def test_credential_backup_writeback_uses_volume_identity_for_non_ascii_names(self):
        self.resource_home();backup=self.wd/'backup/.rho/agent';backup.mkdir(mode=0o700,parents=True)
        marker=backup/'.auth-openai.lock';marker.write_bytes(b'\0'+MARKER.encode());marker.chmod(0o600)
        alias=backup/'.auth-openai.locK'
        if not alias.exists():alias.write_text('separate file')
        p,req,events=self.replay([batch(('read',dict(path=str(alias)))),CASES['read'][1]],['--no-session','-p','inspect'])
        self.assertEqual((p.returncode,len(req)),(0,2));self.assertFalse(MARKER in pack([req,events]))
        self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential' if alias.samefile(marker) else 'separate file')

    def test_credential_moved_writeback_link_protects_the_single_link_destination(self):
        state=self.resource_home();marker=state/'.auth-openai.lock';target=self.wd/'ordinary.txt'
        target.write_bytes(b'\0'+MARKER.encode());target.chmod(0o600);marker.symlink_to(target)
        self.assertEqual(target.stat().st_nlink,1)
        p,req,events=self.replay([batch(('read',dict(path='ordinary.txt'))),CASES['read'][1]],['--no-session','-p','inspect'])
        self.assertEqual((p.returncode,len(req)),(0,2));self.assertFalse(MARKER in pack([req,events]))
        self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
        self.assertEqual(self.search('grep',path=target,pattern='fixture')[0],'ProtectedCredential')
        (self.wd/'visible').write_text('fixture-visible')
        text,_,failed=self.search('grep',path='.',pattern='fixture')
        self.assertFalse(failed);self.assertIn('visible:',text);self.assertNotIn('ordinary.txt',text)

    def test_credential_dangling_writeback_blocks_related_creations_and_sibling_effects(self):
        state=self.resource_home();alias=state/'.auth-openai.lock';dest=self.wd/'missing/keys'
        alias.symlink_to(dest)
        for name in ('missing','missing/keys','missing/keys/more'):
            ops=batch(('write',dict(path='note',content='x')),('write',dict(path=name,content='x')))
            p,req,_=self.replay([ops,CASES['read'][1]],['--no-session','--allow-effects','write','-p','inspect'])
            self.assertEqual((p.returncode,len(req)),(0,2))
            self.assertEqual(req[-1]['messages'][-1]['content'],'ProtectedCredential')
            self.assertFalse(dest.parent.exists());self.assertFalse((self.wd/'note').exists())

    def test_credential_preflight_rejects_sibling_write_before_credential_read(self):
        state=self.resource_home();src=save(state/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        os.link(src,self.wd/'other.txt')
        ops=batch(('write',dict(path='should-not-exist',content='x')),('read',dict(path='other.txt')))
        p,requests,events=self.replay([ops,CASES['read'][1]],['--allow-effects','write','-p','inspect'])
        self.assertEqual((p.returncode,len(requests)),(0,2));self.assertFalse((self.wd/'should-not-exist').exists())
        self.assertFalse(MARKER in pack([requests,events]))
        self.assertEqual(requests[-1]['messages'][-1]['content'],'ProtectedCredential')

    def test_credential_load_rechecks_privacy_after_waiting_for_the_directory_lock(self):
        state=self.resource_home();path=save(state/'auth.json',dict(openai=dict(type='api_key',key=MARKER)))
        before=stamp(path);parent,child=socket.socketpair();lock=os.open(state,os.O_RDONLY)
        try:
            fcntl.flock(lock,fcntl.LOCK_EX)
            env=dict(self.env,RHO_TEST_STORE_WAIT_FD=str(child.fileno()))
            with parent,child,sp.Popen([self.replay_app,'auth','list'],cwd=self.wd,env=env,pass_fds=(child.fileno(),),
                                       stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                child.close();parent.settimeout(3)
                try:
                    self.assertEqual(parent.recv(1),b'!');state.chmod(0o755)
                    fcntl.flock(lock,fcntl.LOCK_UN);parent.close();out,err=p.communicate(timeout=5)
                    self.assertEqual((p.returncode,out,err),(1,b'',b'rho: UnsafeStateDirectory\n'))
                finally:
                    if p.poll() is None:p.kill()
        finally:os.close(lock);state.chmod(0o700)
        self.assertEqual(stamp(path),before)
