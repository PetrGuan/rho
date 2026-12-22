"""Only synthetic keys; no account, browser, project resources or model transport."""
import contextlib
import json
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import tempfile
import termios
import time

from check_catalog import stamp
from contract import Server,pack
from inventory_cases import save
from terminal_cases import Screen,owner

LOGIN=['auth','login','openai','--api-key']
LOGOUT=['auth','logout','openai']
CHECK=['auth','check','--provider','openai','--json']
KEY='test-only-key-123'
OTHER='test-only-other'
ENV='test-only-env'
ACCOUNT=dict(type='oauth',access=OTHER,refresh=OTHER,expires=1)


def item(value=KEY):return dict(type='api_key',key=value)


def redacted(*outputs):
    for output in outputs:
        assert not any(v.encode() in output for v in (KEY,OTHER,ENV))


@contextlib.contextmanager
def prompt(app,cwd,env,*flags,status=0,error=None,pass_fds=(),ask=True,controlling=True):
    master,slave=os.openpty()
    try:
        before=termios.tcgetattr(slave)
        args=[app,*LOGIN,*flags]
        with tempfile.TemporaryFile() as log,sp.Popen(owner(args) if controlling else args,cwd=cwd,env=env,
                pass_fds=pass_fds,stdin=slave,stdout=slave,stderr=log) as proc:
            s=Screen(master,slave,proc);s.original=before
            try:
                if ask:
                    s.until(b'(hidden; Ctrl+C cancels): ')
                    assert not termios.tcgetattr(slave)[3]&(termios.ECHO|termios.ICANON)
                yield s
                until=time.monotonic()+6
                while proc.poll() is None and time.monotonic()<until:s.read(.04)
                while s.read():pass
                log.seek(0);err=log.read();redacted(err,s.data)
                assert proc.poll()==status,(proc.poll(),status,err)
                if error:assert error in err,err
                elif status==0:assert not err
                assert (b'Saved OpenAI API key locally.' in s.data)==(status==0)
                if not ask:assert not s.data
            finally:
                if proc.poll() is None:proc.kill();os.close(master);master=None
    finally:
        if master is not None:os.close(master)
        os.close(slave)


class KeyCommands:
    def test_credential_commands_require_exact_intent_and_do_not_take_keys_as_arguments(self):
        state=self.user_home()
        for args in [LOGIN+['not-a-key'],LOGIN+['--api-key'],LOGIN+['--no-browser'],LOGIN+['--json'],
                     ['auth','login','openai'],['auth','login','local','--api-key'],['auth','login','openai','--api-key=value'],
                     LOGOUT+['--api-key'],LOGOUT+['extra'],LOGOUT+['--agent-dir','--json'],['auth','logout','other'],
                     ['--mode','rpc',*LOGOUT],['--agent-dir',state,*LOGOUT]]:
            self.assertEqual(self.manage(*args,fail=True),'rho: InvalidAuthCommand\n')
        for app in (self.app,self.replay_app):
            p=sp.run([app,*LOGIN],cwd=self.wd,env=self.env,capture_output=True,input=KEY.encode()+b'\n',timeout=4)
            redacted(p.stdout,p.stderr);self.assertEqual((p.returncode,p.stdout),(1,b''));self.assertIn(b'foreground controlling terminal',p.stderr)
        self.assertFalse(state.exists());self.assertNotIn(b'RHO_TEST_KEY_APPLIED_FD',self.app.read_bytes())

    def test_credential_logout_keeps_other_providers_and_environment_and_is_idempotent(self):
        state=self.user_home();file=state/'auth.json';self.env['OPENAI_API_KEY']=ENV
        self.assertIn('No stored',self.manage(*LOGOUT));self.assertFalse(state.exists())
        state.mkdir(mode=0o700,parents=True);save(file,dict(openai=item(),google=ACCOUNT))
        (state/'settings.json').write_text('{invalid');(state/'models.json').write_text('{invalid')
        self.assertEqual(json.loads(self.manage(*CHECK))['source'],'stored')
        self.assertEqual(self.manage(*LOGOUT),'Removed stored OpenAI API key. Environment variables are unchanged.\n')
        self.assertEqual(json.loads(file.read_bytes()),dict(google=ACCOUNT))
        self.assertEqual(json.loads(self.manage(*CHECK))['source'],'environment')
        before=stamp(file);self.assertIn('No stored',self.manage(*LOGOUT));self.assertEqual(stamp(file),before)
        del self.env['OPENAI_API_KEY']
        p=sp.run([self.app,*CHECK],cwd=self.wd,env=self.env,capture_output=True,input=b'',timeout=4)
        self.assertEqual((p.returncode,json.loads(p.stdout)['status'],p.stderr),(1,'not_ready',b''))
        self.assertFalse(self.logs() or list(self.wd.iterdir()))

    def test_credential_logout_refuses_account_dynamic_key_invalid_state_and_unresolved_rotation(self):
        state=self.resource_home();file=state/'auth.json';marker=state/'.auth-openai.lock'
        for value in (ACCOUNT,item('!touch unexpected'),item('$OPENAI_API_KEY')):
            save(file,dict(openai=value));before=stamp(file)
            self.assertIn('cannot replace or remove',self.manage(*LOGOUT,fail=True));self.assertEqual(stamp(file),before)
        file.write_text('{'+OTHER);before=stamp(file)
        self.assertIn('InvalidCredentialStore',self.manage(*LOGOUT,fail=True));self.assertEqual(stamp(file),before)
        save(file,dict(openai=item()));file.chmod(0o644);before=stamp(file)
        self.assertIn('UnsafeStateFile',self.manage(*LOGOUT,fail=True));self.assertEqual(stamp(file),before)
        file.chmod(0o600);marker.write_bytes(b'\0');marker.chmod(0o600);before=stamp(marker),stamp(file)
        self.assertIn('review',self.manage(*LOGOUT,fail=True));self.assertEqual((stamp(marker),stamp(file)),before)
        self.assertFalse((self.wd/'unexpected').exists())

    def test_credential_logout_termination_after_commit_reports_but_cannot_stall(self):
        state=self.resource_home();file=state/'auth.json'
        for blocked in (False,True):
            save(file,dict(openai=item()));read,write=os.pipe()
            try:
                if blocked:
                    os.set_blocking(write,False)
                    try:
                        while True:os.write(write,b'x'*512)
                    except BlockingIOError:pass
                    os.set_blocking(write,True)
                a,b=socket.socketpair()
                with a,b,sp.Popen([self.replay_app,*LOGOUT],env=dict(self.env,RHO_TEST_KEY_APPLIED_FD=str(b.fileno())),
                        pass_fds=(b.fileno(),),cwd=self.wd,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=write if blocked else sp.PIPE) as proc:
                    b.close();a.settimeout(4)
                    try:
                        self.assertEqual(a.recv(1),b'!');self.assertEqual(json.loads(file.read_bytes()),{})
                        proc.terminate();a.close()  # The signal can arrive before the barrier starts polling.
                        out,err=proc.communicate(timeout=2)
                        self.assertEqual((proc.returncode,out),(143,b''))
                        if not blocked:
                            redacted(err);self.assertIn(b'committed, but local verification failed',err)
                    finally:
                        if proc.poll() is None:proc.kill()
            finally:os.close(read);os.close(write)

    def test_credential_logout_reports_commit_even_if_inspection_or_output_fails(self):
        state=self.resource_home();file=save(state/'auth.json',dict(openai=item()))
        a,b=socket.socketpair()
        with a,b,sp.Popen([self.replay_app,*LOGOUT],env=dict(self.env,RHO_TEST_KEY_APPLIED_FD=str(b.fileno())),
                pass_fds=(b.fileno(),),cwd=self.wd,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            b.close();a.settimeout(4)
            try:
                self.assertEqual(a.recv(1),b'!');self.assertEqual(json.loads(file.read_bytes()),{})
                save(file,dict(openai=item(OTHER)));before=stamp(file);a.close();out,err=proc.communicate(timeout=4)
                redacted(out,err);self.assertEqual((proc.returncode,out),(1,b''));self.assertIn(b'committed, but local verification failed',err)
                self.assertEqual(stamp(file),before)
            finally:
                if proc.poll() is None:proc.kill()
        read,write=os.pipe();os.close(read)
        try:
            p=sp.run([self.app,*LOGOUT],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=write,stderr=sp.PIPE,timeout=4)
            self.assertEqual(p.returncode,1);self.assertIn(b'committed, but reporting failed',p.stderr);redacted(p.stderr)
            self.assertEqual(json.loads(file.read_bytes()),{})
        finally:os.close(write)


class KeyHeadless:
    def test_credential_headless_login_does_not_consume_terminal_input(self):
        state=self.user_home()
        with prompt(self.app,self.wd,self.env,status=1,error=b'foreground controlling terminal',ask=False):pass
        self.assertFalse(state.exists());self.assertNotIn(b'hidden; Ctrl+C cancels',self.app.read_bytes())


class KeyPrompts:
    def test_credential_login_hides_key_replaces_locally_and_never_contacts_a_model(self):
        default=self.user_home();state=Path(self.env['HOME'])/'private';file=state/'auth.json';args=['--agent-dir',state]
        with Server([]) as peer:
            env=dict(self.env,TERM='dumb',OPENAI_API_KEY=ENV,OPENAI_BASE_URL=peer.url)
            for i,value in enumerate((KEY,KEY,OTHER)):
                with prompt(self.app,self.wd,env,*args) as s:
                    self.assertEqual(b'Replace stored' in s.data,i!=0)
                    s.send(b'X\x7f'+value[:5].encode());s.send(value[5:].encode()+b'\r')
                self.assertEqual(json.loads(file.read_bytes()),dict(openai=item(value)))
                if i==0:before=stamp(file)
                if i==1:self.assertEqual(stamp(file),before)
                self.assertEqual(json.loads(self.manage(*CHECK,*args))['source'],'stored')
            self.assertFalse(peer.requests)
        self.assertEqual((state.stat().st_mode&0o777,file.stat().st_mode&0o777),(0o700,0o600))
        self.assertFalse(default.exists() or list(self.wd.iterdir()))
        self.assertIn('Removed',self.manage(*LOGOUT,*args));self.assertEqual(json.loads(file.read_bytes()),{})

    def test_credential_login_cancellation_and_invalid_input_leave_no_file(self):
        state=self.user_home()
        with prompt(self.app,self.wd,self.env,controlling=False,ask=False,status=1,error=b'foreground controlling terminal'):pass
        for raw in (b'\x03',b'\x04',b'\x1a',b' with spaces\r',b'\x1b[200~bad\x1b[201~\r',b'\r'):
            with prompt(self.app,self.wd,self.env,status=1) as s:
                if raw!=b'\r':s.send(KEY.encode())
                s.send(raw)
            self.assertFalse(state.exists())
        for sig,status in [(signal.SIGINT,1),(signal.SIGTERM,143)]:
            with prompt(self.app,self.wd,self.env,status=status) as s:
                s.send(KEY.encode());s.proc.send_signal(sig)
            self.assertFalse(state.exists())

    def test_credential_login_bounds_input_without_saving_or_echoing_a_truncated_key(self):
        state=self.user_home();file=state/'auth.json'
        for size in (4097,4096):
            data=(KEY*300)[:size].encode()
            with prompt(self.app,self.wd,self.env,status=int(size>4096)) as s:
                for start in range(0,size,256):s.send(data[start:start+256]);time.sleep(.003)
                s.send(b'\r')
            if size>4096:self.assertFalse(state.exists())
            else:self.assertTrue(json.loads(file.read_bytes())['openai']['key'].encode()==data)

    def test_credential_login_preserves_other_writers_and_rejects_changed_accounts(self):
        state=self.resource_home();file=state/'auth.json';marker=state/'.auth-openai.lock'
        with prompt(self.app,self.wd,self.env) as s:
            save(file,dict(google=ACCOUNT));s.send(KEY.encode()+b'\r')
        self.assertEqual(json.loads(file.read_bytes()),dict(google=ACCOUNT,openai=item()))
        for other in (item(OTHER),ACCOUNT,None):
            save(file,dict(openai=item()))
            with prompt(self.app,self.wd,self.env,status=1,error=b'credentials changed') as s:
                save(file,dict(openai=other) if other else {});before=stamp(file);s.send(b'different\r')
            self.assertEqual(stamp(file),before)
        save(file,dict(openai=ACCOUNT))
        with prompt(self.app,self.wd,self.env,status=1,ask=False,error=b'cannot replace or remove'):pass
        save(file,dict(openai=item()));before=stamp(file)
        with prompt(self.app,self.wd,self.env,status=1,error=b'review') as s:
            marker.write_bytes(b'\x01');marker.chmod(0o600);s.send(OTHER.encode()+b'\r')
        self.assertEqual(stamp(file),before);self.assertEqual(marker.read_bytes(),b'\x01')

    def test_credential_login_does_not_overwrite_a_competing_login_or_write_to_pi(self):
        state=self.user_home();file=state/'auth.json'
        for folder in (self.wd,self.env['PI_CODING_AGENT_DIR']):
            with prompt(self.app,self.wd,self.env,'--agent-dir',folder,status=1,ask=False):pass
            self.assertFalse((Path(folder)/'auth.json').exists())
        with prompt(self.app,self.wd,self.env,status=1,error=b'credentials changed') as slow:
            with prompt(self.app,self.wd,self.env) as first:first.send(KEY.encode()+b'\r')
            before=stamp(file);slow.send(OTHER.encode()+b'\r')
        self.assertEqual(stamp(file),before)
        self.assertTrue(json.loads(file.read_bytes())['openai']==item())

    def test_credential_login_unchanged_keeps_the_marker_error_on_recheck(self):
        state=self.resource_home();file=save(state/'auth.json',dict(openai=item()));before=stamp(file)
        a,b=socket.socketpair();env=dict(self.env,RHO_TEST_KEY_APPLIED_FD=str(b.fileno()))
        with a,b,prompt(self.replay_app,self.wd,env,status=1,error=b'needs review',pass_fds=(b.fileno(),)) as s:
            b.close();a.settimeout(4);s.send(KEY.encode()+b'\r');self.assertEqual(a.recv(1),b'!')
            (state/'.auth-openai.lock').write_bytes(b'\0');a.close()
        self.assertEqual(stamp(file),before)

    def test_credential_login_restores_terminal_before_saving_and_rechecks_marker(self):
        state=self.resource_home();file=save(state/'auth.json',dict(openai=item()));before=stamp(file)
        for cancel in (True,False):
            a,b=socket.socketpair();env=dict(self.env,RHO_TEST_STORE_SYNC_FD=str(b.fileno()))
            with a,b,prompt(self.replay_app,self.wd,env,status=143 if cancel else 1,pass_fds=(b.fileno(),)) as s:
                b.close();a.settimeout(4);s.send(OTHER.encode()+b'\r');self.assertEqual(a.recv(1),b'!')
                self.assertEqual(termios.tcgetattr(s.slave),s.original)
                if cancel:s.proc.terminate()
                else:(state/'.auth-openai.lock').write_bytes(b'\0')
                a.close()
            self.assertEqual(stamp(file),before);self.assertFalse(list(state.glob('.rho-*')))
