"""Explicit local export from synthetic private logs; never execute embedded content."""
import fcntl
from html.parser import HTMLParser
import json
from pathlib import Path
import resource
import signal
import socket
import subprocess as sp
import time
from compaction_cases import answer
from context_cases import message,edit
from contract import CASES,Server,pack,stream
from fork_cases import ask
from rpc_cases import Client
from session_cases import file_rows


class Viewer(HTMLParser):
    def __init__(self,doc):
        super().__init__();self.depth=0;self.ids=[];self.in_code=False;self.csp=False
        self.feed(doc);self.close();assert self.depth==0 and self.csp
    def handle_starttag(self,tag,attrs):
        assert tag in {'html','meta','head','style','title','body','h1','p','code','details','summary','pre'},(tag,attrs)
        if tag=='meta':
            fields=dict(attrs)
            if fields.get('http-equiv')=='Content-Security-Policy':
                assert "default-src 'none'" in fields['content'] and "base-uri 'none'" in fields['content']
                self.csp=True
        elif tag=='details':
            self.depth+=1;assert self.depth==1 and attrs in ([],[('open',None)])
        elif tag!='html':assert not attrs
        if tag=='code' and self.depth:self.in_code=True;self.ids.append('')
    def handle_endtag(self,tag):
        if tag=='details':self.depth-=1
        if tag=='code':self.in_code=False
    def handle_data(self,data):
        if self.in_code:self.ids[-1]+=data


class ExportCases:
    def test_export_exact_raw_branch_and_optional_presentation_do_not_rewrite_source(self):
        agent=self.user_home();rows=[message('root',None,'user','question'),answer('other','root','unselected'),
                answer('keep','root','original'),edit('edit','keep','keep','new text'),
                dict(type='custom',id='extra',parentId='edit',customType='fixture',data=dict(integer=2**64+5))]
        log=self.context_log(rows);log.chmod(0o400);before=log.read_bytes()
        (agent/'settings.json').write_text('{')  # Offline export must not start the runtime.
        for name,flags in [('copy.jsonl',[]),('view.jsonl',['--export-presentation'])]:
            out=Path(self.manage('--session',str(log),'--export',name,*flags).strip());raw=out.read_bytes()
            self.assertEqual(out,agent/'exports'/name);self.assertTrue(raw.endswith(b'\n') and not raw.endswith(b'\n\n'))
            self.assertEqual(out.stat().st_mode&0o777,0o600);self.assertEqual(out.parent.stat().st_mode&0o777,0o700)
            header,*body=file_rows(out);self.assertEqual(header['id'],'context');self.assertEqual(header['cwd'],str(self.wd));self.assertEqual(header['version'],3)
            self.assertNotIn('unselected',raw.decode());self.assertNotIn('parentSession',header)
            if flags:
                last=body.pop();self.assertEqual(last['type'],'custom');self.assertEqual(last['customType'],'rho.presentation')
                self.assertEqual((last['parentId'],last['timestamp']),('extra',header['timestamp']));self.assertNotIn(last['id'],[r['id'] for r in rows])
                self.assertEqual(last['data'],dict(viewer='rho',entryCount=4,messageCount=2))
            self.assertEqual(body,[rows[0],*rows[2:]]);self.assertEqual(log.read_bytes(),before)
        self.assertIn('ExactSessionRequired',self.manage('--session','cont','--export','bad.html',fail=True))
        self.assertFalse((agent/'exports/bad.html').exists())

    def test_export_memory_tool_arguments_round_trip_through_import_and_model_request(self):
        self.user_home();pretty=' \t{\r\n "path":"absent"\n}\n';compact=' { "path": "file" } '
        calls=[dict(index=i,id='id'+str(i),function=dict(name='read',arguments=raw)) for i,raw in enumerate([pretty,compact])]
        with self.rpc('--no-session',script=dict(responses=[stream([dict(tool_calls=calls)],'tool_calls'),CASES['read'][1]])) as c:
            ask(c,'first');path=Path(c.call('rho_export_jsonl')['path']);raw=c.call('get_entries')
            self.assertEqual(file_rows(path)[1:],raw['entries'])
        key=self.manage('--import-session',str(path)).strip();run,requests,_=self.saved('--session',key)
        self.assertEqual((run.returncode,len(requests)),(0,1))
        old=next(m for m in requests[0]['messages'] if 'tool_calls' in m)
        self.assertEqual([x['function']['arguments'] for x in old['tool_calls']],[pretty,compact])
        self.assertEqual(next(row for row in raw['entries'] if 'argumentText' in row)['argumentText'],[pretty,compact])

    def test_export_html_keeps_large_and_noncanonical_argument_numbers(self):
        self.user_home();digits='9007199254740993.0';value='{"path":"absent","values":['+digits+',23e-1,-0.0]}'
        call=dict(index=0,id='id',function=dict(name='read',arguments=value))
        with self.rpc('--no-session',script=dict(responses=[stream([dict(tool_calls=[call])],'tool_calls'),CASES['read'][1]])) as c:
            ask(c,'first');path=Path(c.call('export_html')['path']);doc=path.read_text()
            # The tool error can also quote the original spelling; inspect the call itself.
            line,=[line for line in doc.splitlines() if '[call] read ' in line]
            self.assertIn(digits+',23e-1,-0.0',line)

    def test_export_memory_remains_available_after_failed_resource_refresh(self):
        self.user_home()
        with self.rpc('--no-session',script=dict(responses=[CASES['read'][1]])) as c:
            ask(c,'save this');before=c.call('get_entries');self.manage('--set-settings',pack(dict(defaultModel='different')))
            self.assertEqual(c.call('rho_reload',ok=False),'RestartRequired')
            self.assertEqual(file_rows(Path(c.call('rho_export_jsonl')['path']))[1:],before['entries'])
            self.assertIn('save this',Path(c.call('export_html')['path']).read_text())
            self.assertEqual(c.call('prompt',message='still blocked',ok=False),'ResourceReloadRequired')
            self.assertTrue(c.call('get_state')['resourceReloadRequired'])
        self.assertEqual(len([r for r in c.trace if r['type']=='request']),1);self.assertFalse(self.logs())

    def test_export_inert_html_text_ids_controls_and_image_placeholder(self):
        opaque='user "x" <node> & 月';special='中文 🌙 </pre> <script>plain</script> &amp; [label](custom:example)'
        controls='\x1b]8;;https://example.invalid\x07text\x1b]8;;\x07\x9b\u202e'
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=')
        call=dict(type='toolCall',id='id',name='tool "x"',arguments=dict(note=special))
        rows=[message(opaque,None,'user',[dict(type='text',text=special+controls),image]),
              message('a',opaque,'assistant',[call],provider='local',model='m',stopReason='toolUse'),
              message('r','a','toolResult','<b>fallback</b>',toolCallId='id',toolName=call['name'],isError=True),
              answer('z','r','answer')]
        log=self.context_log(rows)
        for name in ('valid','untrusted-attributes'):
            if name!='valid':
                rows[0]['message']['content'][1]=dict(type='image',mimeType='private-mime"',data='private-attribute"')
                log.write_text('\n'.join(map(pack,[file_rows(log)[0],*rows]))+'\n')
            before=log.read_bytes();out=Path(self.manage('--session','context','--export',name+'.html').strip())
            doc=out.read_text();self.assertEqual(Viewer(doc).ids,[r['id'] for r in rows]);self.assertEqual(log.read_bytes(),before)
            self.assertIn('中文 🌙 &lt;/pre&gt; &lt;script&gt;plain&lt;/script&gt;',doc)
            self.assertIn('&lt;b&gt;fallback&lt;/b&gt;',doc);self.assertIn('[image omitted]',doc);self.assertIn('[call] tool &quot;x&quot;',doc)
            for bad in ('\x1b','\x07','\x9b','\u202e','private-mime','private-attribute',image['data']):self.assertNotIn(bad,doc)

    def test_export_rpc_uses_the_live_leaf_without_selecting_the_physical_tail(self):
        rows=[message('u',None,'user','hello'),answer('selected','u','visible side'),answer('tail','u','private sibling')]
        log=self.context_log(rows);before=log.read_bytes()
        with Server([]) as peer,self.rpc('--session','context','--model','m','--base-url',peer.url) as c:
            c.call('rho_navigate_tree',entryId='selected');raw=c.call('get_entries');shown=c.call('get_messages')
            self.assertEqual(raw['leafId'],'selected');self.assertIn('another process',self.manage('--session','context','--export','busy.html',fail=True))
            html=Path(c.call('export_html')['path']);self.assertEqual(html.suffix,'.html');self.assertEqual(Viewer(html.read_text()).ids,['u','selected'])
            self.assertNotIn('private sibling',html.read_text())
            exported=Path(c.call('rho_export_jsonl',outputPath='live.jsonl',presentation=True)['path'])
            self.assertEqual(file_rows(exported)[1:-1],rows[:2]);self.assertEqual(file_rows(exported)[-1]['parentId'],'selected')
            self.assertEqual(c.call('get_entries'),raw);self.assertEqual(c.call('get_messages'),shown)
            self.assertEqual(c.call('export_html',outputPath=html.name,ok=False),'PathAlreadyExists')
            self.assertEqual(c.call('export_html',outputPath='bad.jsonl',ok=False),'InvalidExportFormat')
            self.assertEqual(c.call('rho_export_jsonl',presentation='yes',ok=False),'InvalidExportFormat')
            c.call('steer',message='waiting');self.assertEqual(c.call('export_html',ok=False),'Busy');c.call('clear_queue')
            self.assertFalse(peer.requests)
        self.assertEqual(log.read_bytes(),before);self.assertEqual(self.manage('--import-session',str(exported)),'context-1\n')

    def test_export_memory_keeps_checkpoint_and_inherited_ids_without_a_session_file(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        with self.rpc('--no-session',script=dict(responses=[CASES['read'][1]]*4)) as c:
            self.assertEqual(c.call('export_html',ok=False),'NothingToExport')
            ask(c,'first');ask(c,'second');c.call('compact');c.call('clone')
            before=c.call('get_entries');state=c.call('get_state');self.assertNotIn('sessionFile',state)
            path=Path(c.call('rho_export_jsonl')['path']);header,*exported=file_rows(path)
            self.assertEqual(header['id'],state['sessionId']);self.assertEqual(exported,before['entries'])
            self.assertEqual(exported[-1]['type'],'compaction');self.assertEqual(c.call('get_entries'),before)
            view=Path(c.call('export_html')['path']);self.assertEqual(Viewer(view.read_text()).ids,[r['id'] for r in exported])
        self.assertFalse(self.logs());self.assertEqual(len([r for r in c.trace if r['type']=='request']),4)

    def test_export_only_new_private_files_no_alias_or_hidden_destination(self):
        agent=self.user_home();log=self.context_log([message('r',None,'user','private')]);before=log.read_bytes();root=agent/'exports'
        for bad in ('../file.html','file.md','.secret.jsonl','nested/file.html','/tmp/test.html','bad\nname.html','a'*129+'.html'):
            self.manage('--session','context','--export',bad,fail=True)
        for bad in (['-c'],['--no-session'],['--session','context','--mode','rpc'],['--session','context','--allow-effects','write'],
                    ['--session','context','--export-presentation'],['--session','context','--context-edit','r']):
            self.manage(*bad,'--export','x.html',fail=True)
        self.assertFalse(root.exists());root.symlink_to(self.wd,target_is_directory=True)
        self.manage('--session','context','--export','away.html',fail=True);self.assertFalse((self.wd/'away.html').exists())
        root.unlink();root.mkdir();root.chmod(0o755);self.manage('--session','context','--export','open.html',fail=True)
        root.chmod(0o700);alias=root/'target.html';alias.symlink_to(log)
        self.manage('--session','context','--export',alias.name,fail=True);self.assertTrue(alias.is_symlink())
        self.assertEqual(list(root.iterdir()),[alias]);self.assertEqual(log.read_bytes(),before)
        self.env['PI_CODING_AGENT_DIR']=str(root);self.manage('--session','context','--export','pi.html',fail=True)
        self.assertEqual(list(root.iterdir()),[alias]);self.assertEqual(log.read_bytes(),before)

    def test_export_reply_must_fit_before_creating_the_copy(self):
        agent=self.user_home()/('x'*210)/('y'*210)/('z'*100)
        with self.rpc('--agent-dir',str(agent),'--no-session',script=dict(responses=[CASES['read'][1]])) as c:
            ask(c,'message');key='q'*((8<<20)-500)
            self.assertEqual(c.call('export_html',id=key,outputPath='unexpected.html',ok=False),'LimitExceeded')
            self.assertFalse(agent.exists());self.assertNotIn('isExporting',c.call('get_state'))
            self.assertEqual(c.call('export_html',outputPath='ok.html')['path'],str(agent/'exports/ok.html'))
        self.assertFalse((agent/'exports/unexpected.html').exists())

    def test_export_parallel_shared_readers_and_exclusive_new_files(self):
        agent=self.user_home();log=self.context_log([message('r',None,'user','private' * 10000)]);before=log.read_bytes()
        def launch(name):
            return sp.Popen([self.app,'--session','context','--export',name],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE)
        with log.open('rb') as lock:
            fcntl.flock(lock,fcntl.LOCK_SH|fcntl.LOCK_NB)
            for name in ('other.jsonl','same.html'):
                with launch('first.html' if name=='other.jsonl' else name) as a,launch(name) as b:
                    results=[(p.communicate(timeout=8),p.returncode) for p in (a,b)]
                    self.assertEqual(sorted(code for _,code in results),[0,0 if name=='other.jsonl' else 1])
                    for (out,err),code in results:
                        if code:self.assertFalse(out);self.assertTrue(err)
                        else:self.assertFalse(err);self.assertTrue(Path(out.decode().strip()).is_file())
        root=agent/'exports';self.assertEqual({p.name for p in root.iterdir()},{'first.html','other.jsonl','same.html'})
        self.assertEqual((root/'first.html').read_bytes(),(root/'same.html').read_bytes());self.assertEqual(log.read_bytes(),before)

    def test_export_short_write_bad_tail_and_cancellation_leave_no_partial_copy(self):
        agent=self.user_home();log=self.context_log([message('r',None,'user','old')]);before=log.read_bytes()
        def restrict():
            signal.signal(signal.SIGXFSZ,signal.SIG_IGN);resource.setrlimit(resource.RLIMIT_FSIZE,(64,64))
        p=sp.run([self.app,'--session','context','--export','short.html'],cwd=self.wd,env=self.env,stdin=sp.DEVNULL,capture_output=True,preexec_fn=restrict,timeout=5)
        self.assertEqual((p.returncode,p.stdout),(1,b''));self.assertIn(b'WriteFailed',p.stderr)
        root=agent/'exports';self.assertFalse(list(root.iterdir()));self.assertEqual(before,log.read_bytes())
        self.script.write_text(pack(dict(responses=[])));parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session','context'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_EXPORT_FD=str(child.fileno())),pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            parent.settimeout(4);c=Client(proc)
            try:
                key=c.send('export_html',outputPath='no.html');self.assertEqual(parent.recv(1),b'!')
                start=time.monotonic();state=c.call('get_state');self.assertLess(time.monotonic()-start,2)
                self.assertTrue(state['isExporting']);self.assertFalse(state['isStreaming'])
                self.assertEqual(c.call('new_session',ok=False),'Busy');stop=c.send('abort')
                self.assertTrue(c.call('get_state')['isExporting']);parent.sendall(b'!')
                self.assertEqual(c.until('response',key)['error'],'Aborted');self.assertTrue(c.until('response',stop)['success'])
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()
        self.assertFalse(list(root.iterdir()));self.assertEqual(log.read_bytes(),before)
        log.write_bytes(before+b'{');self.assertIn('damaged',self.manage('--session','context','--export','bad.jsonl',fail=True))
        self.assertEqual(log.read_bytes(),before+b'{');self.assertFalse(list(root.iterdir()))

    def test_export_twenty_thousand_deep_chain_has_no_nested_disclosure_stack(self):
        self.saved('--session-id','deep');log,=self.logs();header=log.read_bytes().split(b'\n')[0]
        depth=20000
        with log.open('wb') as f:
            f.write(header+b'\n')
            for i in range(depth):f.write((pack(message(str(i),str(i-1) if i else None,'user','月'))+'\n').encode())
        result=sp.run([self.app,'--session','deep','--export','deep.html'],env=self.env,cwd=self.wd,stdin=sp.DEVNULL,capture_output=True,timeout=35)
        self.assertEqual((result.returncode,result.stderr),(0,b''));doc=Path(result.stdout.decode().strip()).read_text()
        self.assertEqual(Viewer(doc).ids,[str(i) for i in range(depth)]);self.assertEqual(doc.count('月'),depth)
