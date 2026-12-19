"""Check navigation against the raw tree, the installed projection and the next actual request."""
import json
import subprocess as sp

from contract import CASES,pack
from context_cases import edit,message
from fork_cases import ask,label
from session_cases import file_rows


class TreeCases:
    def test_rpc_tree_order_resolved_labels_and_inactive_rows(self):
        def at(key,stamp):
            return dict(message(key,'root','user',key),timestamp=f'2025-05-01T00:00:0{stamp}.000Z')
        rows=[message('root',None,'user','first'),at('late',4),at('a',1),at('b',1),
              label('l','late','root','old'),label('clear','l','root'),label('name','clear','a','中\n"label"'),
              message('second-root',None,'user','second')]
        src=self.context_log(rows)
        with self.rpc('--session','context') as c:
            tree=c.call('get_tree')
            self.assertEqual(tree['leafId'],'second-root')
            first,second=tree['tree']
            self.assertEqual(second,dict(entry=rows[-1],children=[]))
            self.assertEqual(first['entry'],rows[0]);self.assertNotIn('label',first)
            self.assertEqual([e['entry']['id'] for e in first['children']],['a','b','late'])
            a,b,late=first['children']
            self.assertEqual(a,dict(entry=rows[2],label='中\n"label"',labelTimestamp=rows[-2]['timestamp'],children=[]))
            self.assertEqual(late['children'][0]['children'][0]['children'][0]['entry'],rows[-2])
            self.assertEqual(c.call('get_entries')['entries'],rows)
        self.assertEqual(file_rows(src)[1:],rows)

    def test_rpc_tree_move_before_user_custom_and_append_on_selected_parent(self):
        rows=[message('u',None,'user','root'),message('a','u','assistant','reply',stopReason='stop'),
              message('left','a','user','edited user'),edit('e','left','left','replacement'),
              dict(type='custom_message',id='custom',parentId='e',content=[dict(type='text',text='draft'),dict(type='text',text='月')]),
              message('right','a','user','other path'),message('last','right','assistant','old',stopReason='stop')]
        src=self.context_log(rows);before=src.read_bytes()
        with self.rpc('--session','context',script=dict(responses=[CASES['read'][1]])) as c:
            self.assertEqual(c.call('rho_navigate_tree',entryId='custom'),dict(cancelled=False,editorText='draft月'))
            self.assertEqual(c.call('get_tree')['leafId'],'e')
            self.assertEqual(c.call('get_messages')['messages'][-1]['content'][0]['text'],'replacement')
            self.assertEqual(c.call('rho_navigate_tree',entryId='left'),dict(cancelled=False,editorText='edited user'))
            self.assertEqual(c.call('get_entries',since='last'),dict(entries=[],leafId='a'))
            self.assertEqual(c.call('rho_navigate_tree',entryId='last'),dict(cancelled=False))
            self.assertEqual(c.call('get_last_assistant_text')['text'],'old')
            self.assertEqual(c.call('rho_navigate_tree',entryId='a'),dict(cancelled=False))
            self.assertEqual(c.call('rho_navigate_tree',entryId='a'),dict(cancelled=False))
            self.assertEqual(c.call('get_state')['sessionId'],'context')
            self.assertEqual(src.read_bytes(),before)
            ask(c,'new path')
            new=c.call('get_entries',since='last')['entries']
            self.assertEqual(new[0]['parentId'],'a')
            self.assertEqual(c.call('get_tree')['leafId'],new[-1]['id'])
            self.assertEqual(c.call('rho_navigate_tree',entryId='right')['editorText'],'other path')
        self.assertEqual(self.logs(),[src]);self.assertTrue(src.read_bytes().startswith(before))
        body,=[e['body'] for e in c.trace if e['type']=='request']
        self.assertEqual([r['content'][0]['text'] for r in body['messages'] if r['role']=='user'],['root','new path'])
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('get_entries')['leafId'],new[-1]['id'])
            self.assertEqual(len(c.call('get_tree')['tree'][0]['children'][0]['children']),3)

    def test_rpc_tree_first_user_resets_to_null_and_labels_commit_at_new_parent(self):
        rows=[message('first',None,'user','ask')]
        src=self.context_log(rows);before=src.read_bytes()
        with self.rpc('--session','context') as c:
            self.assertEqual(c.call('rho_navigate_tree',entryId='first'),dict(cancelled=False,editorText='ask'))
            self.assertEqual(c.call('get_entries'),dict(entries=rows,leafId=None))
            self.assertEqual(c.call('get_messages'),dict(messages=[]))
            self.assertEqual(c.call('clone',ok=False),'NoCurrentEntry')
            self.assertEqual(c.call('rho_navigate_tree',entryId='first',label='x'*4097,ok=False),'LimitExceeded')
            self.assertEqual(src.read_bytes(),before)
            self.assertEqual(c.call('rho_navigate_tree',entryId='first',label='  new  '),dict(cancelled=False,editorText='ask'))
            tree=c.call('get_tree')
            first,second=tree['tree']
            self.assertEqual(first['label'],'new');self.assertEqual(first['labelTimestamp'],second['entry']['timestamp'])
            self.assertEqual(second['entry']['targetId'],'first');self.assertIsNone(second['entry']['parentId'])
            self.assertEqual(tree['leafId'],second['entry']['id'])
            c.call('rho_navigate_tree',entryId='first',label='')
            self.assertNotIn('label',c.call('get_tree')['tree'][0])
        self.assertTrue(src.read_bytes().startswith(before));self.assertNotIn('label',file_rows(src)[-1])

    def test_rpc_tree_unusable_branch_and_in_flight_navigation_never_change_state(self):
        rows=[message('u',None,'user','first'),message('cloud','u','assistant','other',stopReason='stop',provider='openai',model='other'),
              message('broken','u','assistant',[dict(type='toolCall',name='write',arguments={},id='q')],stopReason='toolUse'),
              message('ok','u','assistant','ok',provider='local',model='m',stopReason='stop')]
        src=self.context_log(rows);before=src.read_bytes()
        with self.rpc('--session','context',script=dict(wait_first_preflight=True)) as c:
            state=c.call('get_state')
            for key,err in [('missing','EntryNotFound'),('cloud','ExplicitModelRequired'),('broken','IncompleteSessionTurn')]:
                self.assertEqual(c.call('rho_navigate_tree',entryId=key,label='never',ok=False),err)
                self.assertEqual(c.call('get_entries')['leafId'],'ok');self.assertEqual(c.call('get_state'),state)
            self.assertEqual(c.call('rho_navigate_tree',entryId='u',summarize=True,ok=False),'SummarizationUnsupported')
            c.call('steer',message='held')
            self.assertEqual(c.call('rho_navigate_tree',entryId='u',ok=False),'Busy')
            self.assertEqual(c.call('clear_queue')['steering'],['held'])
            c.send('prompt',message='busy')
            self.assertEqual(c.call('get_tree',ok=False),'Busy')
            self.assertEqual(c.call('set_session_name',name='late',ok=False),'Busy')
            self.assertEqual(c.call('rho_navigate_tree',entryId='u',ok=False),'Busy')
            c.call('abort')
        self.assertEqual(src.read_bytes(),before)

    def test_rpc_tree_draft_alone_requires_a_matching_route(self):
        rows=[dict(type='model_change',provider='local',modelId='local-model',id='m',parentId=None),
              message('secret','m','user','from local branch'),
              message('cloud',None,'assistant','other',stopReason='stop',provider='openai',model='cloud')]
        log=self.context_log(rows);before=log.read_bytes()
        with self.rpc('--provider','openai','--expect-model','cloud','--expect-leaf','cloud','--session','context') as c:
            self.assertEqual(c.call('rho_navigate_tree',entryId='secret',label='never',ok=False),'ExplicitModelRequired')
            self.assertEqual(c.call('get_entries',since='cloud'),dict(entries=[],leafId='cloud'))
            self.assertNotIn('from local branch',pack(c.seen))
        self.assertEqual(log.read_bytes(),before)

    def test_rpc_tree_title_refuses_pending_input_and_questions(self):
        self.saved('--session-id','old');log,=self.logs();before=log.read_bytes()
        with self.rpc('--session','old',script=dict(rpc_hooks=True)) as c:
            c.call('steer',message='pending')
            self.assertEqual(c.call('get_tree',ok=False),'Busy')
            self.assertEqual(c.call('set_session_name',name='lost',ok=False),'Busy')
            self.assertEqual(c.call('clear_queue')['steering'],['pending'])
            c.send('prompt',message='/confirm');c.until('extension_ui_request')
            self.assertEqual(c.call('get_tree',ok=False),'Busy')
            self.assertEqual(c.call('set_session_name',name='lost',ok=False),'Busy')
            c.call('abort')
            self.assertNotIn('sessionName',c.call('get_state'))
        self.assertEqual(before,log.read_bytes())

    def test_rpc_tree_cancel_preserves_old_projection_leaf_and_label(self):
        rows=[message('first',None,'user','original'),dict(type='custom',id='meta',parentId='first',data='x'*(12*1048576)),
              message('selection','meta','user','draft'),message('prior','first','assistant','answer',stopReason='stop')]
        src=self.context_log(rows);before=src.read_bytes()
        with self.rpc('--session','context') as c:
            c.write(b'{"type":"rho_navigate_tree","id":"go","entryId":"selection","label":"never"}\n'
                    b'{"type":"get_state","id":"state"}\n{"type":"abort","id":"stop"}\n')
            state=c.until('response','state')['data']
            self.assertTrue(state['isNavigating']);self.assertFalse(state['isStreaming'])
            self.assertEqual(c.until('response','go')['data'],dict(cancelled=True,aborted=True))
            self.assertTrue(c.until('response','stop')['success'])
            self.assertEqual(c.call('get_entries',since='prior'),dict(entries=[],leafId='prior'))
            self.assertEqual(c.call('get_last_assistant_text')['text'],'answer')
            self.assertNotIn('isNavigating',c.call('get_state'))
            self.assertEqual(c.call('rho_navigate_tree',entryId='selection')['editorText'],'draft')
            self.assertEqual(c.call('get_entries',since='prior')['leafId'],'meta')
        self.assertEqual(before,src.read_bytes())

    def test_rpc_tree_titles_before_and_after_first_commit_and_memory(self):
        for flags in [('--no-session',),('--session-id','named')]:
            with self.rpc(*flags,script=dict(responses=[CASES['read'][1]])) as c:
                self.assertEqual(c.call('get_tree'),dict(tree=[],leafId=None))
                for name in ['   ','x'*4097]:self.assertEqual(c.call('set_session_name',name=name,ok=False),'InvalidSessionName')
                c.call('set_session_name',name='  title  ')
                self.assertEqual(c.call('get_state')['sessionName'],'title');self.assertFalse(self.logs())
                ask(c,'first')
                c.call('set_session_name',name='new title')
                c.call('set_session_name',name='月')
                self.assertEqual(c.call('get_state')['sessionName'],'月')
                if flags[0]=='--no-session':
                    self.assertEqual(c.call('rho_navigate_tree',entryId='unknown',ok=False),'InMemorySession')
                    self.assertFalse(self.logs())
                view=c.call('get_entries');tree=c.call('get_tree')
                self.assertEqual(tree['leafId'],view['leafId'])
                children=tree['tree']
                for row in view['entries']:
                    child,=children;self.assertEqual(child['entry'],row);children=child['children']
                self.assertEqual(children,[])
                c.call('new_session');self.assertNotIn('sessionName',c.call('get_state'))
        log,=self.logs()
        self.assertEqual([r['name'] for r in file_rows(log) if r['type']=='session_info'],['title','new title','月'])
        with self.rpc('--session','named') as c:self.assertEqual(c.call('get_state')['sessionName'],'月')

    def test_rpc_tree_deep_linear_history_does_not_recurse_or_break_line_framing(self):
        count=3000
        rows=[message(str(i),str(i-1) if i else None,'user','x\r\n') for i in range(count)]
        log=self.context_log(rows);log.write_bytes(log.read_bytes().replace(b'\n',b'\r\n'))
        p=sp.run([self.app,'--mode','rpc','--session','context'],cwd=self.wd,env=self.env,
                 input=b'{"type":"get_tree"}\n{"type":"get_state"}\n',capture_output=True,timeout=8)
        self.assertEqual((p.returncode,p.stderr),(0,b''))
        tree,state=p.stdout.splitlines()
        self.assertEqual(tree.count(b'"children":['),count)
        self.assertNotIn(b'\r',tree)
        self.assertIn(b'"leafId":"2999"',tree)
        self.assertIn(b']}'*count,tree)
        self.assertEqual(json.loads(state)['data']['messageCount'],count)
