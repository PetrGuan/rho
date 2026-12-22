"""One-shot login lifecycle: synthetic adapter, private PTY and IPv4 loopback only."""
import contextlib
import errno
import fcntl
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess as sp
import sys
import tempfile
import termios
import time

from contract import isolated,pack
from terminal_cases import Screen,owner

HOST='127.0.0.1'
BROWSER='fixture%2Bbrowser'
MANUAL='fixture-manual'


def disconnected(s):
    try:assert not s.recv(1)
    except ConnectionResetError:pass


def listeners(pid):
    result=sp.run(['/usr/sbin/lsof','-nP','-a','-p',str(pid),'-iTCP','-sTCP:LISTEN','-Fn'],
                  capture_output=True,timeout=4)
    assert result.returncode in (0,1) and not result.stderr
    return [line[1:] for line in result.stdout.decode().splitlines() if line.startswith('n')]


def closed(port):
    with socket.socket() as s:
        s.settimeout(1)
        assert s.connect_ex((HOST,port))==errno.ECONNREFUSED


class Peer:
    def __init__(self,proc,control,reader,master,slave):
        self.proc,self.control,self.reader,self.master,self.slave=proc,control,reader,master,slave
        self.screen=bytearray();self.nonce='';self.finished=False

    def line(self):
        data=self.reader.readline(1024)
        assert data.endswith(b'\n'),self.proc.poll()
        return data[:-1]

    def ready(self,prompt=False):
        uri,nonce=self.line().decode('ascii').split(' ')
        match=re.fullmatch(r'http://127\.0\.0\.1:(\d+)/callback',uri)
        assert match and re.fullmatch('[0-9a-f]{32}',nonce)
        self.uri,self.nonce,self.port=uri,nonce,int(match[1])
        if prompt:
            while b'Ctrl+C to cancel: ' not in self.screen:
                assert select.select([self.master],[],[],2)[0]
                self.screen.extend(os.read(self.master,8192))
        return self.port

    def finish(self,want='ok',writes=0,exchanges=0,**fields):
        line=self.line();self.private(line)
        result=json.loads(line)
        if isinstance(want,tuple):
            assert result['result'] in want,result
            want=result['result']
        for k,v in dict(result=want,writes=writes,exchanges=exchanges,**fields).items():
            assert result.get(k)==v,(k,v,result)
        assert self.proc.poll() is None
        self.finished=True
        return result

    def private(self,data):
        for value in (BROWSER,'fixture+browser',MANUAL,'synthetic-only','synthetic-refresh','not-for-display',self.nonce):
            if value:assert value.encode() not in data

    def connect(self):
        return socket.create_connection((HOST,self.port),timeout=3)

    def get(self,query=None,*,path='/callback',method='GET',host=None,headers='',split=False):
        if query is None:query=f'state={self.nonce}&code={BROWSER}'
        host=host or f'{HOST}:{self.port}'
        request=f'{method} {path}?{query} HTTP/1.1\r\nHost: {host}\r\n{headers}\r\n'.encode()
        with self.connect() as s:
            if split:
                for i in range(0,len(request),3):s.sendall(request[i:i+3])
            else:s.sendall(request)
            return self.response(s)

    def response(self,s):
        buf=bytearray()
        while True:
            part=s.recv(512)
            if not part:break
            buf.extend(part);assert len(buf)<1024
        self.private(buf)
        assert b'Cache-Control: no-store\r\n' in buf and b'\r\n\r\n' in buf
        return int(buf.split(b' ')[1])

    def submit(self,line):
        raw=line.encode() if isinstance(line,str) else line
        while raw:
            assert select.select([],[self.master],[],2)[1]
            raw=raw[os.write(self.master,raw[:512]):]

    def manual(self):return f'{self.uri}?code={MANUAL}&state={self.nonce}\r'


@contextlib.contextmanager
def attempt(probe,work,env,mode='browser',*,tty=False,term='xterm',**flags):
    master=slave=p=None
    first,second=socket.socketpair();first.settimeout(5)
    try:
        argv=[probe,pack(dict(mode=mode,**flags))]
        if tty:
            master,slave=os.openpty();before=termios.tcgetattr(slave);argv=owner(argv)
        settings=dict(env,RHO_TEST_LOGIN_FD=str(second.fileno()));settings.pop('TERM',None)
        if term is not None:settings['TERM']=term
        with first,second,first.makefile('rb') as reader,sp.Popen(argv,cwd=work,pass_fds=(second.fileno(),),
                env=settings,stdin=slave if tty else sp.DEVNULL,
                stdout=slave if tty else sp.PIPE,stderr=sp.PIPE) as proc:
            second.close();p=Peer(proc,first,reader,master,slave)
            try:
                yield p
                assert p.finished
                if tty and p.master is not None:
                    assert termios.tcgetattr(slave)==before
                    while select.select([master],[],[],0)[0]:p.screen.extend(os.read(master,8192))
                    p.private(p.screen)
                first.sendall(b'!');out,err=proc.communicate(timeout=4)
                assert proc.returncode==0 and not err and not out,proc.returncode
                assert not reader.read(1)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    # A failing assertion can leave a Darwin session leader draining PTY output.
                    if p.master is not None:os.close(p.master);p.master=None
    finally:
        if slave is not None:
            os.close(slave)
            if p is None or p.master is not None:os.close(master)


def check(probe,app,home):
    work=home/'project';work.mkdir(mode=0o700);env=isolated(home)
    def login(*args,**opts):return attempt(probe,work,env,*args,**opts)
    binary=app.read_bytes()
    assert all(mark not in binary for mark in (b'RHO_TEST_LOGIN_FD',b'fixture+browser',b'callback-ready',b'Paste the full redirect URL',b'Callback route not found.'))
    with sp.Popen([app,'--no-session','--mode','rpc'],cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
        try:
            proc.stdin.write(b'{"type":"get_state"}\n');proc.stdin.flush()
            assert select.select([proc.stdout],[],[],4)[0] and json.loads(proc.stdout.readline())['success']
            assert listeners(proc.pid)==[]
            assert proc.communicate(timeout=4)==(b'',b'') and proc.returncode==0
        finally:
            if proc.poll() is None:proc.kill()
    for args,code in [(['--help'],0),(['auth','list'],0),(['auth','check','--provider','openai'],1),(['auth','login','openai'],1)]:
        p=sp.run([app,*args],cwd=work,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=4)
        assert p.returncode==code
    for lazy in (False,True):
        for mode,want in [('idle','idle'),('mismatch','ProviderMismatch'),('cancelled','Aborted')]:
            with login(mode,lazy=lazy) as p:p.finish(want,starts=0,loads=0)
        with login('device',lazy=lazy,twice=True,wait_first=False,actions=['complete','complete']) as p:
            p.finish(writes=2,loads=int(lazy),starts=2,polls=[0,0])
    with login(fail_load=True) as p:p.finish('ProviderUnavailable',loads=1,starts=0)
    with login(fail_notify=True) as p:
        port=p.ready();p.finish('FakeLaunchFailure');closed(port)
    with login('either') as p:p.finish('TerminalMismatch')
    with login('manual',tty=True) as p:p.finish('MissingRedirectPort')
    with socket.socket() as occupied:
        occupied.bind((HOST,0));occupied.listen();port=occupied.getsockname()[1]
        for mode in ('either','manual'):
            with login(mode,tty=True,port=port) as p:p.finish('CallbackUnavailable')
    for term in ('dumb',None):
        with login('manual',tty=True,port=port,term=term) as p,socket.socket() as other:
            # A bound, non-listening socket can silently drop a SYN on macOS.
            assert p.ready(True)==port and listeners(p.proc.pid)==[]
            try:other.bind((HOST,port))
            except OSError as e:assert e.errno==errno.EADDRINUSE
            else:raise AssertionError('manual redirect port was unreserved')
            p.submit('X\x7f'+p.manual());p.finish(writes=1,exchanges=1,received='manual')
            other.bind((HOST,port))
    for method,sig in [('wait',signal.SIGINT),('wait',signal.SIGTSTP),('wait',None),('remaining',None)]:
        with login('either',tty=True,hold_notify=method,expires_ms=1800) as p:
            p.ready();start=time.monotonic()
            if sig is None:p.submit(b'\x03')
            else:p.proc.send_signal(sig)
            p.finish('Aborted');assert time.monotonic()-start<1;closed(p.port)
    with login('either',tty=True) as p:
        p.ready(True);os.close(p.master);p.master=None
        p.finish(('Aborted','TerminalModeFailed'));closed(p.port)
    with login() as p:
        port=p.ready();assert listeners(p.proc.pid)==[f'{HOST}:{port}']
        with p.connect() as spare:
            assert p.get(path='/wrong')==p.get(method='POST')==404
            assert p.get(host='example.invalid')==p.get(headers='Host: wrong\r\n')==400
            state='state='+p.nonce
            for bad in ('state=wrong&code=a',state,state+'&code=',state+'&code=%',state+'&code=%0a',
                        state+'&code=a&code=b',state+'&code=a&'+state,state+'&code=a&%73tate=b'):
                assert p.get(bad)==400
            assert p.get(headers='Transfer-Encoding: chunked\r\n')==400
            assert p.get(split=True)==200
            p.finish(writes=1,exchanges=1,received='browser');disconnected(spare);closed(port)
    old=p.nonce
    with login(port=port,lazy=False) as p:
        assert p.ready()==port and p.nonce!=old
        assert p.get('state='+old+'&code='+BROWSER)==400
        assert p.get('state='+p.nonce+'&error=denied&error_description=not-for-display')==400
        p.finish('AuthorizationDenied',loads=0);closed(port)
    with login('either',tty=True,exchange='failure') as p:
        p.ready(True);p.submit(p.manual()[:-10]);assert p.get()==502
        p.finish('FakeExchangeFailure',exchanges=1);closed(p.port)
    with login('either',tty=True) as p:
        p.ready(True)
        with p.connect() as incomplete:
            incomplete.sendall(b'GET /callback?code=partial');p.submit(p.manual())
            p.finish(writes=1,exchanges=1,received='manual');disconnected(incomplete);closed(p.port)
    for how in ('together','late','partial','cancel','invalid','bad_byte'):
        together=how=='together'
        with login('either',tty=True,hold_peer=not together) as p:
            p.ready(True)
            with p.connect() as browser:
                if together:
                    browser.sendall(b'GET ');assert p.get(path='/other')==404
                    p.proc.send_signal(signal.SIGSTOP);Screen(p.master,p.slave,p.proc).stopped()
                request=f'/callback?state={p.nonce}&code={BROWSER} HTTP/1.1\r\nHost: {HOST}:{p.port}\r\n\r\n'.encode()
                browser.sendall(request if together else b'GET '+request)
                if not together:assert p.line()==b'callback-ready'
                line=p.manual()[:-1]+'&extra='+'a'*650
                line+=dict(partial='',cancel='\x03',invalid='&code=duplicate\r',bad_byte=' ').get(how,'\r')
                p.submit(line)
                queued=fcntl.ioctl(p.slave,termios.FIONREAD,b'\0'*4)
                assert int.from_bytes(queued,sys.byteorder)==len(line)
                if together:p.proc.send_signal(signal.SIGCONT)
                else:p.control.sendall(b'!')
                if how=='partial':
                    assert p.response(browser)==200
                    p.finish(writes=1,exchanges=1,received='browser')
                else:
                    if how in ('cancel','invalid','bad_byte'):p.finish('Aborted' if how=='cancel' else 'InvalidRedirect')
                    else:p.finish(writes=1,exchanges=1,received='manual')
                    disconnected(browser)
                closed(p.port)
    for how in ('ok','abort','expiry'):
        with login('either',tty=True,exchange='wait',expires_ms=450 if how=='expiry' else 5000) as p:
            p.ready(True);p.submit('partial')
            with p.connect() as spare,p.connect() as winner:
                winner.sendall(f'GET /callback?state={p.nonce}&code={BROWSER} HTTP/1.1\r\nHost: {HOST}:{p.port}\r\n\r\n'.encode())
                assert p.line()==b'claimed';closed(p.port);disconnected(spare)
                if how=='ok':p.control.sendall(b'!')
                if how=='abort':p.proc.terminate()
                assert p.response(winner)==(200 if how=='ok' else 502)
                p.finish(dict(ok='ok',abort='Aborted',expiry='LoginTimeout')[how],writes=int(how=='ok'),exchanges=1,received='browser')
    for how in ('ctrl_c','ctrl_d','signal','interrupt','suspend','timeout','wrong_origin','wrong_state','denied'):
        with login('either',tty=True,expires_ms=250 if how=='timeout' else 4000) as p:
            port=p.ready(True)
            with p.connect() as spare:
                if how=='ctrl_c':p.submit(b'partial\x03')
                if how=='ctrl_d':p.submit(b'\x04')
                if how=='signal':p.proc.send_signal(signal.SIGTERM)
                if how=='interrupt':p.proc.send_signal(signal.SIGINT)
                if how=='suspend':p.proc.send_signal(signal.SIGTSTP)
                if how=='wrong_origin':p.submit(p.manual().replace(HOST,'example.invalid'))
                if how=='wrong_state':p.submit(p.manual().replace(p.nonce,'wrong'))
                if how=='denied':p.submit(f'{p.uri}?state={p.nonce}&error=denied\r')
                want={'timeout':'LoginTimeout','wrong_origin':'InvalidRedirect','wrong_state':'InvalidRedirect','denied':'AuthorizationDenied'}.get(how,'Aborted')
                p.finish(want);disconnected(spare);closed(port)
    with login('device',interval_ms=2000,given_ms=1000,expires_ms=30000,actions=['given','slow_down','complete']) as p:
        p.finish(writes=1,polls=[2000,4000,11000])
    with login('device',expires_ms=5000) as p:p.finish('LoginTimeout',polls=[])
    with login('device',live=True,wait_first=False,interval_ms=1000,actions=['pending','complete']) as p:
        assert p.line()==p.line()==b'poll'
        t0,t1=p.finish(writes=1)['polls'];assert t1-t0>=1000
    with login('device',live=True,wait_first=False,interval_ms=30000,expires_ms=60000,actions=['pending']) as p:
        assert p.line()==b'poll';start=time.monotonic();p.proc.terminate();row=p.finish('Aborted')
        assert len(row['polls'])==1 and time.monotonic()-start<1
    assert not list(work.iterdir()) and not (home/'.rho').exists()
    print('Login host: lazy and registered flows, private PTY, loopback races, reused port, denial, timeout, cancellation and device intervals passed')


if __name__=='__main__':
    with tempfile.TemporaryDirectory() as tmp:check(Path(sys.argv[1]).resolve(),Path(sys.argv[2]).resolve(),Path(tmp).resolve())
