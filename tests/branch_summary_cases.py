"""Summaries may read only the abandoned path. No historical or generated tool is executable."""
from compaction_cases import answer,summary
from context_cases import compact,edit,message
from contract import Server,batch,pack,CASES
from fork_cases import ask,label
from session_cases import file_rows


def siblings():
    return [message('root',None,'user','common question'),answer('shared','root','common reply'),
            message('target','shared','user','destination question'),answer('dest','target','destination answer'),
            message('abandoned','shared','user','old task'),answer('last','abandoned','old progress')]


class BranchSummaryCases:
    def test_branch_summary_sibling_parent_label_and_next_prompt(self):
        src=self.context_log(siblings());before=src.read_bytes()
        with self.rpc('--session','context',script=dict(responses=[summary('remember this'),CASES['read'][1]])) as c:
            result=c.call('rho_navigate_tree',entryId='dest',summarize=True,customInstructions='focus marker',label='saved')
            self.assertNotIn('editorText',result);self.assertFalse(result['cancelled'])
            row=result['summaryEntry']
            self.assertEqual((row['type'],row['parentId'],row['fromId']),('branch_summary','dest','last'))
            self.assertEqual(row['usage']['totalTokens'],12)
            self.assertTrue(src.read_bytes().startswith(before))
            saved,label=file_rows(src)[-2:]
            self.assertEqual(saved,row)
            self.assertEqual((label['type'],label['parentId'],label['targetId'],label['label']),('label',row['id'],row['id'],'saved'))
            self.assertEqual([e['type'] for e in c.seen],['branch_summary_start','branch_summary_end','session_tree','response'])
            self.assertEqual(c.seen[2],dict(type='session_tree',previousLeafId='last',leafId=label['id']))
            self.assertEqual(c.call('get_entries',since='last'),dict(entries=[row,label],leafId=label['id']))
            view=c.call('get_messages')['messages']
            self.assertEqual(view[-1]['role'],'branchSummary');self.assertIn('remember this',view[-1]['summary'])
            self.assertNotIn('old task',pack(view));self.assertIn('destination answer',pack(view))
            ask(c,'continue')
        source,follow=[r['body'] for r in c.trace if r['type']=='request']
        self.assertNotIn('tools',source)
        for visible in ('old task','old progress','focus marker'):self.assertIn(visible,pack(source))
        for excluded in ('common question','common reply','destination question','destination answer'):self.assertNotIn(excluded,pack(source))
        self.assertNotIn('old task',pack(follow));self.assertIn('remember this',pack(follow))
        self.assertEqual(len(self.logs()),1)
        with self.rpc('--session','context') as opened:
            self.assertEqual(opened.call('get_messages')['messages'][:len(view)],view)

    def test_branch_summary_user_parent_first_input_custom_and_assistant_leaf(self):
        variants=[('target','destination question','shared',False),('abandoned','old task','shared',True),
                  ('root','common question',None,True),('custom','custom draft','last',True),
                  ('leaf','leaf question','custom',True),('shared',None,'shared',False)]
        for key,draft,parent_id,include_selected in variants:
            rows=siblings()+[dict(type='custom_message',id='custom',content='custom draft',parentId='last'),
                             message('leaf','custom','user','leaf question')]
            self.context_log(rows,name=key)
            with self.rpc('--session',key,script=dict(responses=[summary('returned')])) as c:
                result=c.call('rho_navigate_tree',entryId=key,summarize=True)
                self.assertEqual(result.get('editorText'),draft)
                self.assertEqual(result['summaryEntry']['parentId'],parent_id)
                self.assertEqual(result['summaryEntry']['fromId'],'leaf')
                self.assertEqual(c.call('get_entries')['leafId'],result['summaryEntry']['id'])
            sent,=[pack(r['body']) for r in c.trace if r['type']=='request']
            self.assertIn('leaf question',sent)
            self.assertNotIn('destination answer',sent);self.assertNotIn('destination question',sent)
            self.assertEqual((draft or 'common reply') in sent,include_selected)
        src=self.context_log(siblings(),name='noop');before=src.read_bytes()
        with self.rpc('--session','noop',script={}) as c:
            self.assertEqual(c.call('rho_navigate_tree',entryId='last',summarize=True),dict(cancelled=False))
            self.assertFalse(any(e['type']=='session_tree' for e in c.seen))
        self.assertEqual(src.read_bytes(),before);self.assertFalse(any(r['type']=='request' for r in c.trace))

    def test_branch_summary_does_not_resurrect_hidden_or_compacted_content(self):
        call=dict(type='toolCall',id='q',name='read',arguments={'path':'seen'})
        rows=[message('before',None,'user','pre-compaction original'),compact('cp','before','cp','usable checkpoint'),
              message('u','cp','user','sensitive body'),edit('e','u','u','edited task'),
              message('a','e','assistant',[call],stopReason='toolUse'),
              message('r','a','toolResult','sensitive result',toolCallId='q',toolName='read'),
              message('x','r','assistant','failed attempt',stopReason='error'),
              dict(type='branch_summary',id='prev',fromId='old',summary='previous branch',parentId='x',
                   details=dict(readFiles=['seen','z'],modifiedFiles=['seen'])),
              answer('hidden','prev','hidden response'),edit('end','hidden','hidden',None)]
        self.context_log(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('summary')])) as c:
            result=c.call('rho_navigate_tree',entryId='before',summarize=True,replaceInstructions=True,customInstructions='alternative focus')
            row=result['summaryEntry']
            self.assertEqual(row['details'],dict(readFiles=['z'],modifiedFiles=['seen']))
            self.assertIsNone(row['parentId'])
            self.assertEqual(result['editorText'],'pre-compaction original')
        body,=[pack(r['body']) for r in c.trace if r['type']=='request']
        for included in ('seen','usable checkpoint','edited task','previous branch','alternative focus'):self.assertIn(included,body)
        for hidden in ('pre-compaction original','sensitive body','sensitive result','failed attempt','hidden response','Summarize only this abandoned'):self.assertNotIn(hidden,body)

    def test_branch_summary_limits_combined_reply_before_commit_and_escaped_draft_before_generation(self):
        for key,body,requests in [('combined','x'*(7*1048576),1),('escaped','x'*(8*1048576-32768)+'\x01'*10000,0)]:
            rows=siblings();rows[2]['message']['content']=body
            log=self.context_log(rows,name=key);before=log.read_bytes()
            with self.rpc('--session',key,script=dict(responses=[summary('z'*1153434)],chunk=65536)) as c:
                self.assertEqual(c.call('rho_navigate_tree',entryId='target',summarize=True,label='must not commit',ok=False),'NavigationReplyTooLarge')
                self.assertEqual(c.call('get_entries',since='last'),dict(entries=[],leafId='last'))
            self.assertEqual(len([r for r in c.trace if r['type']=='request']),requests)
            self.assertEqual(before,log.read_bytes())

    def test_branch_summary_charge_only_serialized_content_and_include_instructions_in_budget(self):
        rows=[message('user',None,'user','a'*300000),answer('thinking','user',[dict(type='thinking',thinking='x'*160000)])]
        self.context_log(rows,name='ignored')
        with self.rpc('--session','ignored',script=dict(responses=[summary('ok')])) as c:
            self.assertIn('summaryEntry',c.call('rho_navigate_tree',entryId='user',summarize=True))
        req,=[r['body'] for r in c.trace if r['type']=='request']
        self.assertIn('a'*300000,pack(req));self.assertNotIn('x'*1024,pack(req))
        for key,large,extra in [('checkpoint',[compact('cp','user','cp','x'*1048576)],{}),
                                ('instructions',[],dict(customInstructions='b'*180000))]:
            src=self.context_log([rows[0],*large],name=key);before=src.read_bytes()
            with self.rpc('--session',key,script={}) as c:
                self.assertEqual(c.call('rho_navigate_tree',entryId='user',summarize=True,ok=False,**extra),'BranchSummaryTooLarge')
            self.assertFalse(any(r['type']=='request' for r in c.trace));self.assertEqual(src.read_bytes(),before)

    def test_branch_summary_empty_after_filter_does_not_budget_unused_instructions(self):
        log=self.context_log([answer('target',None,'keep'),answer('thinking','target',[dict(type='thinking',thinking='private')])])
        prior=log.read_bytes()
        with self.rpc('--session','context',script={}) as c:
            result=c.call('rho_navigate_tree',entryId='target',summarize=True,customInstructions='x'*450000)
            self.assertEqual(result,dict(cancelled=False))
            self.assertEqual(c.call('get_entries',since='thinking')['leafId'],'target')
        self.assertEqual(log.read_bytes(),prior);self.assertFalse(any(r['type']=='request' for r in c.trace))

    def test_branch_summary_one_oversized_old_message_does_not_hide_a_short_newer_reply(self):
        rows=[answer('target',None,'target'),message('old','target','user','X'*(8*1048576)),answer('recent','old','recent reply')]
        self.context_log(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('ok')])) as c:
            self.assertIn('summaryEntry',c.call('rho_navigate_tree',entryId='target',summarize=True))
        req,=[pack(r['body']) for r in c.trace if r['type']=='request']
        self.assertIn('recent reply',req);self.assertNotIn('X'*100,req)

    def test_branch_summary_empty_label_deletes_the_original_and_nested_calls_supply_only_paths(self):
        rows=siblings();rows.insert(4,label('mark','dest','target','before'))
        call=dict(type='toolCall',id='q',name='codemode',arguments={})
        rows+=[message('call','last','assistant',[call],stopReason='toolUse'),
               message('result','call','toolResult','do not send',toolCallId='q',toolName='codemode',
                       nestedCalls=dict(calls=[dict(name='write',arguments=dict(path='child',content='not part of result'))]))]
        src=self.context_log(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('ok')])) as c:
            data=c.call('rho_navigate_tree',entryId='target',summarize=True,label='')
            self.assertEqual(data['summaryEntry']['details'],dict(readFiles=[],modifiedFiles=['child']))
            marker=file_rows(src)[-1]
            self.assertEqual((marker['parentId'],marker['targetId']),(data['summaryEntry']['id'],'target'))
            self.assertNotIn('label',marker)
            children=c.call('get_tree')['tree'][0]['children'][0]['children']
            target,=[n for n in children if n['entry']['id']=='target']
            self.assertNotIn('label',target)
        req,=[pack(r['body']) for r in c.trace if r['type']=='request']
        self.assertNotIn('do not send',req);self.assertNotIn('not part of result',req)
        with self.rpc('--session','context') as c:self.assertEqual(c.call('get_tree')['leafId'],marker['id'])

    def test_branch_summary_bad_completion_has_no_commit_and_no_side_effect(self):
        src=self.context_log(siblings());before=src.read_bytes()
        for response,err in [(batch(('write',dict(path='never',content='bad'))),'SummaryToolCall'),
                             (CASES['length'][0],'IncompleteSummary'),(CASES['eof'][0],'IncompleteStream'),(summary(' '),'EmptySummary')]:
            with self.rpc('--session','context','--allow-effects','write',script=dict(responses=[response])) as c:
                self.assertEqual(c.call('rho_navigate_tree',entryId='target',label='not saved',summarize=True,ok=False),err)
                end=c.seen[-2];self.assertEqual(end['type'],'branch_summary_end');self.assertEqual(end['usage']['totalTokens'],12)
                self.assertFalse(any(e['type']=='session_tree' for e in c.seen))
                self.assertEqual(c.call('get_entries',since='last'),dict(entries=[],leafId='last'))
                self.assertEqual(c.call('get_last_assistant_text')['text'],'old progress')
            self.assertFalse((self.wd/'never').exists());self.assertEqual(before,src.read_bytes())

    def test_branch_summary_cancel_returns_old_leaf_without_late_installation(self):
        log=self.context_log(siblings());before=log.read_bytes()
        with Server(['']) as peer,self.rpc('--session','context','--base-url',peer.url,'--model','m') as c:
            key=c.send('rho_navigate_tree',entryId='dest',summarize=True,label='later');c.until('branch_summary_start')
            self.assertTrue(peer.entered.wait(4));state=c.call('get_state')
            self.assertTrue(state['isCompacting'] and state['isNavigating'])
            self.assertEqual(c.call('rho_navigate_tree',entryId='root',ok=False),'Busy')
            c.call('abort')
            end,=[r for r in c.seen if r['type']=='branch_summary_end']
            self.assertTrue(end['aborted'] and end['requestOutcomeUnknown'])
            result,=[r for r in c.seen if r.get('id')==key]
            self.assertEqual(result['data'],dict(cancelled=True,aborted=True))
            self.assertEqual(c.call('get_entries',since='last'),dict(entries=[],leafId='last'))
            self.assertEqual(c.call('rho_navigate_tree',entryId='shared'),dict(cancelled=False))
        self.assertEqual(log.read_bytes(),before);self.assertEqual(len(peer.requests),1)

    def test_branch_summary_options_and_route_are_checked_before_request(self):
        rows=siblings();rows[3]['message'].update(provider='openai',model='other')
        log=self.context_log(rows);before=log.read_bytes()
        with self.rpc('--session','context',script={}) as c:
            for fields,reason in [(dict(customInstructions='what'),'InvalidSummaryOptions'),(dict(summarize=True,replaceInstructions=True),'MissingInstructions'),
                                  (dict(summarize=True),'ExplicitModelRequired')]:
                self.assertEqual(c.call('rho_navigate_tree',entryId='dest',ok=False,**fields),reason)
        self.assertFalse(any(r['type']=='request' for r in c.trace));self.assertEqual(log.read_bytes(),before)
