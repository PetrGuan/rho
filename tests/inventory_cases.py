"""The inventory reads only user metadata; it never probes an endpoint or selects a model."""
import fcntl
import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess as sp
import time
from check_catalog import model,stamp
from contract import Server,pack,stream


STAMP=1797026730887


def save(path,value):
    path.write_text(pack(value));path.chmod(0o600)
    return path


def rows(response):
    return {(row['provider'],row['type'],row['id']):row for row in response['models']}


class InventoryCases:
    def inventory(self,*flags,problem=None):
        result=sp.run([self.app,'--mode','json','--list-models',*flags],cwd=self.wd,env=self.env,
                      input=b'never submitted',capture_output=True,timeout=5)
        self.assertEqual(result.returncode,int(problem is not None),result.stderr[:256])
        if problem:self.assertIn(problem.encode(),result.stderr)
        else:self.assertEqual(result.stderr,b'')
        self.assertNotIn(b'fixture-private',result.stdout+result.stderr)
        value=json.loads(result.stdout)
        self.assertEqual(len(rows(value)),len(value['models']))
        return value

    def test_inventory_builtin_is_typed_offline_and_does_not_open_a_session(self):
        self.env.update(OPENAI_API_KEY='fixture-private key',RADIUS_API_KEY='fixture-private-radius')
        items=self.inventory();models=rows(items)
        self.assertEqual(len(models),43)
        self.assertEqual([p['cache'] for p in items['providers']],['missing','missing'])
        self.assertEqual(models['openai','chat','gpt-6-luna']['api'],'openai-responses')
        self.assertEqual(models['openai','classifier','gpt-6-luna']['api'],'openai-decisions')
        self.assertFalse(any(m['adapter'] for m in models.values()))
        self.assertTrue(all('baseUrl' not in m and 'headers' not in m for m in models.values()))
        filtered=self.manage('--list-models','Classifier LUNA')
        self.assertEqual(len(filtered.splitlines()),2)
        for separator in ' \t\r\n\v\f':
            self.assertEqual(self.manage('--list-models','luna'+separator+'classifier'),filtered)
        self.assertIn('openai\tclassifier\tgpt-6-luna\topenai-decisions\tno\t',filtered)
        self.assertEqual(self.inventory('--provider','local')['models'],[])
        self.assertEqual(self.inventory('no-match')['models'],[])
        self.assertFalse((Path(self.env['HOME'])/'.rho').exists())
        self.assertFalse(list(self.wd.iterdir()))

    def test_inventory_overlay_age_is_distinct_from_check_time_and_empty(self):
        state=self.resource_home();file=state/'models-store.json'
        sample=model('openai',key='gpt-4.1',api='openai-completions');sample['name']='from cache'
        now=int(time.time()*1000)
        for modified,checked,expected in [(None,now,'superseded'),(STAMP,now,'superseded'),(STAMP-1,now,'superseded'),
                                          (STAMP+1,now,'fresh'),(STAMP+1,now-5*3600000,'stale'),
                                          (STAMP+1,now+3600000,'stale'),(STAMP+1,None,'stale')]:
            entry=dict(models=[sample],etag='fixture-private-etag')
            if modified is not None:entry['lastModified']=modified
            if checked is not None:entry['checkedAt']=checked
            save(file,dict(openai=entry));before=stamp(file)
            got=self.inventory('--provider','openai')
            self.assertEqual(got['providers'],[dict(provider='openai',cache=expected,cachedModels=1)])
            row=rows(got)['openai','chat','gpt-4.1']
            self.assertEqual((row['origin'],row['adapter']),('builtin',False) if expected=='superseded' else ('cache',True))
            self.assertEqual(stamp(file),before)
        save(file,dict(openai=dict(models=[],lastModified=STAMP+1,checkedAt=now)))
        got=self.inventory('--provider','openai');self.assertEqual(len(got['models']),43)
        self.assertEqual(got['providers'][0]['cachedModels'],0)

    def test_inventory_metadata_never_supplies_route_auth_or_model_to_prompt(self):
        state=self.resource_home();project=self.wd/'.rho';project.mkdir()
        with Server([stream([dict(content='ok')])]) as endpoint:
            cached=model('local',key='catalog-only',api='openai-completions')
            cached.update(baseUrl=endpoint.url,extra='fixture-private-unknown',compat=dict(extra='fixture-private-compat'))
            save(state/'models-store.json',dict(local=dict(models=[cached],source=endpoint.url)))
            save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id='declared')]))))
            save(project/'models.json',dict(providers=dict(local=dict(models=[dict(id='fixture-private-project')]))))
            save(state/'auth.json',dict(openai='fixture-private-credential'))
            before={p.name:stamp(p) for p in state.iterdir()}
            default=self.inventory('--approve','--provider','local')
            self.assertEqual(default['providers'][0]['cache'],'other_source')
            self.assertEqual([m['id'] for m in default['models']],['declared'])
            selected=self.inventory('--base-url',endpoint.url)
            self.assertEqual([m['id'] for m in selected['models']],['catalog-only','declared'])
            self.assertNotIn(endpoint.url,pack(selected))
            self.assertEqual(before,{p.name:stamp(p) for p in state.iterdir()})
            self.assertFalse(endpoint.requests)
            self.assertIn('loopback',self.manage('--model','declared','--no-session','-p','never',fail=True))
            self.assertFalse(endpoint.requests)
            self.assertEqual(self.manage('--no-session','--no-tools','--model','chosen','--base-url',endpoint.url,'-p','run'),'ok\n')
            self.assertEqual([r['model'] for r in endpoint.requests],['chosen'])

    def test_inventory_typed_upserts_override_last_and_never_fabricate_unknown_targets(self):
        state=self.resource_home();provider=dict(api='openai-completions',compat=dict(supportsStore=False,supportsStrictMode=True),models=[
            dict(id='p/q:low',name='词',compat=dict(supportsStrictMode=False)),
            dict(id='p/q:low',type='image',api='openrouter-images'),
            dict(id='p/q:low',type='classifier',api='openai-decisions')],
            modelOverrides={'p/q:low':dict(name='月',maxTokens=444,cost=dict(output=.5),compat=dict(supportsStore=True)),
                            'missing':dict(name='not-a-model')},
            classifierModelOverrides={'p/q:low':dict(contextWindow=123)},imageModelOverrides={'p/q:low':dict(output=['text','image'])})
        save(state/'models.json',dict(providers=dict(local=provider)))
        result=self.inventory('--provider','local');self.assertEqual(len(result['models']),3)
        chat,image,other=result['models'];self.assertEqual([r['type'] for r in (chat,image,other)],['chat','image','classifier'])
        self.assertEqual((chat['name'],chat['maxTokens'],chat['cost'],chat['adapter']),('月',444,dict(output=.5),True))
        self.assertEqual(chat['compat'],dict(supportsStore=True,supportsStrictMode=False))
        self.assertEqual(image['output'],['text','image']);self.assertNotIn('maxTokens',image)
        self.assertEqual(other['contextWindow'],123);self.assertFalse(other['adapter'] or image['adapter'])
        self.assertEqual([r['type'] for r in self.inventory('local 月')['models']],['chat'])

    def test_inventory_isolates_bad_providers_unsafe_metadata_and_bad_cache(self):
        state=self.resource_home();config=state/'models.json';cache=state/'models-store.json'
        for wrong in [dict(apiKey='!touch fixture-private-hook'),dict(headers=dict(Authorization='fixture-private-value')),
                      dict(models=[dict(id='a'),dict(id='a')]),dict(models=[dict(id='x',type='image',api='openai-completions')]),
                      dict(models=[dict(id='x',api='openai-decisions')]),dict(models=[dict(id='x',maxTokens=0)]),
                      dict(models=[dict(id='bad\x9b9')]),dict(models=[dict(id='bad\u202e')]),dict(models=[dict(id='\x1b[31m')]),
                      dict(modelOverrides={'absent':dict(api='openai-completions')})]:
            save(config,dict(providers=dict(local=wrong)))
            got=self.inventory(problem='InvalidModelConfig');self.assertEqual(len(got['models']),43)
            self.assertEqual(got['providers'][0]['problem'],'InvalidModelConfig')
        self.assertFalse((self.wd/'fixture-private-hook').exists())
        save(config,dict(providers=dict(unknown=dict(api='test'))))
        self.assertEqual(self.inventory(problem='unregistered')['unsupportedProviders'],1)
        self.assertEqual(self.inventory('--provider','openai')['unsupportedProviders'],1)
        config.unlink()
        save(cache,dict(openai=dict(models=[dict(id='broken')]),local=dict(models=[model('local')])))
        got=self.inventory(problem='InvalidModelCache');self.assertEqual(len(got['models']),44)
        self.assertEqual(got['providers'][1]['cache'],'invalid')
        self.assertEqual(len(self.inventory('--provider','local')['models']),1)
        cache.chmod(0o644)
        self.assertIn('UnsafeStateFile',self.manage('--provider','local','--list-models',fail=True))
        config.symlink_to(cache);self.assertIn('InvalidStateFile',self.manage('--list-models',fail=True))

    def test_inventory_cache_lock_and_file_failures_return_no_partial_list(self):
        state=self.resource_home();cache=save(state/'models-store.json',dict(local=dict(models=[])))
        fd=os.open(state,os.O_RDONLY)
        try:
            fcntl.flock(fd,fcntl.LOCK_EX)
            result=sp.run([self.app,'--provider','local','--list-models'],cwd=self.wd,env=self.env,capture_output=True,timeout=4)
            self.assertEqual((result.returncode,result.stdout,result.stderr),(1,b'',b'rho: StateBusy\n'))
        finally:os.close(fd)
        with cache.open('wb') as f:f.truncate(8*1024*1024+1)
        self.assertIn('LimitExceeded',self.manage('--list-models',fail=True))
        cache.write_text('{"local":{},"local":{}}')
        self.assertIn('DuplicateField',self.manage('--list-models',fail=True))

    def test_inventory_temporary_directory_move_cannot_drop_the_pinned_cache(self):
        state=self.resource_home();moved=state.parent/'saved'
        save(state/'models-store.json',dict(local=dict(models=[model('local')])))
        parent,child=socket.socketpair();env=dict(self.env,RHO_TEST_INVENTORY_FD=str(child.fileno()))
        with parent,child,sp.Popen([self.replay_app,'--provider','local','--list-models','--mode','json'],cwd=self.wd,env=env,
                                   pass_fds=(child.fileno(),),stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            child.close();parent.settimeout(4)
            try:
                self.assertEqual(parent.recv(1),b'!');state.rename(moved);parent.sendall(b'x')
                parent.recv(1);moved.rename(state);parent.close()
                stdout,stderr=p.communicate(timeout=5)
                self.assertEqual((p.returncode,stdout,stderr),(1,b'',b'rho: FileChanged\n'))
            finally:
                if p.poll() is None:p.kill()
                if moved.exists():moved.rename(state)

    def test_inventory_stalled_stdout_does_not_swallow_termination(self):
        state=self.resource_home()
        save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id=str(i),name='x'*3000) for i in range(512)]))))
        args=[self.app,'--list-models','--mode','json','--provider','local']
        expected=sp.check_output(args,cwd=self.wd,env=self.env,stdin=sp.DEVNULL,timeout=6)
        with sp.Popen(args,cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            try:
                self.assertTrue(select.select([p.stdout],[],[],4)[0]);time.sleep(.20)
                data,err=p.communicate(timeout=6)
                self.assertEqual((p.returncode,err),(0,b''));self.assertEqual(data,expected)
            finally:
                if p.poll() is None:p.kill()
        for mode,blocking in [('text',True),('json',True),('json',False)]:
            read,write=os.pipe()
            try:
                os.set_blocking(write,blocking)
                with sp.Popen([self.app,'--list-models','--mode',mode],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=write,stderr=write) as p:
                    try:
                        self.assertTrue(select.select([read],[],[],4)[0]);self.assertTrue(os.read(read,1))
                        time.sleep(.04)
                        self.assertEqual(os.get_blocking(write),blocking)
                        p.send_signal(signal.SIGTERM)
                        self.assertEqual(p.wait(timeout=2),143)
                        self.assertEqual(os.get_blocking(write),blocking)
                    finally:
                        if p.poll() is None:p.kill()
            finally:os.close(read);os.close(write)

    def test_inventory_inherited_deadline_survives_blocked_listing(self):
        state=self.resource_home()
        save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id=str(i),name='x'*3000) for i in range(512)]))))
        with sp.Popen([self.app,'--list-models','--mode','json'],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,
                      stdout=sp.PIPE,stderr=sp.PIPE,preexec_fn=lambda:signal.alarm(1)) as p:
            try:
                self.assertTrue(select.select([p.stdout],[],[],3)[0]);self.assertTrue(os.read(p.stdout.fileno(),1))
                self.assertEqual(p.wait(timeout=3),142)
            finally:
                if p.poll() is None:p.kill()

    def test_inventory_busy_cache_and_full_stderr_terminate_without_stdout(self):
        state=self.resource_home();save(state/'models-store.json',dict(local=dict(models=[])))
        fd=os.open(state,os.O_RDONLY);read,write=os.pipe()
        try:
            fcntl.flock(fd,fcntl.LOCK_EX);os.set_blocking(write,False)
            try:
                while True:os.write(write,b'!'*4096)
            except BlockingIOError:pass
            os.set_blocking(write,True)
            gone=self.wd/'removed';gone.mkdir()
            for args in [[],['--thinking','typo'],['--thinking','medium'],['--unknown'],None]:
                cwd=gone if args is None else self.wd
                remove=(lambda:os.rmdir(gone)) if args is None else None
                with sp.Popen([self.app,'--list-models',*(args or [])],cwd=cwd,preexec_fn=remove,env=self.env,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=write) as p:
                    try:
                        self.assertEqual(p.wait(timeout=4),1)
                        self.assertEqual(p.stdout.read(),b'');self.assertTrue(os.get_blocking(write))
                    finally:
                        if p.poll() is None:p.kill()
        finally:os.close(fd);os.close(read);os.close(write)

    def test_inventory_shared_pipe_does_not_change_a_peer_or_block_on_its_exit(self):
        state=self.resource_home()
        save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id=str(i),name='x'*3000) for i in range(512)]))))
        read,write=os.pipe()
        def spawn():
            return sp.Popen([self.app,'--list-models','--mode','json'],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=write,stderr=sp.PIPE)
        try:
            with spawn() as a,spawn() as b:
                try:
                    self.assertTrue(select.select([read],[],[],4)[0])
                    time.sleep(.08)
                    self.assertTrue(os.get_blocking(write))
                    a.send_signal(signal.SIGTERM);self.assertEqual(a.wait(2),143)
                    self.assertTrue(os.get_blocking(write));self.assertTrue(os.read(read,65536))
                    self.assertEqual(b.wait(7),1)
                    self.assertIn(b'output incomplete',b.stderr.read())
                    self.assertTrue(os.get_blocking(write))
                finally:
                    for p in (a,b):
                        if p.poll() is None:p.kill()
        finally:os.close(read);os.close(write)

    def test_inventory_limits_do_not_partially_publish_a_provider_or_a_json_frame(self):
        state=self.resource_home();path=state/'models.json'
        provider=dict(models=[dict(id=f'm{i}') for i in range(1024)])
        save(path,dict(providers=dict(local=provider)))
        self.assertEqual(len(self.inventory('--provider','local')['models']),1024)
        provider['models'].append(dict(id='too-many'))
        save(path,dict(providers=dict(local=provider)))
        self.assertEqual(self.inventory('--provider','local',problem='InvalidModelConfig')['models'],[])
        provider['models']=[dict(id=f'{i:04d}'+('x'*4092)) for i in range(1024)]
        save(path,dict(providers=dict(local=provider)))
        self.assertIn('LimitExceeded',self.manage('--list-models','--provider','local','--mode','json',fail=True))
        self.assertEqual(len(self.inventory('0000','--provider','local')['models']),1)

    def test_inventory_refuses_a_mixed_snapshot_after_a_cache_lock_wait(self):
        state=self.resource_home();defs=save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id='old')]))))
        cache=save(state/'models-store.json',dict(local=dict(models=[])))
        for path in (defs,cache):
            parent,child=socket.socketpair();fd=os.open(state,os.O_RDONLY)
            try:
                fcntl.flock(fd,fcntl.LOCK_EX)
                env=dict(self.env,RHO_TEST_STORE_WAIT_FD=str(child.fileno()))
                with parent,child,sp.Popen([self.replay_app,'--list-models','--mode','json'],cwd=self.wd,env=env,pass_fds=(child.fileno(),),
                                           stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                    child.close();parent.settimeout(4)
                    try:
                        self.assertEqual(parent.recv(1),b'!')
                        save(state/'next',json.loads(path.read_bytes())).replace(path)
                        fcntl.flock(fd,fcntl.LOCK_UN);parent.close()
                        stdout,stderr=p.communicate(timeout=5)
                        self.assertEqual((p.returncode,stdout),(1,b''));self.assertIn(b'FileChanged',stderr)
                    finally:
                        if p.poll() is None:p.kill()
            finally:os.close(fd)

    def test_inventory_management_mode_cannot_start_other_actions(self):
        for flags in [('--mode','rpc'),('--list-sessions',),('--model','x'),('--list-models',),('--set-settings','{}'),
                      ('--thinking','typo'),('--thinking','medium'),
                      ('--allow-effects','write'),('-p','not-sent'),('@secret',),('x','y')]:
            self.assertIn('InvalidManagementOptions',self.manage('--list-models',*flags,fail=True))
        self.assertIn('InvalidModelFilter',self.manage('--list-models','x'*129,fail=True))
        self.assertFalse((Path(self.env['HOME'])/'.rho').exists())
