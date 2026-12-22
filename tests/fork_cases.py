"""Fork a raw parent path and check the new runtime, not just the command response."""
import json
from pathlib import Path
import resource
import signal
import subprocess as sp

from contract import CASES, Server, batch, pack
from context_cases import compact, edit, message
from session_cases import file_rows


def label(key,parent,target,name=None):
    row=dict(type='label',id=key,parentId=parent,targetId=target,timestamp='2025-04-01T00:00:00.000Z')
    if name is not None: row['label']=name
    return row


def ask(c,text):
    assert c.call('prompt',message=text)==dict(disposition='started')
    assert not c.until('agent_settled')['aborted']


class ForkCases:
    def test_rpc_fork_pending_input_requires_explicit_consumption_or_clear(self):
        self.saved('--session-id','old')
        with self.rpc('--session','old') as c:
            user,=c.call('get_fork_messages')['messages']
            c.call('steer',message='one');c.call('follow_up',message='two')
            for command in ('clone','fork'):
                self.assertEqual(c.call(command,entryId=user['entryId'],ok=False),'Busy')
                self.assertEqual(c.call('get_state')['sessionId'],'old')
            self.assertEqual(c.call('clear_queue'),dict(steering=['one'],followUp=['two']))
            self.assertEqual(c.call('clone'),dict(cancelled=False))
        self.assertEqual(len(self.logs()),2)

    def test_rpc_fork_staging_write_failure_replies_and_keeps_source(self):
        self.saved('--session-id','old')
        src,=self.logs();before=src.read_bytes()
        def limit():
            signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE,(256,256))
        p=sp.run([self.app,'--session','old','--mode','rpc'],cwd=self.wd,env=self.env,
                 input=b'{"id":"copy","type":"clone"}\n{"id":"state","type":"get_state"}\n',
                 preexec_fn=limit,timeout=5,capture_output=True)
        self.assertEqual((p.returncode,p.stderr),(0,b''))
        error,state=map(json.loads,p.stdout.splitlines())
        self.assertEqual(error,dict(type='response',id='copy',command='clone',success=False,error='SessionStageWriteFailed'))
        self.assertEqual(state['data']['sessionId'],'old')
        self.assertEqual(src.read_bytes(),before);self.assertEqual(list(src.parent.iterdir()),[src])

    def test_rpc_fork_cannot_split_recorded_length_results(self):
        op=batch(('read',dict(path='a')),('read',dict(path='b')),finish='length')
        for flags in [('--no-session',),('--session-id','saved')]:
            with self.rpc(*flags,script=dict(responses=[op])) as c:
                ask(c,'test')
                original=c.call('get_state')
                rows=c.call('get_entries')['entries']
                assistant,one,two=rows[-3:]
                self.assertEqual([r['message']['role'] for r in (assistant,one,two)],['assistant','toolResult','toolResult'])
                for row in (assistant,one):
                    self.assertEqual(c.call('fork',entryId=row['id'],position='at',ok=False),'IncompleteSessionTurn')
                    self.assertEqual(c.call('get_state'),original)
                self.assertEqual(c.call('fork',entryId=two['id'],position='at'),dict(cancelled=False))

    def test_rpc_fork_large_metadata_prefix_has_a_separate_first_write_budget(self):
        self.saved('--session-id','long')
        log,=self.logs();header=file_rows(log)[0]
        with log.open('wb') as f:
            f.write(pack(header).encode()+b'\n')
            for i in range(66):
                meta=dict(type='custom',id=str(i),parentId=str(i-1) if i else None)
                f.write(pack(meta).encode()[:-1]+b',"data":"'+b'x'*1048576+b'"}\n')
            f.write(pack(message('u','59','user','short')).encode()+b'\n')
        with self.rpc('--session','long',script=dict(responses=[CASES['read'][1]])) as c:
            self.assertEqual(c.call('get_fork_messages')['messages'],[dict(entryId='u',text='short')])
            self.assertEqual(c.call('fork',entryId='u'),dict(text='short',cancelled=False))
            self.assertNotIn('sessionFile',c.call('get_state'))
            ask(c,'y'*(5*1048576))
            child=Path(c.call('get_state')['sessionFile'])
            self.assertGreater(child.stat().st_size,64*1048576)
            tail=c.call('get_entries',since='59')['entries']
            self.assertEqual(tail[0]['parentId'],'59')
            self.assertEqual([r['message']['role'] for r in tail if r['type']=='message'],['system','user','assistant'])
        with self.rpc('--session',str(child)) as c:
            self.assertEqual(c.call('get_state')['messageCount'],2)

    def test_rpc_fork_before_and_at_check_the_same_truncated_cut_across_branches(self):
        calls=[dict(type='toolCall',id=key,name='read',arguments={}) for key in ('one','two')]
        rows=[message('a',None,'assistant',calls,stopReason='length'),
              message('first','a','toolResult','x',toolCallId='one',toolName='read'),
              label('metadata','first','a','partial'),
              message('second','metadata','toolResult','y',toolCallId='two',toolName='read'),
              message('other','first','user','pending'),label('clear','first','a'),
              message('system','clear','system','ignored'),message('after-clear','system','user','next')]
        log=self.context_log(rows)
        with self.rpc('--session','context') as c:
            for key,position in [('first','at'),('other','before'),('clear','at'),('after-clear','before')]:
                self.assertEqual(c.call('fork',entryId=key,position=position,ok=False),'IncompleteSessionTurn')
                self.assertEqual(c.call('get_state')['sessionId'],'context')
        self.assertEqual(self.logs(),[log])

    def test_rpc_fork_length_without_any_recorded_results_is_valid(self):
        call=dict(type='toolCall',id='x',name='read',arguments={})
        self.context_log([message('a',None,'assistant',[call],stopReason='length'),label('l','a','a','saved')])
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('clone'),dict(cancelled=False))
            only,=c.call('get_messages')['messages']
            self.assertEqual(only['stopReason'],'length')

    def test_rpc_fork_ignores_unrelated_orphan_siblings(self):
        for reason in ('stop','length'):
            content='ok' if reason=='stop' else [dict(type='toolCall',id='x',name='read',arguments={})]
            rows=[message('a',None,'assistant',content,stopReason=reason),
                  message('orphan','a','toolResult','bad sibling',toolCallId='other',toolName='read'),
                  label('marker','a','a','keep')]
            self.context_log(rows,name=reason)
            with self.rpc('--session',reason) as c:
                self.assertEqual(c.call('clone'),dict(cancelled=False))
                self.assertNotIn('bad sibling',pack(c.call('get_entries')))
                self.assertEqual(c.call('get_messages')['messages'][0]['stopReason'],reason)

    def test_rpc_fork_picker_large_scan_is_idle_only(self):
        rows=[message('a',None,'user','other',padding='x'*1048576),message('b',None,'user','visible')]
        self.context_log(rows)
        with Server(['']) as srv,self.rpc('--session','context','--model','m','--base-url',srv.url) as c:
            c.call('prompt',message='wait');self.assertTrue(srv.entered.wait(3))
            self.assertEqual(c.call('get_fork_messages',ok=False),'Busy')
            c.call('abort')
            self.assertEqual([m['text'] for m in c.call('get_fork_messages')['messages']],['other','visible','wait'])
        self.assertEqual(len(srv.requests),1)
        with self.rpc('--no-session',script=dict(history_room=1048576,wait_first_preflight=True)) as c:
            c.send('prompt',message='wait')
            self.assertEqual(c.call('get_fork_messages',ok=False),'Busy')
            c.call('abort')
            self.assertEqual(c.call('get_fork_messages'),dict(messages=[]))

    def test_rpc_fork_before_first_prompt_is_lazy_and_keeps_parent(self):
        log=self.context_log([message('first',None,'user',[dict(type='text',text='A'),dict(type='text',text='月')]),
                              message('answer','first','assistant','B',stopReason='stop'),edit('edit','answer','first','other')])
        before=log.read_bytes()
        with self.rpc('--session','context',script=dict(rpc_hooks=True,responses=[CASES['read'][1]])) as c:
            self.assertEqual(c.call('get_fork_messages'),dict(messages=[dict(entryId='first',text='A月')]))
            state=c.call('get_state')
            for target,code in [('answer','ExpectedUserMessage'),('edit','ExpectedUserMessage'),('missing','EntryNotFound')]:
                self.assertEqual(c.call('fork',entryId=target,ok=False),code)
                self.assertEqual(c.call('get_state'),state)
            self.assertEqual(c.call('fork',entryId='first',position='after',ok=False),'InvalidForkPosition')
            self.assertEqual(c.call('fork',entryId='first'),dict(cancelled=False,text='A月'))
            new=c.call('get_state')
            self.assertNotEqual(new['sessionId'],state['sessionId']);self.assertNotIn('sessionFile',new)
            self.assertEqual(c.call('get_entries'),dict(entries=[],leafId=None))
            self.assertEqual(c.call('get_messages'),dict(messages=[]))
            self.assertEqual(c.call('clone',ok=False),'UnsavedSession')
            self.assertEqual(self.logs(),[log])
            ask(c,'new input')
            child=Path(c.call('get_state')['sessionFile'])
        self.assertEqual(log.read_bytes(),before)
        header,*rows=file_rows(child)
        self.assertEqual((header['parentSession'],header['id']),(str(log),new['sessionId']))
        self.assertEqual([r['message']['role'] for r in rows if r['type']=='message'],['system','user','assistant'])
        self.assertNotIn('A月',pack(rows))
        self.assertEqual([e['type'] for e in c.trace if e['type'] in ('shutdown','detach','bound')],['bound','shutdown','detach','bound'])

    def test_rpc_fork_before_first_user_preserves_unflushed_metadata_once(self):
        rows=[dict(type='model_change',id='m',parentId=None,provider='local',modelId='previous'),
              dict(type='thinking_level_change',id='level',parentId='m',thinkingLevel='medium'),
              dict(type='custom_message',id='prefix',parentId='level',content='custom'),
              message('sys','prefix','system','old prompt'),message('first','sys','user','old')]
        src=self.context_log(rows)
        with self.rpc('--session','context',script=dict(responses=[CASES['read'][1]])) as c:
            self.assertEqual(c.call('fork',entryId='first'),dict(text='old',cancelled=False))
            self.assertEqual(c.call('get_entries'),dict(entries=rows[:-1],leafId='sys'))
            state=c.call('get_state')
            self.assertEqual((state['model']['id'],state['thinkingLevel']),('previous','medium'))
            self.assertNotIn('sessionFile',state);self.assertEqual(self.logs(),[src])
            self.assertEqual(c.call('fork',entryId='prefix',position='at',ok=False),'UnsavedSession')
            ask(c,'replacement')
            child=Path(c.call('get_state')['sessionFile'])
            raw=c.call('get_entries')['entries']
            self.assertEqual(raw[:4],rows[:-1])
            self.assertEqual(raw[4]['parentId'],'sys')
            self.assertEqual([r['type'] for r in raw[4:]],['message']*3)
            self.assertEqual(raw,file_rows(child)[1:])
        request,=[e['body'] for e in c.trace if e['type']=='request']
        self.assertEqual(request['model'],'previous')
        self.assertNotIn('old prompt',pack(request))
        self.assertEqual([m['content'][0]['text'] for m in request['messages'] if m['role']=='user'],['custom','replacement'])
        with self.rpc('--session',str(child)) as c:
            self.assertEqual([m['role'] for m in c.call('get_messages')['messages']],['custom','user','assistant'])

    def test_rpc_fork_clone_memory_stable_cursors_and_independent_tail(self):
        with self.rpc('--no-session',script=dict(responses=[CASES['read'][1]]*3)) as c:
            self.assertEqual(c.call('clone',ok=False),'NoCurrentEntry')
            ask(c,'first');ask(c,'second')
            original=c.call('get_state');entries=c.call('get_entries');messages=c.call('get_messages')
            first,second=c.call('get_fork_messages')['messages']
            self.assertEqual(c.call('clone'),dict(cancelled=False))
            self.assertNotEqual(c.call('get_state')['sessionId'],original['sessionId'])
            self.assertEqual(c.call('get_entries'),entries);self.assertEqual(c.call('get_messages'),messages)
            self.assertEqual(c.call('fork',entryId=second['entryId']),dict(cancelled=False,text='second'))
            prefix=entries['entries'][:-2]
            self.assertEqual(prefix[-1]['message']['role'],'assistant')
            self.assertEqual(c.call('get_entries')['entries'],prefix)
            ask(c,'other')
            self.assertEqual(c.call('get_entries',since=second['entryId'],ok=False),'EntryNotFound')
            self.assertEqual(c.call('get_entries',since=entries['leafId'],ok=False),'EntryNotFound')
            tail=c.call('get_entries',since=prefix[-1]['id'])
            self.assertEqual(len(tail['entries']),2)
            self.assertEqual(c.call('fork',entryId=first['entryId'],position='at'),dict(cancelled=False))
            self.assertEqual(c.call('get_entries')['entries'],prefix[:-1])
            self.assertEqual(c.call('fork',entryId=first['entryId'])['text'],'first')
            self.assertEqual(c.call('get_fork_messages'),dict(messages=[]))
            self.assertNotIn('sessionFile',c.call('get_state'))
        self.assertFalse(self.logs())
        self.assertFalse((Path(self.env['HOME'])/'.rho').exists())

    def test_rpc_fork_drops_siblings_relinks_labels_and_last_checkpoint(self):
        rows=[message('u',None,'user','root'),label('mark','u','u','old'),label('label2','mark','u','old2'),
              message('keep','label2','user','kept'),compact('cp','keep','mark','summary'),
              message('side','cp','user','other branch'),label('new','side','u','latest'),label('excluded','new','side','sibling only'),
              label('l','cp','keep','remove'),label('clear','l','keep'),edit('e','clear','keep','edited'),
              message('tail','e','user','tail')]
        src=self.context_log(rows); before=src.read_bytes()
        with self.rpc('--session','context') as c:
            self.assertEqual([x['text'] for x in c.call('get_fork_messages')['messages']],['root','kept','other branch','tail'])
            shown=c.call('get_messages')
            self.assertEqual(c.call('clone'),dict(cancelled=False))
            dest=Path(c.call('get_state')['sessionFile'])
            self.assertEqual(c.call('get_messages'),shown)
            clone=c.call('get_entries')
            self.assertEqual(c.call('get_entries',since='side',ok=False),'EntryNotFound')
            self.assertEqual(c.call('switch_session',sessionPath=str(src)),dict(cancelled=False))
            self.assertEqual(c.call('fork',entryId='side',position='at'),dict(cancelled=False))
            self.assertEqual([x['text'] for x in c.call('get_fork_messages')['messages']],['root','kept','other branch'])
            self.assertEqual(c.call('get_messages')['messages'][-1]['content'][0]['text'],'other branch')
        self.assertEqual(before,src.read_bytes());self.assertEqual(len(self.logs()),3)
        head,*saved=file_rows(dest)
        self.assertEqual(head['parentSession'],str(src))
        self.assertEqual(saved,clone['entries'])
        self.assertEqual([r['id'] for r in saved[:-1]],['u','keep','cp','e','tail'])
        self.assertEqual([r['parentId'] for r in saved],[None,'u','keep','cp','e','tail'])
        self.assertEqual(saved[2]['firstKeptEntryId'],'keep')
        self.assertEqual(saved[-1],label(clone['leafId'],'tail','u','latest'))
        self.assertEqual(dest.stat().st_mode&0o777,0o600)
        self.assertNotIn(clone['leafId'],[r['id'] for r in rows])

    def test_rpc_fork_rewrites_only_parent_preserving_argument_bytes_and_retain_none(self):
        call=dict(type='toolCall',id='q',name='read',arguments={'n':1})
        rows=[message('user',None,'user','input'),label('label','user','user','bookmark'),
              message('ask','label','assistant',[call],stopReason='toolUse'),
              message('result','ask','toolResult','result',toolName='read',toolCallId='q'),
              label('barrier','result','user'),compact('empty','barrier','barrier','none'),compact('again','empty','again','again')]
        src=self.context_log(rows)
        exact=b'{ "n" : 900719925474099312345, "s": "\\u6708" }'
        src.write_bytes(src.read_bytes().replace(b'{"n":1}',exact))
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('fork',entryId='ask',position='at',ok=False),'IncompleteSessionTurn')
            self.assertEqual(len(self.logs()),1)
            self.assertEqual(c.call('clone'),dict(cancelled=False))
            raw=c.call('get_entries')['entries']
            self.assertEqual([r['firstKeptEntryId'] for r in raw if r['type']=='compaction'],['empty','again'])
            self.assertIn(exact,Path(c.call('get_state')['sessionFile']).read_bytes())
            only,=c.call('get_messages')['messages']
            self.assertEqual(only['summary'],'again')

    def test_rpc_fork_veto_invalid_path_preflight_and_busy_keep_original(self):
        self.saved('--session-id','source')
        src,=self.logs();before=src.read_bytes()
        with self.rpc('--session','source',script=dict(rpc_hooks=True,veto_fork=True)) as c:
            original=c.call('get_state')
            self.assertEqual(c.call('fork',entryId='missing'),dict(cancelled=True))
            self.assertEqual(c.call('clone'),dict(cancelled=True))
            self.assertEqual(c.call('get_state'),original)
        self.assertEqual([e['type'] for e in c.trace],['bound','before_fork','before_fork','dispose'])
        self.assertEqual([e['position'] for e in c.trace if e['type']=='before_fork'],['before','at'])
        self.assertEqual(src.read_bytes(),before);self.assertEqual(self.logs(),[src])
        with self.rpc('--session-id','unsaved',script=dict(append_on_bind=True)) as c:
            self.assertEqual(c.call('clone',ok=False),'UnsavedSession')
        self.assertEqual(self.logs(),[src])
        with Server(['']) as srv,self.rpc('--session','source','--base-url',srv.url) as c:
            user=c.call('get_fork_messages')['messages'][0]
            c.call('prompt',message='busy');self.assertTrue(srv.entered.wait(3))
            self.assertEqual(c.call('get_fork_messages')['messages'][0],user)
            self.assertEqual(c.call('fork',entryId=user['entryId'],ok=False),'Busy')
            self.assertEqual(c.call('clone',ok=False),'Busy')
            self.assertEqual(c.call('get_state')['sessionId'],'source');c.call('abort')
        self.assertEqual(self.logs(),[src])
        self.assertEqual(len(srv.requests),1)

    def test_rpc_fork_at_incomplete_and_different_provider_branch_publishes_nothing(self):
        rows=[message('root',None,'user','ask'),
              message('call','root','assistant',[dict(type='toolCall',id='q',name='bash',arguments={'command':'touch never'})],stopReason='toolUse'),
              message('cloud','root','assistant','other',provider='openai',model='cloud',stopReason='stop'),
              message('current','root','assistant','current',provider='local',model='m',stopReason='stop')]
        src=self.context_log(rows);before=src.read_bytes()
        with self.rpc('--session','context') as c:
            state=c.call('get_state')
            for key,reason in [('cloud','ExplicitModelRequired'),('call','IncompleteSessionTurn')]:
                self.assertEqual(c.call('fork',entryId=key,position='at',ok=False),reason)
                self.assertEqual(state,c.call('get_state'))
                self.assertEqual(c.call('get_entries')['leafId'],'current')
        self.assertFalse((self.wd/'never').exists());self.assertEqual(src.read_bytes(),before)
        self.assertEqual(self.logs(),[src])
