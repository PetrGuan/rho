"""Exercise on-disk state using only private, disposable HOME and project directories."""
import base64
import fcntl
import json
import os
from pathlib import Path
import resource
import select
import signal
import struct
import subprocess
import zlib

from contract import CASES, Server, batch, pack, sha256, stream


def file_rows(file):
    return [json.loads(line) for line in file.read_bytes().split(b'\n') if line.strip()]


class SessionCases:
    def logs(self):
        return sorted((Path(self.env['HOME'])/'.rho/agent/sessions').glob('*/*.jsonl'))

    def saved(self, *flags, response='done', prompt='hello'):
        return self.replay([stream([dict(content=response)])], [*flags,'-p',prompt])

    def test_jsonl_lazy_first_user_exclusive_creation_and_memory_mode(self):
        self.manage('--session-id','empty','--mode','rpc','--model','m','--thinking','high','--system-prompt','hello','--name','custom')
        self.assertFalse((Path(self.env['HOME'])/'.rho').exists())
        self.saved('--no-session')
        self.assertEqual(self.logs(),[])
        self.manage('--session','bad','--no-session',fail=True)
        self.manage('--session-id','../escape','--mode','rpc',fail=True)
        with Server(['']) as peer, subprocess.Popen([self.app,'--base-url',peer.url,'--model','m','--session-id','first','-p','问'],
                stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=self.wd,env=self.env) as proc:
            try:
                self.assertTrue(peer.entered.wait(4))
                log, = self.logs()
                self.assertEqual(log.stat().st_mode & 0o777,0o600)
                self.assertEqual(log.parent.stat().st_mode & 0o777,0o700)
                rows=file_rows(log)
                self.assertEqual((rows[0]['type'],rows[0]['id'],rows[0]['version'],rows[0]['cwd']),('session','first',3,str(self.wd)))
                self.assertEqual([r['type'] for r in rows[1:]],['model_change','thinking_level_change','message','message'])
                self.assertEqual(rows[1]['modelId'],'m')
                self.assertEqual([r['message']['role'] for r in rows[3:]],['system','user'])
                self.assertEqual(rows[-1]['message']['content'][0]['text'],'问')
                before=log.read_bytes()
                self.assertIn('another process',self.manage('--session','first','--mode','rpc',fail=True))
                self.assertEqual(before,log.read_bytes())
                proc.terminate()
                proc.communicate(timeout=4)
                self.assertEqual(proc.returncode,143)
            finally:
                if proc.poll() is None: proc.kill()
        after=log.read_bytes()
        self.assertTrue(after.startswith(before))
        self.assertEqual(file_rows(log)[-1]['message']['stopReason'],'aborted')
        self.assertIn('SessionAlreadyExists',self.manage('--session-id','first','--mode','rpc',fail=True))
        with Server([]) as peer:
            self.assertIn('SessionAlreadyExists',self.manage('--session-id','first','--model','m','--base-url',peer.url,'-p','hello',fail=True))
            self.assertEqual(peer.requests,[])
        self.assertEqual(log.read_bytes(),after)

    def test_jsonl_resume_id_prefix_path_and_recent_do_not_replay_tool_calls(self):
        command = ('bash', dict(command='echo once >> executions'))
        p, requests, _ = self.replay([batch(command),CASES['read'][1]], ['--allow-effects','shell','--model','prior','--thinking','high','--session-id','test-1','--mode','json','-p','first'])
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(json.loads(p.stdout.splitlines()[0])['id'],'test-1')
        log, = self.logs()
        self.assertEqual(log.name,'test-1.jsonl')
        for flags in [('--session','test-'),('--session',str(log)),('-c',)]:
            before=log.read_bytes()
            p, req, events=self.saved(*flags,prompt='again')
            self.assertEqual((p.returncode,len(req)),(0,1),p.stderr)
            self.assertEqual(req[0]['model'],'prior')
            self.assertEqual(req[0]['reasoning_effort'],'high')
            self.assertEqual([item['function']['name'] for item in req[0]['tools']],['read'])
            history=req[0]['messages']
            self.assertEqual(history[1]['content'][0]['text'],'first')
            self.assertEqual([m['tool_call_id'] for m in history if m['role']=='tool'],['op-0'])
            self.assertFalse(any(e['type']=='tool_execution_start' for e in events))
            self.assertEqual((self.wd/'executions').read_bytes(),b'once\n')
            self.assertTrue(log.read_bytes().startswith(before))
            items=file_rows(log)[1:]
            self.assertIsNone(items[0]['parentId'])
            self.assertEqual([m['parentId'] for m in items[1:]],[m['id'] for m in items[:-1]])
            self.assertEqual(len(set(m['id'] for m in items)),len(items))
        self.saved('--session-id','test-2')
        self.assertIn('AmbiguousSessionId',self.manage('--session','test','--mode','rpc',fail=True))
        self.assertEqual(set(self.manage('--list-sessions').splitlines()), {'test-1','test-2'})
        other=self.wd/'other'
        other.mkdir()
        self.assertEqual(self.manage('--list-sessions',directory=other),'')
        self.manage('--session',str(log),'--mode','rpc',directory=other,fail=True)
        self.assertEqual(self.logs()[0],log)

    def test_jsonl_explicit_open_header_scan_boundary_bad_records_and_separators(self):
        self.saved('--session-id','bounds')
        log, = self.logs()
        rows=file_rows(log)
        rows[0]['padding']='a'*(1024*1024)
        rows[-2]['message']['content'][0]['text']='中'*(400000)
        big=('\nnot-json\n'+'\n'.join(map(pack,rows))).encode()
        log.write_bytes(big)
        self.assertEqual(self.manage('--list-sessions'),'')
        p, req, _=self.saved('--session',str(log),prompt='after')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(req[0]['messages'][1]['content'][0]['text'],rows[-2]['message']['content'][0]['text'])
        self.assertIn(b'ignored malformed',p.stderr)
        self.assertTrue(log.read_bytes().startswith(big+b'\n{"type":"message"'))
        broken=log.read_bytes()+b'{"type":"message"'
        log.write_bytes(broken)
        p,_,_=self.saved('--session',str(log))
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertTrue(log.read_bytes().startswith(broken+b'\n{"type":"message"'))
        for invalid in (b'{}',b'not json',b'{"type":"session","id":1}',b'{"other":1}\n'+pack(rows[0]).encode()):
            log.write_bytes(invalid)
            self.manage('--session',str(log),'--mode','rpc',fail=True)
            self.assertEqual(log.read_bytes(),invalid)

    def test_jsonl_rejects_unknown_versions_invalid_graphs_and_unfinished_tools(self):
        self.saved('--session-id','test')
        log, = self.logs()
        header,_,_,system,user,assistant=file_rows(log)
        system['parentId']=None
        pending=dict(assistant,message=dict(assistant['message'],stopReason='toolUse',content=[dict(type='toolCall',id='q',name='bash',arguments={'command':'touch never'})]))
        for bad,code in [([dict(header,version=4)],'UnsupportedSessionVersion'),([header,system,system],'DuplicateEntryId'),
                         ([header,user],'MissingOrForwardParent'),([header,dict(system,parentId=system['id'])],'CyclicParent'),
                         ([header,dict(system,type='future')],'UnsupportedSessionEntry'),([header,system,user,pending],'unfinished tool')]:
            original='\n'.join(map(pack,bad)).encode()
            log.write_bytes(original)
            err=self.manage('--session',str(log),'--mode','rpc','--allow-effects','shell',fail=True)
            self.assertIn(code,err)
            self.assertIn('line ',err)
            self.assertEqual(log.read_bytes(),original)
            self.assertFalse((self.wd/'never').exists())

    def test_jsonl_continue_skips_verified_bad_graph_only(self):
        self.saved('--session-id','previous',prompt='previous')
        self.saved('--session-id','later',prompt='later')
        log=next(p for p in self.logs() if p.name=='later.jsonl')
        broken=file_rows(log)
        broken[-1]['parentId']='missing'
        data='\n \t\r\n'.join(map(pack,broken)).encode()
        log.write_bytes(data)
        self.assertIn('MissingOrForwardParent',self.manage('--session','later','--mode','rpc',fail=True))
        p,req,_=self.saved('-c')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertIn(b'skipping invalid session later',p.stderr)
        self.assertEqual(req[0]['messages'][1]['content'][0]['text'],'previous')
        self.assertEqual(data,log.read_bytes())
        for key,bad,reason in [('thinkingLevel','bogus','InvalidSavedThinking'),('modelId','x\n','InvalidSavedModel')]:
            bad_rows=broken[:-1]
            bad_rows.append(dict(type='model_change' if key=='modelId' else 'thinking_level_change',id='invalid',
                                 parentId=bad_rows[-1]['id'],provider='local',**{key:bad}))
            log.write_text('\n'.join(map(pack,bad_rows)))
            self.assertIn(reason,self.manage('--session','later','--mode','rpc',fail=True))
            p,req,_=self.saved('-c')
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertIn(reason.encode(),p.stderr)
            self.assertEqual(req[0]['messages'][1]['content'][0]['text'],'previous')
        previous=next(p for p in self.logs() if p.name=='previous.jsonl')
        with subprocess.Popen([self.app,'--mode','rpc','--session','previous'],cwd=self.wd,env=self.env,
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as proc:
            proc.stdin.write(b'{"type":"get_state"}\n')
            proc.stdin.flush()
            self.assertTrue(select.select([proc.stdout],[],[],4)[0])
            self.assertTrue(json.loads(proc.stdout.readline())['success'])
            self.assertIn('another process',self.manage('-c','--mode','rpc',fail=True))
            proc.communicate(timeout=4)
        self.assertEqual(previous.stat().st_mode & 0o777,0o600)

    def test_jsonl_pending_effect_takes_precedence_over_bad_projection_metadata(self):
        self.saved('--session-id','older')
        older,=self.logs()
        original=older.read_bytes()
        self.saved('--session-id','newer')
        newer=older.with_name('newer.jsonl')
        rows=file_rows(newer)
        call=dict(type='toolCall',id='call',name='bash',arguments={'command':'touch never'})
        rows[-1]['message'].update(stopReason='toolUse',content=[call],thinkingLevel='bogus')
        for earlier in (None,'stop','model'):
            chain=list(rows)
            if earlier=='model': rows[1]['modelId']='bad\nmodel'
            if earlier=='stop':
                chain.insert(-1,dict(type='message',id='bad',parentId=rows[-2]['id'],message=dict(role='assistant',content=[],stopReason='invalid')))
                chain[-1]=dict(rows[-1],parentId='bad')
            data='\n'.join(map(pack,chain)).encode()
            newer.write_bytes(data)
            with Server([]) as peer:
                self.assertIn('unfinished tool calls',self.manage('-c','--model','m','--base-url',peer.url,'-p','next',fail=True))
                self.assertEqual(peer.requests,[])
            self.assertEqual(older.read_bytes(),original)
            self.assertEqual(newer.read_bytes(),data)
        rows.append(dict(type='message',id='answer',parentId=rows[-1]['id'],message=dict(role='toolResult',toolCallId='call',toolName='bash',content='done')))
        newer.write_text('\n'.join(map(pack,rows)))
        p,req,_=self.saved('-c')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(len(req),1)
        self.assertIn(b'InvalidSavedModel',p.stderr)
        self.assertFalse((self.wd/'never').exists())

    def test_jsonl_continue_never_skips_an_unverified_index_or_unknown_record(self):
        self.saved('--session-id','older')
        older,=self.logs()
        original=older.read_bytes()
        self.saved('--session-id','newer')
        newer=older.with_name('newer.jsonl')
        rows=file_rows(newer)
        call=dict(type='toolCall',id='call',name='bash',arguments={'command':'touch never'})
        rows[-1]['message'].update(stopReason='toolUse',content=[call])
        pending='\n'.join(map(pack,rows))
        malformed=dict(type='toolCall',id='bad',arguments={})
        incomplete=rows[:-1]+[dict(rows[-1],message=dict(rows[-1]['message'],content=[malformed,call]))]
        self.assertIn('"text":"hello"',pending)
        graph=rows[:-2]+[dict(rows[-2],parentId='missing'),rows[-1]]
        future=rows[:-1]+[dict(rows[-1],message=dict(role='assistant',stopReason='bad',content=[])),
                          dict(type='message',id='next',parentId=rows[-1]['id'],message=dict(role='future',content=[]))]
        compound=rows[:-1]+[dict(rows[-1],message=dict(role='assistant',stopReason='bad',content=[dict(type='future')]))]
        for text,reason in [('\n'.join(map(pack,incomplete)),'unfinished tool calls'),('\n'.join(map(pack,compound)),'UnsupportedSessionBlock'),(pending.replace('"text":"hello"','"text":"one","text":"two"'),'DuplicateField'),
                           ('\n'.join(map(pack,graph)),'MissingOrForwardParent'),
                           ('\n'.join(map(pack,future)),'UnsupportedSessionRole')]:
            newer.write_text(text)
            with Server([]) as peer:
                self.assertIn(reason,self.manage('-c','--model','m','--base-url',peer.url,'-p','next',fail=True))
                self.assertEqual(peer.requests,[])
            self.assertEqual(older.read_bytes(),original)
            self.assertEqual(newer.read_text(),text)
        newer.write_text(pending)
        newer.chmod(0o644)
        self.assertEqual(self.manage('--list-sessions'),'older\n')
        with Server([]) as peer:
            self.assertIn('UnsafeStateFile',self.manage('-c','--model','m','--base-url',peer.url,'-p','next',fail=True))
            self.assertEqual(peer.requests,[])
        self.assertEqual(older.read_bytes(),original)
        self.assertEqual(newer.read_text(),pending)

    def test_jsonl_recent_ignores_older_headers_and_inactive_content(self):
        self.saved('--session-id','older')
        old,=self.logs()
        rows=file_rows(old)
        rows[0]['timestamp']=1
        old.write_text('\n'.join(map(pack,rows)))
        self.saved('--session-id','latest',prompt='new')
        log=old.with_name('latest.jsonl')
        rows=file_rows(log)
        inactive=dict(type='message',id='inactive',parentId=rows[-2]['id'],message=dict(role='assistant',stopReason='stop',content=[dict(type='future')]))
        rows.insert(-1,inactive)
        log.write_text('\n'.join(map(pack,rows)))
        self.assertEqual(self.manage('--session','latest','--mode','rpc'),'')
        p,req,_=self.saved('-c')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(req[0]['messages'][1]['content'][0]['text'],'new')
        self.assertIn(inactive,file_rows(log))
        old.chmod(0o644)
        os.utime(old,(1,1))
        self.assertEqual(self.manage('-c','--mode','rpc'),'')

    def test_jsonl_continue_checks_writer_before_empty_or_damaged_header(self):
        self.saved('--session-id','older')
        old,=self.logs()
        before=old.read_bytes()
        newer=old.with_name('newer.jsonl')
        with open(newer,'xb') as log:
            newer.chmod(0o600)
            fcntl.flock(log,fcntl.LOCK_EX)
            for fragment in (b'',b'{"type":"ses'):
                log.write(fragment)
                log.flush()
                with Server([]) as peer:
                    self.assertIn('another process',self.manage('-c','--base-url',peer.url,'--model','m','-p','never',fail=True))
                    self.assertEqual(peer.requests,[])
                self.assertEqual(old.read_bytes(),before)
        rows=file_rows(old)
        rows[0]['id']='newer'
        rows[-1]['message'].update(stopReason='length',content=[dict(type='toolCall',id='a',arguments={})])
        newer.write_text('\n'.join(map(pack,rows)))
        p,req,_=self.saved('-c')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(len(req),1)
        self.assertIn(b'skipping invalid session newer',p.stderr)
        self.assertNotIn(b'unfinished',p.stderr)

    def test_jsonl_inline_images_use_the_attachment_limits_on_import_and_restore(self):
        def png(w,h):
            def chunk(tag,data):
                return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data))
            header=struct.pack('>IIBBBBB',w,h,8,0,0,0,0)
            raw=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',header)+chunk(b'IDAT',zlib.compress(bytes((w+1)*h)))+chunk(b'IEND',b'')
            return base64.b64encode(raw).decode()
        source=self.wd/'in.jsonl'
        head=dict(type='session',id='photo',version=3,cwd=str(self.wd))
        image=dict(type='image',mimeType='image/png',data=png(8192,4097))
        row=dict(type='message',id='a',parentId=None,message=dict(role='user',content=[image]))
        source.write_text(pack(head)+'\n'+pack(row))
        self.assertIn('InvalidImage',self.manage('--import-session',str(source),fail=True))
        self.assertEqual(self.logs(),[])
        image['data']=png(1,1)
        source.write_text(pack(head)+'\n'+pack(row))
        self.assertEqual(self.manage('--import-session',str(source)),'photo\n')
        log, = self.logs()
        self.assertEqual(self.manage('--session','photo','--mode','rpc'),'')
        self.saved('--session-id','valid')
        log.write_bytes(log.read_bytes().replace(b'image/png',b'image/gif'))
        self.assertIn('InvalidImage',self.manage('--session','photo','--mode','rpc',fail=True))
        p,_,_=self.saved('-c')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertIn(b'skipping invalid session photo',p.stderr)

    def test_jsonl_reasoning_and_response_model_roundtrip_without_cross_model_replay(self):
        call=dict(index=0,id='c',function=dict(name='read',arguments=pack(dict(path='absent'))))
        script=stream([dict(reasoning_content='',reasoning='private',reasoning_text='duplicate'),
                       dict(reasoning_opaque='opaque-state',tool_calls=[call])],'tool_calls')
        p,req,_=self.replay([script,CASES['read'][1]],['--session-id','reason','--model','alias','-p','inspect'])
        self.assertEqual(p.returncode,0,p.stderr)
        assistant=req[1]['messages'][-2]
        self.assertEqual((assistant['reasoning'],assistant['reasoning_opaque']),('private','opaque-state'))
        log,=self.logs()
        saved=next(r['message'] for r in file_rows(log) if r.get('message',{}).get('stopReason')=='toolUse')
        self.assertEqual((saved['model'],saved['responseModel']),('alias','mock'))
        self.assertEqual(json.loads(saved['content'][0]['thinkingSignature']),dict(field='reasoning',reasoning_opaque='opaque-state'))
        for model in ('alias','other'):
            p,req,_=self.saved('--session','reason','--model',model)
            self.assertEqual(p.returncode,0,p.stderr)
            for value in ('private','opaque-state'):
                self.assertEqual(value in pack(req[0]),model=='alias')
            self.assertNotIn('duplicate',pack(req[0]))

    def test_jsonl_different_thinking_sources_and_thought_only_length(self):
        answer=stream([dict(reasoning='A'),dict(reasoning_text='B'),dict(reasoning='C'),dict(reasoning_content=' '),dict(reasoning_text='D'),dict(content='ok')])
        p,_,_=self.replay([answer],['--session-id','split','-p','first'])
        self.assertEqual(p.returncode,0,p.stderr)
        p,req,_=self.saved('--session','split')
        prior=req[0]['messages'][2]
        self.assertEqual((prior['reasoning'],prior['reasoning_text'],prior['reasoning_content']),('AC','BD',' '))
        log,=self.logs()
        parts=next(r['message'] for r in file_rows(log) if r.get('message',{}).get('role')=='assistant')['content']
        self.assertEqual([b['thinkingSignature'] for b in parts[:-1]],['reasoning','reasoning_text','reasoning','reasoning_content','reasoning_text'])
        p,_,_=self.replay([stream([dict(reasoning='unfinished')],'length')],['--session-id','length','-p','ask'])
        self.assertEqual(p.returncode,1)
        self.assertIn('unfinished',(log.parent/'length.jsonl').read_text())
        p,req,_=self.saved('--session','length')
        self.assertEqual([m['role'] for m in req[0]['messages']],['system','user','user'])

    def test_jsonl_replay_metadata_does_not_split_visible_output(self):
        answer=stream([dict(content='hel'),dict(reasoning_details=[dict(type='reasoning.summary',summary='internal')],reasoning_opaque='opaque',content='lo'),dict(content='!')])
        p,_,events=self.replay([answer],['--session-id','joined','-p','question'])
        self.assertEqual((p.returncode,p.stdout),(0,b'hello!\n'),p.stderr)
        updates=[e['assistantMessageEvent'] for e in events if e['type']=='message_update']
        self.assertEqual([u['contentIndex'] for u in updates if u['type']=='text_delta'],[0,0,0])
        self.assertEqual([u['content'] for u in updates if u['type']=='text_end'],['hello!'])

    def test_jsonl_streamed_details_merge_without_becoming_visible_text(self):
        details=[dict(type='reasoning.text',text='a',index=0),dict(type='reasoning.text',text='b',id='r'),
                 dict(type='reasoning.text',signature='signed'),dict(type='reasoning.summary',summary='s'),
                 dict(type='reasoning.summary',index=2,summary='t'),dict(type='reasoning.encrypted',data='encrypted'),
                 dict(type='reasoning.encrypted',data='distinct'),dict(type='reasoning.text',text='one',id='r1'),
                 dict(type='reasoning.text',text='two',id='r2')]
        call=dict(index=0,id='id',function=dict(name='read',arguments=pack(dict(path='absent'))))
        script=stream([dict(reasoning_content='计划')]+[dict(reasoning_details=[d]) for d in details]+[dict(reasoning_content=' A',reasoning_opaque='latest',tool_calls=[call])],'tool_calls')
        p,req,events=self.replay([script,CASES['read'][1]],['--session-id','details','-p','check'],chunk=1)
        self.assertEqual((p.returncode,p.stdout),(0,'done:月\n'.encode()),p.stderr)
        merged=[dict(type='reasoning.text',text='ab',id='r',signature='signed',index=0),dict(type='reasoning.summary',summary='st',index=2),*details[-4:]]
        self.assertEqual(req[1]['messages'][-2]['reasoning_details'],merged)
        self.assertEqual(req[1]['messages'][-2]['reasoning_content'],'计划 A')
        self.assertEqual(req[1]['messages'][-2]['reasoning_opaque'],'latest')
        self.assertNotIn('encrypted',pack([e for e in events if e['type']=='message_update']))
        p,restored,_=self.saved('--session','details')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(restored[0]['messages'][2]['reasoning_details'],merged)
        self.assertEqual(restored[0]['messages'][2]['reasoning_content'],'计划 A')
        self.assertEqual(restored[0]['messages'][2]['reasoning_opaque'],'latest')

    def test_jsonl_mixed_tool_images_and_signed_empty_thought_are_request_only(self):
        png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC'
        picture=dict(type='image',data=png,mimeType='image/png')
        mixed=[dict(type='text',text='start'),picture,picture,dict(type='text',text='end')]
        details=[dict(type='reasoning.encrypted',id='r1',data='opaque-detail',meta=[{'a':1,'b':2}])]
        legacy=dict(type='reasoning.encrypted',id='r2',data='call-signature')
        thought=dict(type='thinking',thinking='',thinkingSignature=' \n'+pack(details)+'\r\n',redacted=True)
        call=dict(type='toolCall',id='call|item',name='read',arguments={},thoughtSignature='  '+pack(legacy)+'\t')
        more=[dict(type='reasoning.encrypted',data='second')]
        more.append(dict(legacy,signature='distinct-signature'))
        other=dict(thought,thinkingSignature=pack(more))
        messages=[dict(role='user',content=mixed+[picture,dict(type='text',text='Image reading is disabled.')]),
                  dict(role='assistant',provider='local',api='openai-completions',model='a',stopReason='toolUse',content=[thought,other,call,dict(call,id='extra|2',thoughtSignature=pack(dict(reversed(list(dict(details[0],meta=[{'b':2,'a':1}]).items())))))]),
                  dict(role='toolResult',toolName='read',toolCallId=call['id'],content=mixed),
                  dict(role='toolResult',toolName='read',toolCallId='extra|2',content=[picture])]
        rows=[dict(type='session',version=3,id='mixed',cwd=str(self.wd))]
        for i,m in enumerate(messages): rows.append(dict(type='message',id=str(i),parentId=str(i-1) if i else None,message=m))
        source=self.wd/'mixed.jsonl'
        data='\n'.join(map(pack,rows)).encode()
        source.write_bytes(data)
        self.manage('--import-session',str(source))
        log,=self.logs()
        before=log.read_bytes()
        p,req,_=self.saved('--session','mixed','--block-images','--model','b')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertNotIn(png,pack(req[0]))
        self.assertNotIn('opaque-detail',pack(req[0]))
        self.assertNotIn('call-signature',pack(req[0]))
        user,reply,result=req[0]['messages'][1:4]
        self.assertEqual([b['text'] for b in user['content']],['start','Image reading is disabled.','end','Image reading is disabled.','Image reading is disabled.'])
        self.assertEqual(result['content'],'start\nImage reading is disabled.\nend')
        self.assertEqual((reply['tool_calls'][0]['id'],result['tool_call_id']),('call_item','call_item'))
        p,req,_=self.saved('--session','mixed','--model','a')
        self.assertEqual(p.returncode,0,p.stderr)
        visible=req[0]['messages']
        self.assertEqual(pack(visible).count(png),6)
        self.assertEqual(visible[2]['reasoning_details'],details+more+[legacy])
        self.assertEqual(visible[3]['tool_call_id'],'call|item')
        self.assertEqual(visible[3]['content'],'start\n[Image 1]\n[Image 2]\nend')
        self.assertEqual(visible[4]['content'],'[Image 3]')
        self.assertEqual([part['text'] for part in visible[5]['content'] if part['type']=='text'],
                         ['Attached image(s) from tool result:','Tool call "call|item":','[Image 1]','[Image 2]','Tool call "extra|2":','[Image 3]'])
        self.manage('--set-settings',pack(dict(images=dict(blockImages=True))))
        self.manage('--approve','--set-project-settings',pack(dict(images=dict(blockImages=False))))
        p,req,_=self.saved('--session','mixed','--approve','--model','a')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertNotIn(png,pack(req[0]))
        self.assertEqual(source.read_bytes(),data)
        self.assertTrue(log.read_bytes().startswith(before))

    def test_jsonl_preserves_argument_lexemes_across_resume(self):
        raw=r'{ "extra": [1.00000000000000001, -0.0, 23e-1, "\u0061"], "path": "does-not-exist" }'
        pretty=' \t{\r\n "path": "file"\n}\n'
        calls=[dict(index=i,id=f'raw-{i}',function=dict(name='read',arguments=text)) for i,text in enumerate((raw,pretty))]
        p,req,_=self.replay([stream([dict(content='first',tool_calls=calls)],'tool_calls'),CASES['read'][1]],['--session-id','raw','-p','inspect'])
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(req[1]['messages'][-3]['tool_calls'][0]['function']['arguments'],raw)
        p,req,_=self.saved('--session','raw')
        self.assertEqual(p.returncode,0,p.stderr)
        old=next(m for m in req[0]['messages'] if 'tool_calls' in m)
        self.assertEqual([c['function']['arguments'] for c in old['tool_calls']],[raw,pretty])
        log,=self.logs()
        rows=file_rows(log)
        self.saved('--session-id','good')
        for invalid in ('{}','{'):
            next(r for r in rows if 'argumentText' in r)['argumentText'][-1]=invalid
            log.write_text('\n'.join(map(pack,rows)))
            self.assertIn('InvalidArguments',self.manage('--session','raw','--mode','rpc',fail=True))
            p,_,_=self.saved('-c')
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertIn(b'skipping invalid session raw',p.stderr)

    def test_jsonl_legacy_hook_cannot_split_an_active_tool_batch(self):
        source=self.wd/'split.jsonl'
        call=dict(type='toolCall',id='q',name='read',arguments={})
        for version in (1,2):
            rows=[dict(type='session',version=version,id='legacy',cwd=str(self.wd))]
            for i,m in enumerate([dict(role='assistant',content=[call],stopReason='toolUse'),dict(role='hookMessage',content='early'),
                                  dict(role='toolResult',toolName='read',toolCallId='q',content='done')]):
                ids={} if version==1 else dict(id=str(i),parentId=str(i-1) if i else None)
                rows.append(dict(type='message',message=m,**ids))
            data='\n'.join(map(pack,rows)).encode()
            source.write_bytes(data)
            self.assertIn('unfinished tool calls',self.manage('--import-session',str(source),fail=True))
            self.assertEqual(source.read_bytes(),data)
            self.assertFalse(self.logs())

    def test_jsonl_explicit_readonly_import_collision_migration_and_active_branch(self):
        source=self.wd/'source.jsonl'
        head=dict(type='session',id='legacy',cwd=str(self.wd))
        user=dict(type='message',message=dict(role='user',content='原文',timestamp=1))
        source.write_bytes((pack(head)+'\n'+pack(user)).encode())
        original=sha256(source.read_bytes())
        self.assertEqual(self.manage('--list-sessions'),'')
        self.assertEqual(self.manage('--import-session',str(source)),'legacy\n')
        self.assertEqual(self.manage('--import-session',str(source)),'legacy-1\n')
        self.assertEqual(sha256(source.read_bytes()),original)
        dest=next(p for p in self.logs() if p.name=='legacy.jsonl')
        first=file_rows(dest)
        self.assertEqual(first[0]['version'],3)
        self.assertEqual(len(first[1]['id']),8)
        self.assertIsNone(first[1]['parentId'])
        self.assertEqual(self.manage('--import-session',str(dest)),'legacy\n')
        self.assertEqual(len(self.logs()),2)
        self.assertEqual(file_rows(dest),first)
        copy=[dict(head,version=2,id='branch'),dict(user,id='a',parentId=None),
              dict(user,id='b',parentId='a',message=dict(role='user',content='unselected')),
              dict(user,id='c',parentId='a',message=dict(role='hookMessage',content='selected'))]
        source.write_text('\n'.join(map(pack,copy)))
        original=sha256(source.read_bytes())
        self.assertEqual(self.manage('--import-session',str(source)),'branch\n')
        p,req,_=self.saved('--session','branch',prompt='now')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual([m['content'][0]['text'] for m in req[0]['messages'] if m['role']=='user'], ['原文','selected','now'])
        log=dest.parent/'branch.jsonl'
        branch=file_rows(log)
        self.assertEqual(branch[3]['message']['role'],'custom')
        self.assertEqual(branch[4]['parentId'],'c')
        self.assertEqual(branch[-1]['message']['role'],'assistant')
        self.assertEqual(sha256(source.read_bytes()),original)
        self.manage('--session',str(source),'--mode','rpc',fail=True)
        self.assertEqual(sha256(source.read_bytes()),original)
        before=self.logs()
        missing=[dict(head,version=3,id='imported',cwd=str(self.wd/'missing')),
                 dict(type='model_change',id='m',parentId=None,provider='local',modelId='import-model'),
                 dict(type='thinking_level_change',id='t',parentId='m',thinkingLevel='low')]
        source.write_text('\n'.join(map(pack,missing)))
        original=sha256(source.read_bytes())
        self.assertIn('MissingSessionCwd',self.manage('--import-session',str(source),fail=True))
        self.assertEqual(self.logs(),before)
        self.assertEqual(self.manage('--import-session',str(source),'--use-current-cwd'),'imported\n')
        self.assertEqual(sha256(source.read_bytes()),original)
        p,req,_=self.saved('--session','imported')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual((req[0]['model'],req[0]['reasoning_effort']),('import-model','low'))
        self.manage('--use-current-cwd','--mode','rpc',fail=True)

    def test_jsonl_titles_stable_header_and_refusal_to_redirect_exact_ids(self):
        p,_,_=self.saved('--mode','json','--session-id','abc','--name','  调试  ')
        log, = self.logs()
        records=file_rows(log)
        self.assertEqual([e['name'] for e in records if e['type']=='session_info'],['调试'])
        self.assertEqual(records[0]['timestamp'],json.loads(p.stdout.splitlines()[0])['timestamp'])
        self.saved('--session-id','abcd')
        p=subprocess.run([self.app,'--mode','rpc','--session','abc'],cwd=self.wd,env=self.env,capture_output=True,
                         input=b'{"type":"get_state"}\n{"type":"new_session"}\n{"type":"get_state"}',timeout=4)
        self.assertEqual(p.returncode,0,p.stderr)
        a,_,b=map(json.loads,p.stdout.splitlines())
        self.assertEqual(a['data']['sessionName'],'调试')
        self.assertEqual(a['data']['sessionFile'],str(log))
        self.assertNotEqual(b['data']['sessionId'],'abc')
        self.assertNotIn('sessionName',b['data'])
        self.assertNotIn('sessionFile',b['data'])
        log.write_bytes(b'invalid')
        self.assertIn('NotSession',self.manage('--session','abc','--mode','rpc',fail=True))
        self.assertEqual(log.read_bytes(),b'invalid')
        log.unlink()
        log.symlink_to('abcd.jsonl')
        self.assertIn('InvalidStateFile',self.manage('--session','abc','--mode','rpc',fail=True))
        self.assertEqual(self.manage('--list-sessions'),'abcd\n')

    def test_jsonl_file_size_failure_stops_before_executing_a_command(self):
        def restrict():
            signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE,(256,256))
        script=batch(('bash',dict(command='touch forbidden')))
        self.script.write_text(pack(dict(responses=[script])))
        p=subprocess.run([self.replay_app,'--allow-effects','shell','-p','start'], cwd=self.wd,env=self.env,input=b'',
                         capture_output=True,timeout=6,preexec_fn=restrict)
        self.assertEqual(p.returncode,1,p.stderr)
        self.assertIn(b'session save not confirmed',p.stderr)
        report=self.transport('--bug-report',stdin=p.stderr)
        self.assertEqual(json.loads(report.stdout)['diagnostics'],[dict(source='runtime',severity='error',code='SessionWriteOutcomeUnknown',count=1)])
        self.assertFalse((self.wd/'forbidden').exists())
        log, = self.logs()
        self.assertLessEqual(log.stat().st_size,256)
        original=log.read_bytes()
        p,req,_=self.saved('--session',str(log))
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(len(req),1)
        self.assertTrue(log.read_bytes().startswith(original+b'\n'))
        self.assertFalse((self.wd/'forbidden').exists())
