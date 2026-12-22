"""Isolated HTTP and TLS peers. Only the uninstalled probe can send a fake key to loopback."""
import contextlib
import http.server
import json
import os
import select
from pathlib import Path
import ssl
import subprocess as sp
import threading
import time

from contract import CASES, batch, pack, stream
from session_cases import file_rows

FAKE='fixture-bearer-123'
STORED='synthetic-stored-openai-key'


class Exchange(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'

    def log_message(self,*args):
        pass

    def do_POST(self):
        self.exchange(True)

    def do_GET(self):
        self.exchange(False)

    def exchange(self,post):
        server=self.server
        try:
            assert self.path==server.expected_path and self.command==server.expected_method
            self.payload=self.rfile.read(int(self.headers['Content-Length'])) if post else b''
            server.requests.append(json.loads(self.payload) if post else self.path)
            server.auth.append(self.headers.get_all('Authorization',[]))
            server.entered.set()
            server.respond(self,len(server.requests)-1)
        except (BrokenPipeError,ConnectionResetError,ssl.SSLEOFError):
            pass  # An intentional early close on cancellation / rejected status.
        except BaseException as error:
            server.errors.append(error)
        finally:
            self.close_connection=True

    def headers_for(self,code=200,size=None,location=None):
        self.send_response(code)
        self.send_header('Content-Type','text/event-stream')
        if location: self.send_header('Location',location)
        if size is not None: self.send_header('Content-Length',str(size))
        self.send_header('Connection','close')
        self.end_headers()

    def reply(self,body,code=200,location=None):
        data=body.encode()
        self.headers_for(code,len(data),location)
        self.wfile.write(data)


@contextlib.contextmanager
def endpoint(respond,cert=None,*,path='/v1/chat/completions',method='POST'):
    server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Exchange)
    server.expected_path=path
    server.expected_method=method
    server.daemon_threads=False
    server.respond=respond
    server.requests=[]
    server.auth=[]
    server.errors=[]
    server.entered=threading.Event()
    server.release=threading.Event()
    if cert:
        ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(*cert)
        server.socket=ctx.wrap_socket(server.socket,server_side=True)
    server.url=('https' if cert else 'http')+f'://127.0.0.1:{server.server_port}/v1'
    thread=threading.Thread(target=server.serve_forever,args=(.01,),daemon=True)
    thread.start()
    try:
        yield server
    finally:
        server.release.set()
        server.shutdown()
        thread.join(4)
        server.server_close()
        assert not thread.is_alive()
        if server.errors: raise server.errors[0]


class TransportCases:
    def cert(self,ip='127.0.0.1'):
        root=Path(self.env['HOME'])
        ca,key,conf=root/'peer.pem',root/'peer.key',root/'test.cnf'
        conf.write_text('[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=local\n[dn]\nCN='+ip+
                        '\n[local]\nsubjectAltName=IP:'+ip+'\nbasicConstraints=critical,CA:TRUE\nkeyUsage=digitalSignature,keyEncipherment,keyCertSign\nextendedKeyUsage=serverAuth\n')
        sp.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes','-sha256','-days','1',
                '-keyout',key,'-out',ca,'-config',conf],env=self.env,cwd=self.wd,stdin=sp.DEVNULL,
                capture_output=True,check=True,timeout=15)
        return ca,key

    def transport(self,*args,probe=False,env=None,stdin=b''):
        if probe and not self.tls_probe: self.skipTest('run zig build test for the isolated TLS probe')
        exe=self.tls_probe if probe else self.app
        p=sp.run([exe,*args],cwd=self.wd,input=stdin,env=env or self.env,capture_output=True,timeout=8)
        self.assertNotIn(FAKE.encode(),p.stdout+p.stderr)
        for log in self.logs(): self.assertNotIn(FAKE.encode(),log.read_bytes())
        return p

    def test_transport_explicit_routes_only_and_missing_key_does_not_start_or_save(self):
        binary=self.app.read_bytes()
        self.assertNotIn(b'RHO_TEST_TLS_',binary)
        self.assertIn(b'https://api.openai.com/v1/chat/completions',binary)
        for args in (['--model','openai/'],['--provider','other','--model','x'],
                     ['--model','openai/mock','--base-url','http://127.0.0.1:1/v1'],
                     ['--model','x','--base-url','https://other.invalid/v1'],
                     ['--request-timeout-ms','0'],['--header-timeout-ms','-1'],['--idle-timeout-ms','3600001']):
            self.manage(*args,'--mode','rpc',fail=True)
        with self.rpc('--model','openai/mock') as c:
            self.assertEqual(c.call('get_state')['model']['provider'],'openai')
            self.assertEqual(c.call('prompt',message='no key',ok=False),'MissingOpenAIKey')
            self.assertFalse(c.call('get_state')['isStreaming'])
            self.assertEqual(c.call('get_messages')['messages'],[])
        self.assertFalse(self.logs())
        self.assertFalse(any(e['type']=='agent_start' for e in c.seen))
        with endpoint(lambda peer,i:peer.reply(stream([dict(content='local')]))) as srv:
            env=dict(self.env,OPENAI_API_KEY=FAKE,OPENAI_BASE_URL='http://127.0.0.1:9/v1',https_proxy='http://127.0.0.1:9')
            p=self.transport('--base-url',srv.url,'--model','local/org/model','-p','local',env=env)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b'local\n',b''))
            self.assertEqual(srv.auth,[[]])
            self.assertEqual(srv.requests[0]['model'],'org/model')

    def test_transport_project_and_history_cannot_select_a_remote_origin(self):
        self.manage('--set-settings',pack(dict(defaultModel='m',defaultProvider='local')))
        self.manage('--approve','--set-project-settings',pack(dict(defaultProvider='openai')),fail=True)
        local=self.wd/'.rho'
        local.mkdir(exist_ok=True)
        (local/'settings.json').write_text(pack(dict(defaultModel='openai/project',defaultProvider='openai',defaultThinkingLevel='high')))
        with self.rpc('--approve') as c:
            m=c.call('get_state')['model']
            self.assertEqual((m['id'],m['provider']),('openai/project','local'))
        self.saved('--session-id','private','--model','m')
        self.manage('--set-settings',pack(dict(defaultProvider='openai',defaultModel='selected',defaultThinkingLevel='low')))
        with self.rpc('--approve') as c:
            state=c.call('get_state')
            self.assertEqual((state['model']['id'],state['model']['provider'],state['thinkingLevel']),('selected','openai','low'))
            self.assertEqual(c.call('switch_session',sessionPath='private',ok=False),'ExplicitModelRequired')
            self.assertEqual(c.call('get_state'),state)
        self.assertIn('explicitly choose',self.manage('--session','private','--mode','rpc',fail=True))
        with self.rpc('--model','m','--session','private') as c:
            self.assertEqual(c.call('get_state')['model']['provider'],'local')

    def test_transport_legacy_local_model_shorthand_needs_explicit_route(self):
        with endpoint(lambda p,i:p.reply(stream([dict(content='local')]))) as srv:
            self.manage('--set-settings',pack(dict(localBaseUrl=srv.url,defaultModel='openai/model')))
            self.assertIn('--provider local',self.manage('--model','openai/model','--mode','rpc',fail=True))
            self.assertIn('--provider local',self.manage('--no-session','--no-approve','--model','openai/model','--mode','rpc',directory=self.env['HOME'],fail=True))
            self.assertEqual(self.manage('--no-session','--no-approve','--provider','openai','--model','model','--mode','rpc',directory=self.env['HOME']),'')
            with self.rpc('--provider','openai','--model','model') as c:
                self.assertEqual(c.call('get_state')['model']['provider'],'openai')
            self.assertFalse(srv.requests)
            self.assertEqual(self.manage('--provider','local','--model','openai/model','-p','inspect'),'local\n')
            self.assertEqual(srv.requests[0]['model'],'openai/model')
            self.assertEqual(srv.auth,[[]])

    def test_transport_cross_provider_restore_does_not_import_thinking_or_cloud_model(self):
        self.saved('--session-id','prior','--model','local/source','--thinking','high')
        self.manage('--set-settings',pack(dict(defaultProvider='openai',defaultModel='cloud',defaultThinkingLevel='low')))
        self.manage('--approve','--set-project-settings',pack(dict(defaultModel='project-local',defaultThinkingLevel='max')))
        with self.rpc('--approve','--model','openai/chat','--session','prior') as c:
            self.assertEqual(c.call('get_state')['thinkingLevel'],'low')
            c.call('new_session')
            c.call('switch_session',sessionPath='prior')
            self.assertEqual(c.call('get_state')['thinkingLevel'],'low')
        with endpoint(lambda p,i:p.reply(stream([dict(content='ok')]))) as srv:
            self.assertEqual(self.manage('--approve','--base-url',srv.url,'-p','inspect'),'ok\n')
            self.assertEqual(srv.requests[0]['model'],'project-local')
            self.assertEqual(srv.requests[0]['reasoning_effort'],'max')
            self.manage('--no-approve','--base-url',srv.url,'-p','no model',fail=True)
            self.assertEqual(len(srv.requests),1)

    def test_transport_tls_authenticated_stream_tool_roundtrip_and_cert_rejection(self):
        cert=self.cert();agent=self.manage('--version').strip().replace(' ','/')
        (self.wd/'example.txt').write_text('sample-123\n')
        def reply(peer,i):
            self.assertEqual(peer.headers.get_all('User-Agent'),[agent])
            peer.reply(CASES['read'][i])
        with endpoint(reply,cert) as srv:
            env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]),
                     OPENAI_BASE_URL='http://127.0.0.1:9/v1',HTTPS_PROXY='http://127.0.0.1:9')
            p=self.transport('--base-url',srv.url,'--model','local/test','--no-session','-p','untrusted',env=env)
            self.assertEqual(p.returncode,1,p.stderr)
            self.assertIn(b'CertificateVerificationFailed',p.stderr)
            self.assertEqual(srv.requests,[])
            p=self.transport('--model','openai/mock','--session-id','tls','-p','inspect',probe=True,env=env)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,'done:月\n'.encode(),b''))
            self.assertEqual(srv.auth,[['Bearer '+FAKE]]*2)
            self.assertEqual([r['model'] for r in srv.requests],['mock','mock'])
            self.assertNotIn(FAKE,pack(srv.requests))
            self.assertIn('provider: openai',srv.requests[0]['messages'][0]['content'])
            self.assertEqual(srv.requests[1]['messages'][-1],dict(role='tool',content='sample-123\n',tool_call_id='read-id'))
            log,=self.logs()
            self.assertEqual(file_rows(log)[1]['provider'],'openai')
            self.assertIn('explicitly choose',self.manage('--session','tls','--mode','rpc',fail=True))
            self.manage('--set-settings',pack(dict(defaultProvider='openai',defaultModel='mock')))
            with self.rpc('--session','tls') as c:
                self.assertEqual(c.call('get_state')['model']['id'],'mock')
        wrong=self.cert('127.0.0.2')
        with endpoint(lambda peer,i:peer.reply('unexpected'),wrong) as srv:
            env.update(RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_CA=str(wrong[0]))
            p=self.transport('--model','openai/mock','--no-session','-p','name check',probe=True,env=env)
            self.assertEqual(p.returncode,1)
            self.assertIn(b'CertificateVerificationFailed',p.stderr)
            self.assertEqual(srv.requests,[])

    def test_transport_tls_stored_key_precedence_and_account_binding_across_tool_continuations(self):
        from inventory_cases import save
        cert=self.cert();state=self.resource_home();path=state/'auth.json'
        (self.wd/'example.txt').write_text('sample-123\n')
        self.assertNotIn(STORED.encode(),self.app.read_bytes())
        for change in ('none','logout','replace','command','corrupt'):
            save(path,dict(openai=dict(type='api_key',key=STORED)))
            def respond(peer,i):
                if i==0 and change!='none':
                    if change=='logout':path.unlink()
                    elif change=='corrupt':path.write_text('{'+STORED)
                    else:save(path,dict(openai=dict(type='api_key',key='!touch executed' if change=='command' else STORED+'-replacement')))
                peer.reply(CASES['read'][i])
            with endpoint(respond,cert) as srv:
                env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]))
                p=self.transport('--provider','openai','--model','mock','--mode','json','-p','inspect',probe=True,env=env)
                self.assertEqual((p.returncode,p.stderr),(0,b''));self.assertNotIn(STORED.encode(),p.stdout+p.stderr)
                self.assertNotIn(STORED,pack(srv.requests));self.assertNotIn(FAKE,pack(srv.requests))
                self.assertEqual(len(srv.requests),2 if change=='none' else 1)
                self.assertTrue(all(headers==['Bearer '+STORED] for headers in srv.auth))
                answer=[e['message'] for e in map(json.loads,p.stdout.splitlines()) if e['type']=='message_end'][-1]
                if change=='none':self.assertEqual(answer['stopReason'],'stop')
                else:
                    err={'command':'UnsupportedCredentialSource','corrupt':'InvalidCredentialStore'}.get(change,'CredentialChanged')
                    self.assertEqual((answer['stopReason'],answer['errorMessage']),('error',err))
                    self.assertFalse(answer.get('requestOutcomeUnknown'))
        self.assertFalse((self.wd/'executed').exists())
        for file in self.logs():self.assertNotIn(STORED.encode(),file.read_bytes())

    def test_transport_tls_logout_blocks_retry_and_second_summary_request(self):
        from inventory_cases import save
        from retry_cases import reject
        from rpc_cases import Client
        if not self.tls_probe:self.skipTest('run zig build test for the isolated TLS probe')
        cert=self.cert();state=self.resource_home();path=state/'auth.json'
        save(state/'settings.json',dict(retry=dict(enabled=True,baseDelayMs=1),compaction=dict(enabled=False,keepRecentTokens=1)))
        for retry in (True,False):
            save(path,dict(openai=dict(type='api_key',key=STORED)))
            def respond(peer,i):
                if i==(0 if retry else 2):path.unlink()
                if retry:reject(peer)
                else:peer.reply(stream([dict(content='synthetic text')]))
            with endpoint(respond,cert) as srv:
                env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]))
                with sp.Popen([self.tls_probe,'--mode','rpc','--model','openai/mock','--no-session'],cwd=self.wd,
                              env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                    c=Client(p)
                    try:
                        c.call('prompt',message='first question');c.until('agent_settled')
                        if retry:
                            end,=[e for e in c.seen if e['type']=='auto_retry_end']
                            self.assertEqual((end['success'],end['finalError']),(False,'CredentialChanged'))
                        else:
                            c.call('prompt',message='second question');c.until('agent_settled');before=c.call('get_entries')
                            self.assertEqual(c.call('compact',ok=False),'CredentialChanged')
                            self.assertEqual(c.call('get_entries'),before)
                        c.finish();self.assertFalse(p.stderr.read());self.assertEqual(len(srv.requests),1 if retry else 3)
                        self.assertTrue(all(headers==['Bearer '+STORED] for headers in srv.auth))
                        for key in (STORED,FAKE):self.assertNotIn(key,pack(c.seen)+pack(srv.requests))
                    finally:
                        if p.poll() is None:p.kill()
                        c.reader.join(4)

    def test_transport_unusable_stored_credentials_block_fallback_and_never_affect_local(self):
        from inventory_cases import save
        cert=self.cert();state=self.resource_home();path=state/'auth.json'
        with endpoint(lambda p,i:p.reply('unexpected'),cert) as srv:
            env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]))
            for item in (dict(type='api_key',key='!touch never'),dict(type='api_key',key='$RHO_TEST_TLS_KEY'),
                         dict(type='oauth',access=STORED,refresh=STORED,expires=0),dict(type='api_key',key='space '+STORED),
                         dict(type='api_key',key='different-fixture')):
                save(path,dict(openai=item))
                p=self.transport('--model','openai/mock','-p','inspect',probe=True,env=env)
                self.assertEqual((p.returncode,p.stdout),(1,b''));self.assertNotIn(STORED.encode(),p.stderr)
            save(path,dict(openai=dict(type='api_key',key=STORED)));path.chmod(0o644)
            p=self.transport('--model','openai/mock','-p','inspect',probe=True,env=env)
            self.assertEqual(p.returncode,1);self.assertIn(b'UnsafeStateFile',p.stderr)
            path.chmod(0o600);path.write_text('{'+STORED)
            p=self.transport('--model','openai/mock','-p','inspect',probe=True,env=env)
            self.assertEqual(p.returncode,1);self.assertIn(b'InvalidCredentialStore',p.stderr)
            self.assertFalse(srv.requests or self.logs() or (self.wd/'never').exists())
        with endpoint(lambda p,i:p.reply(stream([dict(content='local')]))) as srv:
            p=self.transport('--no-session','--model','local/openai/mock','--base-url',srv.url,'-p','inspect',env=dict(self.env,OPENAI_API_KEY=FAKE))
            self.assertEqual((p.returncode,p.stdout,srv.auth),(0,b'local\n',[[]]))

    def test_transport_rpc_missing_marker_cannot_clear_an_already_observed_review(self):
        import fcntl,socket
        from inventory_cases import save
        from rpc_cases import Client
        if not self.tls_probe:self.skipTest('run zig build test for the isolated TLS probe')
        cert=self.cert();default=self.resource_home();state=Path(self.env['HOME'])/'private'
        state.mkdir(mode=0o700);marker=state/'.auth-openai.lock';save(state/'auth.json',{})
        for timing in ('before','in_place','new','disappears','replaced','inaccessible'):
            with self.subTest(timing=timing),endpoint(lambda p,i:p.reply(stream([dict(content='unexpected')])),cert) as srv:
                marker.unlink(missing_ok=True)
                if timing!='new':
                    marker.write_bytes(b'' if timing=='in_place' else b'\0');marker.chmod(0o600)
                lookup=timing in ('disappears','replaced','inaccessible')
                parent,child=socket.socketpair()
                env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]))
                env['RHO_TEST_MARKER_FD' if lookup else 'RHO_TEST_STORE_WAIT_FD']=str(child.fileno())
                with parent,child,sp.Popen([self.tls_probe,'--mode','rpc','--model','openai/mock','--agent-dir',state],cwd=self.wd,env=env,
                        pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                    c=Client(p);child.close();parent.settimeout(4)
                    try:
                        if timing=='before':self.assertEqual(c.call('prompt',message='first',ok=False),'RotationNeedsReview')
                        else:
                            lock=os.open(state,os.O_RDONLY)
                            try:
                                if not lookup:fcntl.flock(lock,fcntl.LOCK_EX)
                                key=c.send('prompt',message='first');self.assertEqual(parent.recv(1),b'!')
                                if timing=='inaccessible':default.chmod(0)
                                elif lookup:
                                    marker.unlink()
                                    if timing=='replaced':marker.touch(mode=0o600)
                                else:marker.write_bytes(b'\0');marker.chmod(0o600)
                            finally:os.close(lock);parent.close()
                            row=c.until('response',key);default.chmod(0o700)
                        marker.unlink(missing_ok=True)
                        self.assertEqual(c.call('prompt',message='second',ok=False),'RotationNeedsReview')
                        if timing!='before':self.assertEqual((row['success'],row.get('error')),(False,'RotationNeedsReview'))
                        self.assertEqual(c.call('get_messages')['messages'],[]);c.finish()
                        self.assertFalse(srv.requests or list(state.glob('sessions/*/*.jsonl')) or p.stderr.read())
                    finally:
                        default.chmod(0o700)
                        if p.poll() is None:p.kill()
                        c.reader.join(4)

    def test_transport_rpc_cancels_a_locked_stored_key_before_sending_or_logging(self):
        import fcntl,socket
        from inventory_cases import save
        from rpc_cases import Client
        if not self.tls_probe:self.skipTest('run zig build test for the isolated TLS probe')
        cert=self.cert();state=self.resource_home();save(state/'auth.json',dict(openai=dict(type='api_key',key=STORED)))
        lock=os.open(state,os.O_RDONLY);parent,child=socket.socketpair()
        try:
            fcntl.flock(lock,fcntl.LOCK_EX)
            with parent,child,endpoint(lambda p,i:p.reply('unexpected'),cert) as srv:
                env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]),RHO_TEST_STORE_WAIT_FD=str(child.fileno()))
                with sp.Popen([self.tls_probe,'--mode','rpc','--model','openai/mock'],cwd=self.wd,env=env,pass_fds=(child.fileno(),),
                              stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                    child.close();parent.settimeout(4);c=Client(p)
                    try:
                        key=c.send('prompt',message='inspect');self.assertEqual(parent.recv(1),b'!');parent.close()
                        self.assertTrue(c.call('get_state')['isPreflighting']);c.call('abort')
                        row,=[r for r in c.seen if r.get('id')==key];self.assertEqual(row['error'],'Aborted')
                        self.assertEqual(c.call('get_messages')['messages'],[]);c.finish();self.assertFalse(p.stderr.read())
                        self.assertNotIn(STORED,pack(c.seen));self.assertFalse(srv.requests or self.logs())
                    finally:
                        if p.poll() is None:p.kill()
        finally:os.close(lock)

    def test_transport_tls_refuses_redirect_and_error_body_without_forwarding_or_retry(self):
        cert=self.cert()
        with endpoint(lambda peer,i:peer.reply('unexpected')) as sink:
            for status,reason in [(303,'RedirectRejected'),(307,'RedirectRejected'),(401,'AuthorizationRejected'),(429,'RateLimited'),(503,'HttpServerError')]:
                with endpoint(lambda peer,i: peer.reply(FAKE+' '+batch(('bash',dict(command='touch never'))),status,sink.url),cert) as srv:
                    env=dict(self.env,RHO_TEST_TLS_BASE=srv.url,RHO_TEST_TLS_KEY=FAKE,RHO_TEST_TLS_CA=str(cert[0]))
                    p=self.transport('--model','openai/mock','--allow-effects','shell','--mode','json','-p','inspect',probe=True,env=env)
                    self.assertEqual((p.returncode,p.stderr),(0,b''))
                    events=list(map(json.loads,p.stdout.splitlines()))
                    self.assertEqual(events[-3]['message']['errorMessage'],reason)
                    self.assertEqual(events[-3]['message'].get('requestOutcomeUnknown',False),status in (303,307,503))
                    self.assertEqual(sum(e['type']=='agent_settled' for e in events),1)
                    self.assertEqual(srv.auth,[['Bearer '+FAKE]])
                    self.assertFalse((self.wd/'never').exists())
            self.assertFalse(sink.requests)
        for key in ('', 'bad\nheader', 'x'*4097):
            p=self.transport('--model','openai/mock','-p','reject',probe=True,env=dict(self.env,RHO_TEST_TLS_KEY=key))
            self.assertEqual(p.returncode,1)
            self.assertNotIn(b'header',p.stderr)

    def test_transport_headers_idle_and_total_deadlines_have_one_safe_terminal(self):
        for flag,reason in [('header','HttpHeadersTimeout'),('idle','HttpIdleTimeout'),('request','HttpTimeout')]:
            def stall(peer,i):
                if flag!='header':
                    peer.headers_for()
                    peer.wfile.write(b': initial\n\n')
                if flag=='request':
                    while not peer.server.release.wait(.03): peer.wfile.write(b': alive\n\n')
                else: peer.server.release.wait(4)
            with endpoint(stall) as srv:
                start=time.monotonic()
                p=self.transport('--model','m','--base-url',srv.url,'--mode','json',f'--{flag}-timeout-ms','250','-p','wait')
                self.assertLess(time.monotonic()-start,3)
                events=list(map(json.loads,p.stdout.splitlines()))
                self.assertEqual(events[-3]['message']['errorMessage'],reason)
                self.assertTrue(events[-3]['message']['requestOutcomeUnknown'])
                self.assertEqual(sum(e['type']=='agent_settled' for e in events),1)
                self.assertEqual(len(srv.requests),1)

    def test_transport_first_delta_precedes_eof_and_new_session_cannot_receive_old_callbacks(self):
        def respond(peer,i):
            if i==0:
                peer.headers_for()
                b=stream([dict(content='首片')],None).encode()
                for byte in b: peer.wfile.write(bytes([byte]))
                peer.server.release.wait(6)
                peer.wfile.write(stream([dict(content='old-late')]).encode())
            else: peer.reply(stream([dict(content='new')]))
        with endpoint(respond) as srv, self.rpc('--base-url',srv.url,'--model','m','--no-session') as c:
            c.call('prompt',message='first')
            while True:
                delta=c.until('message_update')['assistantMessageEvent']
                if delta['type']=='text_delta': break
            self.assertEqual(delta['delta'],'首片')
            self.assertFalse(srv.release.is_set())
            start=time.monotonic()
            self.assertEqual(c.call('new_session'),dict(cancelled=False))
            self.assertLess(time.monotonic()-start,2)
            self.assertTrue(c.seen[-2]['aborted'])
            at=len(c.seen)
            srv.release.set()
            c.call('prompt',message='next')
            c.until('agent_settled')
            self.assertEqual(c.call('get_last_assistant_text'),{'text':'new'})
            self.assertNotIn('old-late',pack(c.seen[at:]))
            self.assertNotIn('首片',pack(srv.requests[1]))

    def test_transport_broken_output_reports_post_without_replaying(self):
        def respond(peer,i):
            peer.headers_for()
            peer.wfile.write(stream([dict(content='first')],None).encode())
            peer.server.release.wait(4)
            peer.wfile.write(stream([dict(content='next')]).encode())
        for mode in ('json','rpc'):
            with endpoint(respond) as srv, sp.Popen([self.app,'--no-session','--model','m','--base-url',srv.url,'--mode',mode,
                    *(['-p','send'] if mode=='json' else [])],env=self.env,cwd=self.wd,stdin=sp.PIPE if mode=='rpc' else sp.DEVNULL,
                    stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                try:
                    if mode=='rpc':
                        proc.stdin.write(b'{"type":"prompt","message":"send"}\n')
                        proc.stdin.flush()
                    seen=b''
                    while b'"type":"text_delta"' not in seen:
                        self.assertTrue(select.select([proc.stdout],[],[],4)[0])
                        part=os.read(proc.stdout.fileno(),8192)
                        self.assertTrue(part)
                        seen+=part
                    proc.stdout.close()
                    srv.release.set()
                    self.assertEqual(proc.wait(5),1)
                    err=proc.stderr.read()
                    self.assertIn(b'WriteFailed',err)
                    self.assertIn(b'Check before retrying',err)
                    self.assertEqual(len(srv.requests),1)
                finally:
                    if proc.poll() is None: proc.kill()

    def test_transport_slow_pipe_preserves_live_sse_order_and_full_output(self):
        pieces=[str(i)+':'+('月'*50) for i in range(800)]
        data=stream([dict(content=text) for text in pieces])
        with endpoint(lambda peer,i:peer.reply(data)) as srv, sp.Popen([self.app,'--no-session','--model','m','--base-url',srv.url,
                  '--mode','json','-p','stream'],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            try:
                self.assertTrue(srv.entered.wait(4))
                time.sleep(.05)
                buf=bytearray()
                while True:
                    self.assertTrue(select.select([proc.stdout],[],[],5)[0])
                    part=os.read(proc.stdout.fileno(),2048)
                    if not part: break
                    buf.extend(part)
                    time.sleep(.0003)
                self.assertEqual((proc.wait(4),proc.stderr.read()),(0,b''))
                events=list(map(json.loads,buf.splitlines()))
                self.assertEqual([e['assistantMessageEvent']['delta'] for e in events if e.get('assistantMessageEvent',{}).get('type')=='text_delta'],pieces)
                self.assertEqual(events[-3]['message']['content'][0]['text'],''.join(pieces))
                self.assertEqual(len(srv.requests),1)
            finally:
                if proc.poll() is None: proc.kill()

    def test_transport_no_implicit_retry_of_a_large_post(self):
        with endpoint(lambda peer,i:peer.reply(FAKE,417)) as srv:
            p=self.transport('--model','m','--base-url',srv.url,'--no-session','-p',stdin=b'x'*(2*1024*1024))
            self.assertEqual((p.returncode,p.stdout),(1,b''))
            self.assertIn(b'HttpStatus',p.stderr)
            self.assertEqual(len(srv.requests),1)

    def test_transport_truncated_http_body_cannot_launch_a_complete_looking_tool(self):
        def reply(peer,i):
            data=batch(('bash',dict(command='touch never'))).encode()
            peer.headers_for(size=len(data)+4)
            peer.wfile.write(data)
        with endpoint(reply) as srv:
            p=self.transport('--model','m','--base-url',srv.url,'--allow-effects','shell','-p','inspect')
            self.assertEqual((p.returncode,p.stdout),(1,b''))
            self.assertIn(b'HttpTransport',p.stderr)
            self.assertIn(b'Check before retrying',p.stderr)
            log,=self.logs()
            self.assertTrue(file_rows(log)[-1]['message']['requestOutcomeUnknown'])
            with self.rpc('--session',log.stem) as c:
                self.assertTrue(c.call('get_messages')['messages'][-1]['requestOutcomeUnknown'])
            self.assertFalse((self.wd/'never').exists())
            self.assertEqual(len(srv.requests),1)
