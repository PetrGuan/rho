"""Explicit typed mirror refresh; all connections use a disposable loopback server."""
import json
from pathlib import Path
import signal
import subprocess as sp
import time
from check_catalog import model,stamp,short_write
from contract import pack
from inventory_cases import save
from transport_cases import endpoint,FAKE


PATH='/v1/models?types=chat%2Cimage%2Cclassifier'
DATE='Sun, 06 Nov 1994 08:49:37 GMT'


def mirror(respond,cert=None):return endpoint(respond,cert,path=PATH,method='GET')


def item(key='example',kind='chat'):
    row=model('local',kind,key,dict(chat='openai-completions',image='openrouter-images',classifier='openai-decisions')[kind])
    del row['baseUrl'],row['provider']
    return row


def reply(peer,rows=None,status=200,tag=None,date=None,extra=0):
    body=b'' if rows is None else pack(rows).encode()
    peer.send_response(status);peer.send_header('Content-Type','application/json')
    if tag is not None:peer.send_header('ETag',tag)
    if date is not None:peer.send_header('Last-Modified',date)
    peer.send_header('Content-Length',str(len(body)+extra));peer.end_headers()
    if body:peer.wfile.write(body)


class CatalogRefreshCases:
    def refresh(self,url,*args,err=None,**opts):
        p=sp.run([self.app,'--refresh-models','--base-url',url,*args],cwd=self.wd,env=self.env,
                 input=b'never a prompt',capture_output=True,timeout=8,**opts)
        self.assertEqual((p.returncode,p.stdout),(int(err is not None),b''),p.stderr[:256])
        if err:self.assertIn(err.encode(),p.stderr)
        else:self.assertEqual(p.stderr,b'')
        self.assertNotIn(FAKE.encode(),p.stderr)

    def test_catalog_refresh_only_explicit_one_shot_no_credentials_or_redirects(self):
        def ok(peer,i):
            self.assertEqual(peer.headers.get('User-Agent'),'rho/0.1.0-dev')
            self.assertEqual(peer.headers.get('Accept'),'application/json')
            for key in ('Authorization','Cookie','Proxy-Authorization','Content-Length','Transfer-Encoding','If-None-Match'):
                self.assertNotIn(key,peer.headers)
            reply(peer,[item()])
        with mirror(ok) as sink,mirror(lambda p,i:p.reply(FAKE,307,sink.url)) as redirect:
            self.env.update(OPENAI_API_KEY=FAKE,HTTP_PROXY=sink.url,http_proxy=sink.url,ALL_PROXY=sink.url)
            home=Path(self.env['HOME']);(home/'.netrc').write_text('machine 127.0.0.1 login fixture password '+FAKE+'\n')
            state=home/'.rho/agent';cache=state/'models-store.json'
            for args in [(),('--base-url',sink.url,'-p','test'),('--base-url',sink.url,'--mode','rpc'),
                         ('--base-url',sink.url,'--provider','openai'),('--base-url',sink.url,'--allow-effects','write'),
                         ('--base-url',sink.url,'--agent-dir','')]:
                self.assertIn('InvalidCatalogCommand',self.manage('--refresh-models',*args,fail=True))
            for url in ('https://example.invalid/v1',sink.url+'?key='+FAKE,sink.url+'/../other',sink.url.replace('127.0.0.1','127.0.0.1.example')):
                self.manage('--refresh-models','--base-url',url,fail=True)
            self.refresh(redirect.url,err='RedirectRejected')
            self.assertFalse(cache.exists());self.assertFalse(sink.requests)
            self.assertEqual(redirect.requests,[PATH])
            self.assertEqual(self.inventory('--base-url',sink.url)['models'],[])
            self.assertFalse(sink.requests)
            self.refresh(sink.url);self.assertEqual(sink.requests,[PATH]);self.assertEqual(sink.auth,[[]])
            self.assertEqual(cache.stat().st_mode&0o777,0o600)
            self.assertNotIn(FAKE,cache.read_text());self.assertFalse(self.logs())

    def test_catalog_refresh_source_bound_validation_and_offline_restore(self):
        state=self.resource_home();path=state/'models-store.json';epoch=[]
        def serve(peer,i):
            self.assertEqual(peer.headers.get_all('If-None-Match',[]),[] if i==0 else ['W/"v1"'])
            if i==0:reply(peer,dict(models=[item(kind=kind) for kind in ('chat','image','classifier')]),tag='W/"v1"',date=DATE)
            elif i==1:reply(peer,status=304)
            else:reply(peer,[item('old')],date='Sun, 06 Nov 1994 08:49:36 GMT')
        def other(peer,i):
            self.assertNotIn('If-None-Match',peer.headers)
            if i==1:reply(peer,[],tag='"empty"')
            else:reply(peer,status=304)
        with mirror(serve) as a,mirror(other) as b:
            for _ in range(2):
                self.refresh(a.url);value=json.loads(path.read_bytes())['local'];epoch.append(value.pop('checkedAt'))
                self.assertEqual(value['lastModified'],784111777000);self.assertEqual(value['etag'],'W/"v1"')
                if len(epoch)==1:first=value
                else:self.assertEqual(first,value)
            self.assertGreaterEqual(epoch[1],epoch[0]);prior=stamp(path)
            result=self.inventory('--base-url',a.url);self.assertEqual(result['providers'][0]['cache'],'fresh')
            self.assertEqual([m['type'] for m in result['models']],['chat','image','classifier'])
            self.assertEqual(self.inventory('--base-url',b.url)['providers'][0]['cache'],'other_source')
            self.refresh(b.url,err='UnexpectedNotModified');self.refresh(a.url,err='StaleCatalogDate')
            self.assertEqual(stamp(path),prior)
            self.refresh(b.url);prior=stamp(path);self.refresh(b.url,err='UnexpectedNotModified')
            self.assertEqual(stamp(path),prior);self.assertEqual(len(b.requests),3)
            self.assertEqual(self.inventory('--base-url',b.url)['providers'][0]['cachedModels'],0)
            self.assertEqual(len(a.requests),3)

    def test_catalog_refresh_304_compares_the_returned_opaque_tag_weakly(self):
        state=self.resource_home();file=state/'models-store.json'
        def serve(peer,i):
            if i==0:reply(peer,[item()],tag='W/"v1"');return
            self.assertEqual(peer.headers.get('If-None-Match'),'W/"v1"')
            reply(peer,status=304,tag=['','"v1"','"v2"','W/"V1"'][i])
        with mirror(serve) as srv:
            self.refresh(srv.url);self.refresh(srv.url);prior=stamp(file)
            for _ in range(2):
                self.refresh(srv.url,err='CatalogTagMismatch');self.assertEqual(stamp(file),prior)
            self.assertEqual(srv.requests,[PATH]*4)

    def test_catalog_refresh_does_not_revalidate_an_unusable_cache_projection(self):
        state=self.resource_home();file=state/'models-store.json'
        tags=[]
        def serve(peer,i):
            tags.append(peer.headers.get('If-None-Match'));reply(peer,[item('corrected')])
        with mirror(serve) as srv:
            bad=dict(item(),name='invalid\x9b',provider='local',baseUrl=srv.url)
            save(file,dict(local=dict(source=srv.url,checkedAt=int(time.time()*1000),lastModified=0,models=[bad],etag='"bad"')))
            self.assertEqual(self.inventory('--base-url',srv.url,problem='InvalidModelCache')['models'],[])
            self.refresh(srv.url)
            self.assertEqual(tags,[None])
            self.assertEqual([row['id'] for row in self.inventory('--base-url',srv.url)['models']],['corrected'])

    def test_catalog_refresh_bad_responses_do_not_replace_the_stored_entry(self):
        cases=[(dict(rows=dict(data=[dict(id='m')])), 'MissingModelMetadata'),
               (dict(rows=dict(models=[],error=FAKE)),'InvalidCatalogResponse'),
               (dict(rows=[dict(item(),baseUrl='https://example.invalid')]),'CatalogSourceMismatch'),
               (dict(rows=[dict(item(),provider='openai')]),'CatalogSourceMismatch'),
               (dict(rows=[dict(item(),headers={'Authorization':FAKE})]),'UnknownModelField'),
               (dict(rows=[dict(item(kind='image'),compat=dict(supportsStore=True))]),'InvalidCompat'),
               (dict(rows=[dict(item(),compat=dict(apiKey=FAKE))]),'UnknownCompatField'),
               (dict(rows=[dict(item(),cost=dict(input=0,output=1,cacheRead=0,cacheWrite=0,body=FAKE))]),'UnknownCostField'),
               (dict(rows=[item(),item()]),'DuplicateModel'),
               (dict(rows=[dict(item(),name='bad\x9bcontrol')]),'InvalidRemoteCatalog'),
               (dict(rows=[item()],tag='not quoted'),'InvalidCatalogTag'),
               (dict(rows=[item()],date='bad'),'InvalidCatalogDate'),
               (dict(rows=[item()],extra=5),'HttpTransport'),
               (dict(rows=[item()],status=206),'InvalidCatalogResponse'),
               (dict(rows=FAKE,status=401),'AuthorizationRejected'),
               (dict(rows=FAKE,status=429),'RateLimited'),
               (dict(rows=FAKE,status=503),'HttpServerError'),
               (dict(rows=[item(str(i)) for i in range(1025)]),'InvalidModelList')]
        state=self.resource_home();path=state/'models-store.json'
        def serve(peer,i):
            if not i:reply(peer,[item()]);return
            reply(peer,**cases[i-1][0])
        with mirror(serve) as srv:
            self.refresh(srv.url);prior=stamp(path)
            for _,reason in cases:
                self.refresh(srv.url,err=reason);self.assertEqual(stamp(path),prior)
            self.assertEqual(len(srv.requests),1+len(cases))
        with mirror(lambda p,i:reply(p,[item('new')])) as srv:
            self.refresh(srv.url,err='WriteFailed',preexec_fn=short_write)
            self.assertEqual(stamp(path),prior);self.assertEqual(list(state.iterdir()),[path])

    def test_catalog_refresh_waiting_process_does_not_revert_a_faster_publication(self):
        state=self.resource_home();path=state/'models-store.json'
        def serve(peer,i):
            if i==0:self.assertTrue(peer.server.release.wait(3))
            reply(peer,[item('old' if i==0 else 'new')])
        with mirror(serve) as srv,sp.Popen([self.app,'--refresh-models','--base-url',srv.url],cwd=self.wd,env=self.env,
                                           stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as slow:
            try:
                self.assertTrue(srv.entered.wait(2));self.refresh(srv.url);prior=stamp(path)
                srv.release.set();out,err=slow.communicate(timeout=6)
                self.assertEqual((slow.returncode,out,err),(1,b'',b'rho: CatalogChanged\n'));self.assertEqual(stamp(path),prior)
                self.assertEqual(json.loads(path.read_bytes())['local']['models'][0]['id'],'new')
                self.assertEqual(srv.requests,[PATH,PATH])
            finally:
                srv.release.set()
                if slow.poll() is None:slow.kill()

    def test_catalog_refresh_keeps_unrelated_changes_and_rejects_a_replaced_root(self):
        state=self.resource_home();path=state/'models-store.json'
        for replace in (False,True):
            with mirror(lambda peer,i:(peer.server.release.wait(3),reply(peer,[item()]))) as srv,sp.Popen(
                    [self.app,'--refresh-models','--base-url',srv.url],cwd=self.wd,env=self.env,
                    stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                try:
                    self.assertTrue(srv.entered.wait(2))
                    if replace:
                        state.rename(state.parent/'prior');state.mkdir(mode=0o700)
                        path.write_bytes((state.parent/'prior'/path.name).read_bytes());path.chmod(0o600)
                    else:save(path,dict(openai=dict(models=[],checkedAt=55)))
                    before=stamp(path);srv.release.set();out,err=p.communicate(timeout=6)
                    if replace:
                        self.assertEqual((p.returncode,out,err),(1,b'',b'rho: CatalogChanged\n'))
                        self.assertEqual(stamp(path),before)
                    else:
                        self.assertEqual((p.returncode,out,err),(0,b'',b''))
                        self.assertEqual(json.loads(path.read_bytes())['openai'],dict(models=[],checkedAt=55))
                finally:
                    srv.release.set()
                    if p.poll() is None:p.kill()

    def test_catalog_refresh_cancellation_storage_errors_and_untrusted_tls(self):
        state=self.resource_home();file=save(state/'models-store.json',dict(local=dict(models=[])))
        prior=stamp(file)
        with mirror(lambda peer,i:reply(peer,[item()]),self.cert()) as srv:
            self.refresh(srv.url,err='CertificateVerificationFailed');self.assertFalse(srv.requests)
        def stall(peer,i):peer.server.release.wait(4);reply(peer,[item()])
        with mirror(stall) as srv,sp.Popen([self.app,'--refresh-models','--base-url',srv.url],cwd=self.wd,env=self.env,
                                           stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            try:
                self.assertTrue(srv.entered.wait(3));start=time.monotonic();p.send_signal(signal.SIGTERM)
                self.assertEqual(p.wait(2),143);self.assertLess(time.monotonic()-start,1.5)
                self.assertEqual(stamp(file),prior)
            finally:
                srv.release.set()
                if p.poll() is None:p.kill()
        with mirror(lambda p,i:reply(p,[item()])) as srv:
            file.chmod(0o644);self.refresh(srv.url,err='UnsafeStateFile');self.assertFalse(srv.requests)
            file.chmod(0o600);file.write_bytes(b'{"local":1}')
            self.refresh(srv.url,err='MissingModels');self.assertFalse(srv.requests)
            self.assertEqual(file.read_bytes(),b'{"local":1}')
