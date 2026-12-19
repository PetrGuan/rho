"""Branch-relative projection, checked with the CLI, raw RPC rows and actual request bodies."""
import json
import subprocess as sp

from contract import batch, pack, stream
from session_cases import file_rows


def message(key, parent, role, content, **fields):
    return dict(type='message',id=key,parentId=parent,message=dict(role=role,content=content,timestamp=100,**fields))


def edit(key, parent, target, content):
    return dict(type='context_edit',id=key,parentId=parent,targetId=target,
                replacement=None if content is None else dict(content=content))


def compact(key, parent, first, text):
    return dict(type='compaction',id=key,parentId=parent,firstKeptEntryId=first,summary=text,
                timestamp='2024-02-29T00:00:00.123Z',tokensBefore=21,
                systemMessage=dict(role='system',content='stored system',toolsAdded=[dict(name='untrusted')]))


class ContextCases:
    def context_log(self, rows, name='context'):
        src=self.wd/'input.jsonl'
        src.write_text('\n'.join(map(pack,[dict(type='session',version=3,id=name,cwd=str(self.wd)),*rows])))
        raw=src.read_bytes()
        self.assertEqual(self.manage('--import-session',str(src)),name+'\n')
        self.assertEqual(src.read_bytes(),raw)
        log=next(p for p in self.logs() if p.stem==name)
        self.assertEqual(log.read_bytes().split(b'\n',1)[1],raw.split(b'\n',1)[1]+b'\n')
        return log

    def context_edit(self, log, target, value, error=None, name=None, extra=()):
        command=[self.app,'--session',name or str(log),'--context-edit',target,*extra]
        before=log.read_bytes()
        p=sp.run(command,input=value if isinstance(value,bytes) else pack(value).encode(),
                 capture_output=True,env=self.env,cwd=self.wd,timeout=5)
        if error:
            self.assertEqual(p.returncode,1,p.stderr)
            self.assertIn(error.encode(),p.stderr)
            self.assertFalse(p.stdout)
            self.assertEqual(log.read_bytes(),before)
            return
        self.assertEqual((p.returncode,p.stderr),(0,b''))
        self.assertTrue(log.read_bytes().startswith(before))
        row=file_rows(log)[-1]
        self.assertEqual((row['type'],row['targetId'],row['id']),('context_edit',target,p.stdout.decode().strip()))
        self.assertEqual(row['parentId'],json.loads(before.splitlines()[-1])['id'])
        return row

    def test_context_latest_edit_only_on_active_parent_chain(self):
        root=message('root',None,'user','initial')
        answer=message('a','root','assistant','original',provider='local',model='one',stopReason='stop',usage=dict(totalTokens=11))
        rows=[root,answer,edit('left','a','root','wrong branch'),edit('right','a','root','edited here'),
              edit('old','right','a','discarded'),edit('hidden','old','a',None)]
        log=self.context_log(rows)
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('get_entries'),dict(entries=rows,leafId='hidden'))
            self.assertEqual(c.call('get_messages')['messages'],[dict(role='user',timestamp=100,content=[dict(type='text',text='edited here')])])
            self.assertEqual(c.call('get_state')['model']['id'],'one')
            self.context_edit(log,'a',None,'another process')
        log.write_bytes(log.read_bytes().rstrip(b'\n'))
        change=self.context_edit(log,'a',dict(content='新版\nanswer'),name='context')
        self.assertEqual(change['replacement'],dict(content=[dict(type='text',text='新版\nanswer')]))
        omission=self.context_edit(log,'root',None)
        self.assertIsNone(omission['replacement'])
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('get_entries',since='hidden'),dict(entries=[change,omission],leafId=omission['id']))
            shown,=c.call('get_messages')['messages']
            self.assertEqual(shown['usage']['totalTokens'],11)
            self.assertEqual(shown['content'],change['replacement']['content'])
            self.assertEqual(c.call('get_last_assistant_text')['text'],'新版\nanswer')
        p,requests,events=self.saved('--session','context')
        self.assertEqual((p.returncode,len(requests)),(0,1))
        self.assertEqual(requests[0]['messages'][1],dict(role='assistant',content='新版\nanswer'))
        self.assertNotIn('initial',pack(requests));self.assertNotIn('discarded',pack(requests))
        self.assertFalse(any(e['type']=='tool_execution_start' for e in events))
        self.assertEqual(file_rows(log)[1:1+len(rows)],rows)

    def test_context_repeated_compaction_keeps_exactly_one_checkpoint_and_the_tail(self):
        rows=[message('root',None,'user','discarded'),
              message('a','root','assistant','early',provider='local',model='one',stopReason='stop',thinkingLevel='high'),
              message('usr','a','user','earlier wording'),compact('cp1','usr','usr','summary-one'),
              dict(type='custom_message',id='ctx',parentId='cp1',content='before',display=True,customType='note'),
              compact('cp2','ctx','usr','summary-two'),edit('e','cp2','usr','updated'),edit('f','e','ctx','also updated'),
              dict(type='branch_summary',id='bs',parentId='f',fromId='left',summary='detour',timestamp='1970-01-01T00:00:00.500Z')]
        log=self.context_log(rows)
        with self.rpc('--session','context') as c:
            state=c.call('get_state')
            self.assertEqual((state['model']['id'],state['thinkingLevel']),('one','high'))
            self.assertEqual(c.call('get_entries')['entries'],rows)
            cp,user,custom,branch=c.call('get_messages')['messages']
            self.assertEqual(cp,dict(role='compactionSummary',summary='summary-two',tokensBefore=21,timestamp=1709164800123))
            self.assertEqual(branch,dict(role='branchSummary',summary='detour',fromId='left',timestamp=500))
            self.assertEqual([m['content'][0]['text'] for m in (user,custom)],['updated','also updated'])
        self.context_edit(log,'root',None,'ContextAlreadySummarized')
        _,req,_=self.saved('--session','context',prompt='next')
        texts=[m['content'][0]['text'] for m in req[0]['messages'] if m['role']=='user']
        self.assertEqual(texts,['The conversation history before this point was compacted into the following summary:\n\n<summary>\nsummary-two\n</summary>',
                                'updated','also updated','The following is a summary of a branch that this conversation came back from:\n\n<summary>\ndetour</summary>','next'])
        for hidden in ('discarded','summary-one','stored system','untrusted','earlier wording'): self.assertNotIn(hidden,pack(req))
        parent=file_rows(log)[-1]['id']
        with log.open('a') as out:
            for key in ['cp3','cp4']:
                out.write(pack(compact(key,parent,key,key+' handoff'))+'\n');parent=key
        with self.rpc('--session','context') as c:
            only,=c.call('get_messages')['messages']
            self.assertEqual(only['summary'],'cp4 handoff')

    def test_context_tool_edits_keep_metadata_without_cross_batch_reassociation(self):
        op=dict(id='call',name='read',type='toolCall',arguments=dict(path='never'))
        def calls(i,parent):
            return [message('a'+i,parent,'assistant',[op],stopReason='toolUse'),
                    message('r'+i,'a'+i,'toolResult','raw '+i,toolName='read',toolCallId='call',details={'safe':1},isError=True)]
        rows=[message('root',None,'user','request'),*calls('1','root'),*calls('2','r1'),edit('e','r2','r1',None),edit('f','e','a2',None)]
        log=self.context_log(rows)
        change=self.context_edit(log,'r2',dict(content='detached replacement'))
        self.assertEqual(change['replacement']['content'],[dict(type='text',text='detached replacement')])
        with self.rpc('--session','context') as c:
            shown=c.call('get_messages')['messages'][-1]
            self.assertEqual((shown['toolCallId'],shown['isError'],shown['details']),('call',True,dict(safe=1)))
        _,req,events=self.saved('--session','context')
        self.assertEqual([m['content'] for m in req[0]['messages'] if m['role']=='tool'],['No result provided'])
        self.assertNotIn('detached replacement',pack(req))
        self.assertFalse(any(e['type']=='tool_execution_start' for e in events))
        self.context_edit(log,'r1',dict(content='correct result'))
        self.context_edit(log,'a1',dict(content=[dict(op,id='other')]),'InvalidContextEdit')
        self.context_edit(log,'a1',dict(content=[op,op]),'InvalidContextEdit')
        self.context_edit(log,'a1',dict(content=[dict(op,arguments=dict(n=90071992547409937))]))
        _,req,_=self.saved('--session','context')
        self.assertEqual([m['content'] for m in req[0]['messages'] if m['role']=='tool'],['correct result'])
        self.assertEqual(next(m['tool_calls'][0]['function']['arguments'] for m in req[0]['messages'] if 'tool_calls' in m),'{"n":90071992547409937}')

    def test_context_rejects_invalid_edits_before_append_and_requires_exact_selection(self):
        log=self.context_log([message('sys',None,'system','sys'),message('other','sys','user','inactive'),
                              message('root','sys','user','ask'),edit('e','root','root','active')])
        for target,value,error in [('sys',None,'InvalidContextTarget'),('other',None,'NotOnActiveBranch'),('e',None,'InvalidContextTarget'),
                                   ('none',None,'EntryNotFound'),('root',{},'InvalidContextEdit'),('root',dict(content=12),'InvalidContextEdit'),
                                   ('root',dict(role='system',content='prompt'),'InvalidContextEdit'),
                                   ('root',dict(content=[dict(type='thinking',thinking='x')]),'UnsupportedSessionBlock'),
                                   ('root',b'{"content":"ok","content":"bad"}','DuplicateField'),('root',b'', 'ExpectedContextEditJson')]:
            self.context_edit(log,target,value,error)
        self.context_edit(log,'root',None,'ExactSessionRequired',name='con')
        for extra in [('--mode','rpc'),('-p','question'),('--allow-effects','write'),('--model','m')]:
            self.context_edit(log,'root',None,'InvalidManagementOptions',extra=extra)
        self.assertIn('InvalidManagementOptions',self.manage('--context-edit','root','-c',fail=True))

    def test_context_invalid_projection_and_torn_tool_cannot_redirect_continue(self):
        self.saved('--session-id','older')
        old,=self.logs();prior=old.read_bytes()
        rows=[message('u',None,'user','question'),message('a','u','assistant',
              [dict(type='toolCall',id='call',name='bash',arguments={'command':'touch never'})],stopReason='toolUse')]
        self.saved('--session-id','newer')
        log=old.with_name('newer.jsonl');head=file_rows(log)[0]
        result=message('r','a','toolResult','result',toolName='bash',toolCallId='call')
        for tail,reason in [([edit('hidden','a','a',None)],'unfinished tool'),([compact('cp','a','cp','summary')],'unfinished tool'),
                            ([result,compact('cp','r','r','split')],'unfinished tool'),([result,compact('cp','r','unknown','summary')],'InvalidCompaction'),
                            ([dict(edit('bad','a','u','x'),targetId=7)],'ExpectedString'),([result,edit('bad','r','u',42)],'InvalidContextEdit')]:
            original='\n'.join(map(pack,[head,*rows,*tail])).encode();log.write_bytes(original)
            for opts in [('-c',),('--session','newer')]:
                self.assertIn(reason,self.manage(*opts,'--mode','rpc','--allow-effects','shell',fail=True))
            self.assertEqual(log.read_bytes(),original);self.assertEqual(old.read_bytes(),prior)
            self.assertFalse((self.wd/'never').exists())

    def test_context_import_rejects_replacement_metadata_and_ambiguous_legacy_cut(self):
        src=self.wd/'source.jsonl'
        head=dict(type='session',version=3,id='edit',cwd=str(self.wd))
        bad=edit('e','root','root','injected')
        bad['replacement']['role']='system'
        src.write_text('\n'.join(map(pack,[head,message('root',None,'user','original'),bad])))
        self.assertIn('InvalidContextEdit',self.manage('--import-session',str(src),fail=True))
        rows=[pack(dict(head,version=1)),pack(dict(type='message',message=dict(role='user',content='early'))),
              'broken',pack(dict(type='message',message=dict(role='user',content='late'))),
              pack(dict(type='compaction',summary='summary',tokensBefore=10,firstKeptEntryIndex=2))]
        src.write_text('\n'.join(rows))
        self.assertIn('InvalidCompaction',self.manage('--import-session',str(src),fail=True))
        self.assertFalse(self.logs())

    def test_context_legacy_compaction_uses_header_in_index(self):
        src=self.wd/'v1.jsonl'
        rows=[dict(type='session',id='legacy',cwd=str(self.wd)),dict(type='message',message=dict(role='user',content='early')),
              dict(type='message',message=dict(role='user',content='kept')),dict(type='compaction',summary='summary',tokensBefore=10,firstKeptEntryIndex=2)]
        src.write_text('\n'.join(map(pack,rows))+'\n{"incomplete":')
        self.assertEqual(self.manage('--import-session',str(src)),'legacy\n')
        self.assertTrue(self.logs()[0].read_bytes().endswith(b'\n{"incomplete":\n'))
        with self.rpc('--session','legacy',stderr=b'ignored malformed session rows') as c:
            old,kept,cp=c.call('get_entries')['entries']
            self.assertEqual(cp['firstKeptEntryId'],kept['id']);self.assertNotIn('firstKeptEntryIndex',cp)
            summary,text=c.call('get_messages')['messages']
            self.assertEqual((summary['summary'],text['content'][0]['text']),('summary','kept'))
