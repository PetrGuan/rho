"""Manual checkpoints: source identity, split turns, failure boundaries and actual summary requests."""
import sys
import socket
import subprocess as sp
from rpc_cases import Client
from contract import CASES,Server,batch,pack,stream
from context_cases import compact,edit,message
from session_cases import file_rows
from fork_cases import ask


def answer(key,parent,text,**fields):
    return message(key,parent,'assistant',text,provider='local',model='m',stopReason='stop',**fields)


def summary(text):return stream([dict(content=text)])


def split():
    return [message('early',None,'user','history only'),answer('old','early','history answer'),
            message('u','old','user','prefix only'),answer('a','u','tail only')]


class CompactionCases:
    def prepare_summary(self,rows,keep=1):
        self.manage('--set-settings',pack(dict(compaction=dict(keepRecentTokens=keep))))
        return self.context_log(rows)

    def test_compact_memory_twice_keeps_raw_ids_forks_and_only_the_latest_checkpoint(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        script=dict(responses=list(map(summary,['A','B','history-1','prefix-1','C','history-2','prefix-2','D'])))
        with self.rpc('--no-session','--model','m',script=script) as c:
            ask(c,'first prompt');ask(c,'second prompt')
            initial=c.call('get_entries');saved=c.call('get_messages')
            first=c.call('compact');self.assertEqual(first['firstKeptEntryId'],initial['leafId'])
            self.assertEqual(first['usage']['totalTokens'],24)
            cp1,=c.call('get_entries',since=initial['leafId'])['entries']
            self.assertEqual(cp1['parentId'],initial['leafId']);self.assertEqual(cp1['type'],'compaction')
            for key in ('summary','firstKeptEntryId','tokensBefore','details','usage'):self.assertEqual(cp1[key],first[key])
            self.assertEqual(c.call('compact',ok=False),'AlreadyCompacted')
            first_view=c.call('get_messages');self.assertEqual([m['role'] for m in first_view['messages']],['compactionSummary','assistant'])
            self.assertEqual(c.call('clone'),dict(cancelled=False));self.assertEqual(c.call('get_messages'),first_view)
            ask(c,'third prompt');second=c.call('compact')
            raw=c.call('get_entries');cp2=raw['entries'][-1]
            self.assertEqual(cp2['summary'],second['summary']);self.assertEqual(cp2['firstKeptEntryId'],raw['entries'][-2]['id'])
            self.assertEqual(raw['entries'][:len(initial['entries'])],initial['entries'])
            self.assertEqual([r['parentId'] for r in raw['entries'][1:]],[r['id'] for r in raw['entries'][:-1]])
            self.assertEqual([r['type'] for r in raw['entries'] if r['type']!='message'],['model_change','thinking_level_change','compaction','compaction'])
            self.assertEqual(c.call('get_state')['messageCount'],2)
            self.assertEqual(c.call('clone'),dict(cancelled=False));self.assertEqual(c.call('get_entries'),raw)
            self.assertEqual(c.call('get_messages')['messages'][0]['summary'],second['summary'])
            ask(c,'fourth prompt')
            self.assertEqual(c.call('fork',entryId=cp1['id'],position='at'),dict(cancelled=False))
            self.assertEqual(c.call('get_messages'),first_view)
            self.assertEqual(c.call('fork',entryId=initial['leafId'],position='at'),dict(cancelled=False))
            self.assertEqual(c.call('get_messages'),saved);self.assertEqual(c.call('get_entries'),initial)
            self.assertEqual(c.call('new_session'),dict(cancelled=False));self.assertEqual(c.call('get_state')['messageCount'],0)
        requests=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual(len(requests),8)
        for index in (4,7):
            self.assertEqual(requests[index]['tools'],requests[0]['tools']);self.assertEqual(requests[index]['messages'][0],requests[0]['messages'][0])
            self.assertEqual(sum(m['role']=='system' for m in requests[index]['messages']),1)
        self.assertIn('history-1',pack(requests[4]));self.assertNotIn('first prompt',pack(requests[4:]))
        self.assertIn('history-1',pack(requests[5]));self.assertIn('history-2',pack(requests[-1]));self.assertNotIn('history-1',pack(requests[-1]))
        self.assertFalse(self.logs())

    def test_compact_memory_recovery_keeps_omissions_raw_and_never_executes_a_cut_tool(self):
        from recovery_cases import events
        self.auto_settings(keepRecentTokens=1,maxTokens=1000)
        (self.wd/'example.txt').write_text('from example\n')
        script=dict(responses=[summary('prior'),batch(('bash',dict(command='touch never')),finish='length'),summary('memo'),
                               batch(('read',dict(path='example.txt'))),summary('done')])
        with self.rpc('--no-session','--model','m','--allow-effects','shell',script=script) as c:
            ask(c,'older '*100);ask(c,'new question')
            cp,=events(c,'compaction_end');self.assertTrue(cp['willRetry']);self.assertEqual(len(events(c,'agent_settled')),2)
            raw=c.call('get_entries');rows=raw['entries']
            failed,err=[r for r in rows if r.get('message',{}).get('stopReason')=='length' or r.get('message',{}).get('isError')]
            self.assertEqual([r['targetId'] for r in rows if r['type']=='context_edit'],[failed['id'],err['id']])
            view=c.call('get_messages');self.assertNotIn('touch never',pack(view))
            self.assertEqual([m['role'] for m in view['messages']],['compactionSummary','user','system','assistant','toolResult','assistant'])
            c.call('clone');self.assertEqual(c.call('get_entries'),raw);self.assertEqual(c.call('get_messages'),view)
            self.assertEqual(c.call('get_entries',since=raw['leafId']),dict(entries=[],leafId=raw['leafId']))
            self.assertEqual(c.call('fork',entryId=err['id'],position='at'),dict(cancelled=False))
            self.assertEqual(c.call('get_messages')['messages'][-2:],[failed['message'],err['message']])
            self.assertEqual(failed['message']['content'][0]['argumentsError'],'output truncated')
        requests=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual(len(requests),5);self.assertNotIn('tools',requests[2]);self.assertNotIn('touch never',pack(requests[2:]))
        self.assertEqual(requests[3]['messages'][-1],requests[1]['messages'][-1]);self.assertEqual(requests[4]['messages'][-1]['content'],'from example\n')
        self.assertFalse((self.wd/'never').exists());self.assertFalse(self.logs())

    def test_compact_memory_republishes_a_released_claim_before_settlement(self):
        self.auto_settings()
        for abort in (False,True):self.release_memory_claim(abort)

    def release_memory_claim(self,abort):
        a='A'*65536
        self.script.write_text(pack(dict(history_room=20000,wait_input=a,responses=[summary('good')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_HOLD_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(5)
            try:
                c.call('follow_up',message=a);c.call('prompt',message='start')
                self.assertEqual(parent.recv(1),b'!');c.call('follow_up',message='B')
                self.assertEqual(c.call('clear_queue')['followUp'],['B'])
                if abort:
                    c.call('abort');self.assertTrue(c.seen[-2]['aborted'])
                else:
                    parent.sendall(b'!');end=c.until('agent_settled');self.assertFalse(end['aborted'])
                    self.assertIn('HistoryLimitExceeded',end['errorMessage'])
                self.assertEqual([e['followUp'] for e in c.seen if e['type']=='queue_update'][-3:],[['B'],[],[a]])
                self.assertEqual(c.call('get_state')['pendingMessageCount'],1)
                self.assertEqual(c.call('clear_queue')['followUp'],[a]);c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_compact_memory_post_checkpoint_queue_preflight_remains_cancellable(self):
        from recovery_cases import completion,events
        self.auto_settings(keepRecentTokens=1)
        for extra in (False,True):
            script=dict(wait_input='waiting',responses=[completion('good',9500),summary('memo'),summary('first follow-up')])
            with self.rpc('--no-session',script=script) as c:
                if extra:c.call('follow_up',message='first')
                c.call('follow_up',message='waiting');c.call('prompt',message='start');c.until('compaction_end')
                if extra:c.until('turn_end')
                self.assertTrue(c.call('get_state')['isStreaming']);c.call('abort')
                self.assertEqual([r['aborted'] for r in events(c,'agent_settled')],[True])
                self.assertEqual(c.call('clear_queue')['followUp'],['waiting'])
                self.assertEqual(c.call('get_last_assistant_text')['text'],'first follow-up' if extra else 'good')
            self.assertEqual(sum(r['type']=='request' for r in c.trace),2+int(extra))
        self.assertFalse(self.logs())

    def test_compact_memory_fork_between_omissions_keeps_reused_tool_ids_separate(self):
        self.auto_settings(keepRecentTokens=1,maxTokens=1024)
        (self.wd/'sample').write_text('ok')
        script=dict(responses=[batch(('read',dict(path='sample'))),batch(('read',dict(path='never')),finish='length'),
                               summary('memo'),summary('finished'),summary('resumed')])
        with self.rpc('--no-session','--model','m',script=script) as c:
            ask(c,'history '*300);rows=c.call('get_entries')['entries']
            first,second=[r for r in rows if r['type']=='context_edit']
            self.assertEqual(first['id'],second['parentId']);prefix=rows[:rows.index(first)+1]
            c.call('fork',entryId=first['id'],position='at')
            self.assertEqual(c.call('get_entries')['entries'],prefix)
            self.assertEqual([m['content'][0]['text'] for m in c.call('get_messages')['messages'] if m['role']=='toolResult'],['ok'])
            ask(c,'new question');self.assertEqual(c.call('get_last_assistant_text')['text'],'resumed')
        last=[r['body'] for r in c.trace if r['type']=='request'][-1]
        self.assertEqual([m['tool_call_id'] for m in last['messages'] if m['role']=='tool'],['op-0'])
        self.assertFalse(self.logs())

    def test_compact_memory_truncated_results_stay_raw_but_are_not_in_the_retained_view(self):
        self.auto_settings(enabled=False,keepRecentTokens=1)
        for flags in (('--no-session',),('--session-id','disk')):
            script=dict(responses=[summary('old'),batch(('write',dict(path='never',content='no')),finish='length'),summary('memo')])
            with self.rpc(*flags,'--allow-effects','write',script=script) as c:
                ask(c,'old '*80);ask(c,'new request');c.call('compact')
                rows=c.call('get_entries')['entries']
                self.assertEqual(rows[-2]['message']['role'],'toolResult')
                view=c.call('get_messages')
                self.assertEqual([m['role'] for m in view['messages']],['compactionSummary','user','assistant'])
                self.assertEqual(view['messages'][-1]['stopReason'],'length')
                c.call('clone');self.assertEqual(c.call('get_messages'),view)
            self.assertFalse((self.wd/'never').exists())

    def test_compact_memory_failure_does_not_mutate_the_previous_view_or_drop_input(self):
        from recovery_cases import REFUSED,events
        from transport_cases import endpoint
        self.auto_settings(keepRecentTokens=1)
        def respond(p,i):
            if i==0:p.reply(summary('old'))
            elif i==1:p.reply(REFUSED,400)
            else:self.assertTrue(p.server.release.wait(4));p.reply(CASES['length'][0])
        with endpoint(respond) as srv,self.rpc('--no-session','--model','m','--base-url',srv.url) as c:
            ask(c,'old '*200);c.call('prompt',message='current');c.until('compaction_start')
            before=c.call('get_entries');self.assertEqual(before['entries'][-1]['type'],'context_edit')
            c.call('follow_up',message='queued');srv.release.set();c.until('agent_settled')
            self.assertEqual(events(c,'compaction_end')[0]['errorMessage'],'IncompleteSummary')
            self.assertEqual(c.call('clear_queue')['followUp'],['queued']);self.assertEqual(c.call('get_entries'),before)
            self.assertEqual(c.call('get_messages')['messages'][-1]['role'],'user')
            self.assertEqual(c.call('compact',ok=False),'IncompleteSummary');self.assertEqual(c.call('get_entries'),before)
        self.assertFalse(self.logs())

    def test_compact_history_uses_edited_content_filters_thinking_and_tracks_nested_paths(self):
        cp=dict(compact('cp',None,'cp','earlier summary'),details=dict(readFiles=['old','a'],modifiedFiles=['b']))
        call=dict(type='toolCall',name='read',id='q',arguments=dict(path='a'))
        result=message('r','t','toolResult','type result '+'月'*2200+'truncated suffix',toolName='read',toolCallId='q',
                       nestedCalls=dict(complete=False,calls=[dict(name='edit',arguments=dict(path='a')),
                                    dict(name='read',arguments=dict(path='z')),dict(name='write',argumentsBytes=12345)]))
        rows=[cp,message('first','cp','user','not visible'),edit('e','first','first','visible replacement'),
              message('t','e','assistant',[dict(type='thinking',thinking='private reasoning'),call],stopReason='toolUse'),result,
              answer('a','r','complete',usage=dict(totalTokens=1234)),message('keep','a','user','keep')]
        src=self.prepare_summary(rows);before=src.read_bytes()
        with self.rpc('--session','context','--model','m',script=dict(responses=[summary('handoff'),CASES['read'][1]])) as c:
            data=c.call('compact',customInstructions='focus on files')
            self.assertEqual((data['firstKeptEntryId'],data['tokensBefore']),('keep',1235))
            self.assertEqual(data['details'],dict(readFiles=['old','z'],modifiedFiles=['a','b']))
            self.assertEqual(data['usage']['totalTokens'],12)
            self.assertEqual(data['summary'],'handoff\n\n<read-files>\nold\nz\n</read-files>\n\n<modified-files>\na\nb\n</modified-files>')
            self.assertEqual(c.seen[0],dict(type='compaction_start',reason='manual'))
            self.assertEqual(c.seen[1],dict(type='compaction_end',reason='manual',result=data,willRetry=False,aborted=False))
            self.assertEqual(c.seen[2]['data'],data)
            self.assertTrue(src.read_bytes().startswith(before))
            saved=file_rows(src)[-1]
            self.assertEqual(saved['type'],'compaction');self.assertEqual(saved['parentId'],'keep')
            self.assertEqual(c.call('get_entries',since='keep'),dict(entries=[saved],leafId=saved['id']))
            self.assertEqual(c.call('compact',ok=False),'AlreadyCompacted')
            view=c.call('get_messages')['messages']
            self.assertEqual([m['role'] for m in view],['compactionSummary','user'])
            self.assertEqual(view[0]['summary'],data['summary'])
        req,=[r['body'] for r in c.trace if r['type']=='request']
        self.assertNotIn('tools',req)
        self.assertEqual([m['role'] for m in req['messages']],['system','user'])
        body=req['messages'][1]['content'][0]['text']
        for expected in ('focus on files','earlier summary','visible replacement','read(','tool result truncated'):self.assertIn(expected,body)
        for forbidden in ('private reasoning','not visible','truncated suffix','[User]: keep','stored system'):self.assertNotIn(forbidden,body)
        with self.rpc('--session','context',script=dict(responses=[CASES['read'][1]])) as reopened:
            self.assertEqual(reopened.call('get_messages')['messages'],view)
            ask(reopened,'continue')
        follow,=[r['body'] for r in reopened.trace if r['type']=='request']
        self.assertIn('handoff',pack(follow));self.assertNotIn('earlier summary',pack(follow))
        self.assertNotIn('visible replacement',pack(follow))

    def test_compact_split_turn_generates_distinct_segments_and_combines_usage_once(self):
        src=self.prepare_summary(split())
        with self.rpc('--session','context',script=dict(responses=[summary('H'),summary('P')])) as c:
            data=c.call('compact')
            self.assertEqual(data['summary'],'H\n\n---\n\n**Turn Context (split turn):**\n\nP')
            self.assertEqual(data['firstKeptEntryId'],'a')
            self.assertEqual(data['usage']['totalTokens'],24)
        self.assertEqual(file_rows(src)[-1]['usage'],data['usage'])
        history,prefix=[pack(r['body']) for r in c.trace if r['type']=='request']
        self.assertIn('history only',history);self.assertNotIn('prefix only',history)
        self.assertIn('prefix only',prefix);self.assertNotIn('history only',prefix)
        self.assertNotIn('tail only',history+prefix)

    def test_compact_cut_at_tool_call_not_at_its_result(self):
        op=dict(type='toolCall',name='write',id='q',arguments=dict(path='never',content='never'))
        rows=split()[:-1]+[message('call','u','assistant',[op],stopReason='toolUse'),
              message('r','call','toolResult','large'*100,toolName='write',toolCallId='q')]
        self.prepare_summary(rows)
        with self.rpc('--session','context','--allow-effects','write',script=dict(responses=[summary('H'),summary('P')])) as c:
            self.assertEqual(c.call('compact')['firstKeptEntryId'],'call')
            self.assertEqual([m['role'] for m in c.call('get_messages')['messages']],['compactionSummary','assistant','toolResult'])
        self.assertFalse((self.wd/'never').exists())
        self.assertFalse(any('tools' in r['body'] for r in c.trace if r['type']=='request'))

    def test_compact_rechecks_edited_batch_identity_and_omits_failed_prose(self):
        def op(key):return dict(type='toolCall',id=key,name='read',arguments=dict(path=key))
        def result(key,parent):return message(key,parent,'toolResult',key+' output'+('X'*51200 if key=='secret' else ''),toolName='read',toolCallId=key,isError=key=='b')
        rows=[message('user',None,'user','test'),message('call','user','assistant',[op('a'),op('b'),op('secret'),op('invalid')],stopReason='toolUse'),
              result('b','call'),result('secret','b'),result('a','secret'),result('invalid','a'),
              edit('partial','invalid','call',[op('a'),op('b'),dict(op('invalid'),argumentsError='discarded')]),
              message('failed','partial','assistant','failed text',stopReason='error'),
              message('aborted','failed','assistant','aborted text',stopReason='aborted'),
              message('tail','aborted','user','next')]
        src=self.prepare_summary(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('safe')])) as c:
            result=c.call('compact')
            self.assertEqual(result['details']['readFiles'],['a','b'])
            self.assertLess(result['tokensBefore'],1000)
        req,=[r['body'] for r in c.trace if r['type']=='request']
        text=req['messages'][1]['content'][0]['text']
        for hidden in ('secret','invalid output','failed text','aborted text'):self.assertNotIn(hidden,text)
        for part in ('[id="a"] read(','[id="b"] read(','[Tool result id="b" isError=true]: b output','[Tool result id="a" isError=false]: a output'):
            self.assertIn(part,text)
        self.assertIn(b'secret output',src.read_bytes())

    def test_compact_omitted_tool_suffix_cannot_move_cut_inside_original_batch(self):
        call=dict(type='toolCall',name='read',id='q',arguments=dict(path='never'))
        rows=[message('u',None,'user','ask'),message('t','u','assistant',[call],stopReason='toolUse'),
              message('r','t','toolResult','do not disclose',toolCallId='q',toolName='read'),
              answer('a','r','hidden'),edit('e','a','r',None),edit('f','e','a',None)]
        self.prepare_summary(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('prefix')])) as c:
            data=c.call('compact')
            self.assertEqual(data['firstKeptEntryId'],'t')
            self.assertEqual([m['role'] for m in c.call('get_messages')['messages']],['compactionSummary','assistant'])
        req,=[r['body'] for r in c.trace if r['type']=='request']
        self.assertIn('[User]: ask',pack(req));self.assertNotIn('do not disclose',pack(req))

    def test_compact_filtered_empty_history_does_not_block_a_valid_prefix(self):
        call=dict(type='toolCall',name='read',id='q',arguments=dict(path='hidden path'))
        rows=[message('t',None,'assistant',[call],stopReason='toolUse'),
              message('r','t','toolResult','hidden output',toolCallId='q',toolName='read'),
              compact('cp','r','t','prior'),edit('e','cp','t',[dict(call,argumentsError='hidden error')]),
              message('u','e','user','the question'),answer('last','u','tail')]
        self.prepare_summary(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('prefix')])) as c:
            data=c.call('compact');self.assertEqual(data['usage']['totalTokens'],12)
            self.assertEqual(data['summary'],'prior\n\n---\n\n**Turn Context (split turn):**\n\nprefix')
        req,=[pack(r['body']) for r in c.trace if r['type']=='request']
        self.assertNotIn('hidden',req);self.assertIn('the question',req)

    def test_compact_prefix_only_reuses_checkpoint_files_once(self):
        cp=dict(compact('cp',None,'cp','prior\n\n<read-files>\nx\n</read-files>'),details=dict(readFiles=['x'],modifiedFiles=[]))
        self.prepare_summary([cp,message('u','cp','user','part'),answer('last','u','tail')])
        with self.rpc('--session','context',script=dict(responses=[summary('short')])) as c:
            data=c.call('compact')
            self.assertEqual(data['summary'].count('<read-files>'),1)
            self.assertTrue(data['summary'].startswith('prior\n\n---'))
            self.assertEqual(data['usage']['totalTokens'],12)
        self.assertEqual(len([r for r in c.trace if r['type']=='request']),1)

    def test_compact_recovery_suffix_and_replaced_candidate_are_not_the_same(self):
        for replacement in (True,False):
            rows=split()[:-1]+[message('failed','u','assistant','failure',stopReason='error'),edit('hide','failed','failed',None)]
            if replacement:rows.append(edit('new','hide','u','new input'))
            rows.append(dict(type='custom',id='meta',parentId=rows[-1]['id']))
            self.manage('--set-settings',pack(dict(compaction=dict(keepRecentTokens=1))))
            key='case'+str(replacement);self.context_log(rows,name=key)
            with self.rpc('--session',key,script=dict(responses=[summary('H'),summary('P')])) as c:
                data=c.call('compact')
                self.assertEqual(data['firstKeptEntryId'],'u' if replacement else 'failed')
            req=[pack(r['body']) for r in c.trace if r['type']=='request']
            self.assertEqual(len(req),1 if replacement else 2)
            self.assertNotIn('failure',pack(req));self.assertNotIn('new input',pack(req))
            if not replacement:self.assertIn('prefix only',req[-1])

    def test_compact_short_unsent_and_metadata_only_do_not_request_a_summary(self):
        src=self.prepare_summary([message('u',None,'user','unsent'*100),dict(type='custom_message',id='note',parentId='u',content='temporary'),
                                  edit('hide','note','note',None),dict(type='custom',id='meta',parentId='hide')])
        before=src.read_bytes()
        with self.rpc('--session','context',script={}) as c:
            self.assertEqual(c.call('compact',ok=False),'NothingToCompact')
        self.assertFalse(any(r['type']=='request' for r in c.trace));self.assertEqual(src.read_bytes(),before)
        for flags in [('--no-session',),('--session-id','empty')]:
            with self.rpc(*flags,script={}) as c:self.assertEqual(c.call('compact',ok=False),'NothingToCompact')
            self.assertFalse(any(r['type']=='request' for r in c.trace))
        for bad in [0,-1,True,'1',1<<32]:
            self.assertIn('settings',self.manage('--set-settings',pack(dict(compaction=dict(keepRecentTokens=bad))),fail=True))

    def test_compact_incomplete_failed_empty_or_tool_summary_does_not_commit(self):
        src=self.prepare_summary(split());before=src.read_bytes()
        for resp,reason in [(CASES['length'][0],'IncompleteSummary'),(CASES['eof'][0],'IncompleteStream'),
                            (summary('   '),'EmptySummary'),(batch(('bash',dict(command='touch never'))),'SummaryToolCall')]:
            with self.rpc('--session','context','--allow-effects','shell',script=dict(responses=[summary('first'),resp])) as c:
                self.assertEqual(c.call('compact',ok=False),reason)
                self.assertEqual([e['type'] for e in c.seen],['compaction_start','compaction_end','response'])
                self.assertEqual(c.seen[1]['errorMessage'],reason)
                self.assertEqual(c.seen[1]['usage']['totalTokens'],24)
                self.assertEqual(c.call('get_entries')['leafId'],'a')
                self.assertEqual(c.call('get_last_assistant_text')['text'],'tail only')
            self.assertEqual(len([r for r in c.trace if r['type']=='request']),2)
            self.assertEqual(src.read_bytes(),before);self.assertFalse((self.wd/'never').exists())

    def test_compact_metadata_before_a_new_turn_does_not_bill_a_prefix(self):
        rows=split()+[dict(type='session_info',id='name',parentId='a',name='title'),message('u3','name','user','next')]
        self.prepare_summary(rows)
        with self.rpc('--session','context',script=dict(responses=[summary('all history')])) as c:
            result=c.call('compact')
            self.assertEqual((result['firstKeptEntryId'],result['summary']),('name','all history'))
            self.assertEqual(result['usage']['totalTokens'],12)
        request,=[r['body'] for r in c.trace if r['type']=='request']
        for text in ('history only','prefix only','tail only'):self.assertIn(text,pack(request))
        self.assertNotIn('[User]: next',pack(request))

    def test_compact_reasoning_only_usage_is_not_a_total(self):
        self.prepare_summary(split()[:3])
        def data(obj):return 'data: '+pack(obj)+'\n\n'
        usage=data(dict(choices=[],usage=dict(completion_tokens_details=dict(reasoning_tokens=7))))
        text=data(dict(choices=[dict(delta=dict(content='summary'),finish_reason='stop')]))
        with self.rpc('--session','context',script=dict(responses=[text+usage+'data: [DONE]\n\n',summary('answer').replace('data: [DONE]',usage+'data: [DONE]')])) as c:
            reported=c.call('compact')['usage']
            self.assertEqual((reported['reasoning'],reported['totalTokens']),(7,0))
            ask(c,'again')
            later=c.call('get_messages')['messages'][-1]['usage']
            self.assertEqual((later['reasoning'],later['totalTokens']),(7,12))

    def test_compact_filtered_terminal_counts_final_usage_and_does_not_claim_transport_loss(self):
        src=self.prepare_summary(split());before=src.read_bytes()
        filtered=stream([dict(content='filtered')],'content_filter').replace('data: [DONE]',
              'data: '+pack(dict(choices=[],usage=dict(prompt_tokens=20,completion_tokens=10,total_tokens=30)))+'\r\n\r\ndata: [DONE]')
        for tail in (filtered,filtered.split('data: [DONE]')[0].rstrip()):
            with Server([summary('first'),tail]) as peer,self.rpc('--session','context','--model','m','--base-url',peer.url) as c:
                self.assertEqual(c.call('compact',ok=False),'InvalidFinishReason')
                end=c.seen[-2]
                self.assertEqual((end['type'],end['usage']['totalTokens']),('compaction_end',42))
                self.assertNotIn('requestOutcomeUnknown',end)
            self.assertEqual(len(peer.requests),2);self.assertEqual(src.read_bytes(),before)

    def test_compact_late_abort_waits_for_commit_while_state_remains_readable(self):
        src=self.prepare_summary(split())
        self.script.write_text(pack(dict(responses=[summary('H'),summary('P')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session','context'],cwd=self.wd,
                 env=dict(self.env,RHO_TEST_CHECKPOINT_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                 stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            client=Client(proc);parent.settimeout(4)
            try:
                key=client.send('compact');client.until('compaction_start')
                self.assertEqual(parent.recv(1),b'!')
                self.assertEqual(file_rows(src)[-1]['type'],'compaction')
                stop=client.send('abort')
                state=client.call('get_state')
                self.assertTrue(state['isCompacting']);self.assertEqual(state['messageCount'],4)
                self.assertFalse(any(r.get('id')==stop for r in client.seen))
                parent.sendall(b'!')
                self.assertFalse(client.until('compaction_end')['aborted'])
                self.assertTrue(client.until('response',key)['success'])
                self.assertTrue(client.until('response',stop)['success'])
                self.assertEqual(client.call('get_state')['messageCount'],2)
                client.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_compact_write_failure_keeps_raw_prefix_and_reports_usage(self):
        log=self.prepare_summary(split());before=log.read_bytes()
        restrict=('import os,resource,signal,sys;signal.signal(signal.SIGXFSZ,signal.SIG_IGN);'
                  'resource.setrlimit(resource.RLIMIT_FSIZE,(32,32));os.execv(sys.argv[1],sys.argv[1:])')
        with Server([summary('H'),summary('P')]) as peer,sp.Popen([sys.executable,'-I','-S','-c',restrict,self.app,
                '--mode','rpc','--session','context','--model','m','--base-url',peer.url],
                cwd=self.wd,env=self.env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            client=Client(proc)
            try:
                self.assertEqual(client.call('compact',ok=False),'SessionWriteOutcomeUnknown')
                self.assertEqual(client.seen[-2]['usage']['totalTokens'],24)
                self.assertNotIn('result',client.seen[-2]);client.finish(1)
                self.assertIn(b'save not confirmed',proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()
        self.assertTrue(log.read_bytes().startswith(before));self.assertEqual(len(peer.requests),2)

    def test_compact_abort_releases_slot_and_keeps_existing_queue(self):
        src=self.prepare_summary(split());before=src.read_bytes()
        with Server(['']) as peer,self.rpc('--session','context','--model','m','--base-url',peer.url) as c:
            c.call('follow_up',message='held')
            self.assertEqual(c.call('compact',ok=False),'Busy')
            self.assertEqual(c.call('clear_queue')['followUp'],['held'])
            key=c.send('compact');c.until('compaction_start');self.assertTrue(peer.entered.wait(4))
            state=c.call('get_state');self.assertTrue(state['isCompacting']);self.assertFalse(state['isStreaming'])
            self.assertEqual(c.call('new_session',ok=False),'Busy')
            self.assertEqual(c.call('prompt',message='next',ok=False),'Busy')
            c.call('abort')
            end,=[e for e in c.seen if e['type']=='compaction_end']
            self.assertTrue(end['aborted'] and end['requestOutcomeUnknown'])
            self.assertTrue(any(e.get('id')==key and not e['success'] for e in c.seen))
            self.assertFalse(c.call('get_state')['isCompacting'])
        self.assertEqual(before,src.read_bytes());self.assertEqual(len(peer.requests),1)
