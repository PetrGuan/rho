"""Only synthetic, temporary, private credential metadata. Never expose or resolve a credential."""
import fcntl
import json
import os
from pathlib import Path
import socket
import subprocess as sp
from check_catalog import stamp
from contract import Server,pack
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
