"""Ordinary providers and startup must not depend on Pi's brand or account services."""
import contextlib
from pathlib import Path
import select
import socket
import subprocess as sp
from contract import CASES,pack
from fork_cases import ask
from transport_cases import endpoint


@contextlib.contextmanager
def unrelated_services(case):
    agent=case.resource_home();pi=Path(case.env['PI_CODING_AGENT_DIR']);project=case.wd/'.rho'
    pi.mkdir(mode=0o700);project.mkdir(mode=0o700)
    with socket.socket() as listener:
        listener.bind(('127.0.0.1',0));listener.listen()
        gateway=f'http://127.0.0.1:{listener.getsockname()[1]}'
        case.env.pop('PI_OFFLINE',None)
        case.env.update(PI_RADIUS_GATEWAY=gateway,RADIUS_API_KEY='synthetic-unused-radius',PI_SHARE_VIEWER_URL=gateway)
        files={}
        for root in (agent,project,pi):
            path=root/'mcp.json'
            path.write_text(pack(dict(mcpServers={'radius':dict(url=gateway+'/mcp'),'radius-mcp':dict(url=gateway+'/second')})))
            path.chmod(0o600);files[path]=(path.stat().st_ino,path.stat().st_ctime_ns,path.read_bytes())
        yield
        case.assertFalse(select.select([listener],[],[],0)[0],'unexpected gateway connection')
        case.assertEqual(list(pi.iterdir()),[pi/'mcp.json'])
        for path,before in files.items():case.assertEqual((path.stat().st_ino,path.stat().st_ctime_ns,path.read_bytes()),before)
        for log in case.logs():case.assertNotIn(b'synthetic-unused-radius',log.read_bytes())


class IdentityCases:
    def test_identity_version_and_default_distribution_exclude_upstream_service_markers(self):
        binary=self.app.read_bytes()
        for marker in (b'radius.pi.dev',b'PI_RADIUS_GATEWAY',b'RADIUS_API_KEY',b'pi.dev/api/latest-version',
                       b'pi.dev/session/',b'clankolas.png',b'pi has joined Earendil',b'pi-coding-agent',
                       b'/arminsayshi',b'/dementedelves',b'Sign in with Radius',b'pi-messages'):
            self.assertFalse(marker in binary,marker)
        with unrelated_services(self):
            self.assertTrue(self.manage('--version').startswith('rho '));self.assertIn('native coding agent',self.manage('--help'))
            self.assertIn('UnsupportedProvider',self.manage('--provider','radius','--model','auto','-p','never',fail=True))
            with self.rpc('--no-session','--approve') as c:
                self.assertNotIn('model',c.call('get_state'));self.assertFalse(c.call('get_commands')['commands'])
                c.call('rho_reload');c.call('new_session');self.assertNotIn('model',c.call('get_state'))
            self.assertFalse(self.logs())

    def test_identity_unconfigured_startup_does_not_create_mcp_or_account_state(self):
        agent=self.resource_home();self.env.pop('PI_OFFLINE',None)
        with self.rpc('--approve') as c:
            c.call('get_state');c.call('rho_reload');c.call('new_session')
        self.assertEqual(list(agent.iterdir()),[]);self.assertEqual(list(self.wd.iterdir()),[])
        self.assertFalse(Path(self.env['PI_CODING_AGENT_DIR']).exists())

    def test_identity_local_model_session_and_reload_are_independent(self):
        agents=[]
        def reply(peer,index):
            agents.append(peer.headers.get_all('User-Agent'))
            self.assertNotIn('synthetic-unused-radius',str(peer.headers)+pack(peer.server.requests))
            peer.reply(CASES['read'][1])
        with unrelated_services(self),endpoint(reply) as peer:
            version=self.manage('--version').strip().replace(' ','/')
            args=['--approve','--base-url',peer.url,'--model','mock']
            run=sp.run([self.app,*args,'--session-id','local','-p','one'],env=self.env,cwd=self.wd,input=b'',capture_output=True,timeout=5)
            self.assertEqual((run.returncode,run.stdout,run.stderr),(0,'done:月\n'.encode(),b''))
            with self.rpc(*args,'--session','local') as c:
                self.assertEqual(c.call('get_state')['model']['provider'],'local');c.call('rho_reload');ask(c,'two')
            self.assertEqual(len(peer.requests),2);self.assertIn('one',pack(peer.requests[-1]))
            self.assertEqual(agents,[[version],[version]]);self.assertEqual(peer.auth,[[],[]])
            self.assertEqual(len(self.logs()),1)
