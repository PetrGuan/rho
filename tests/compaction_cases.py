"""Manual checkpoints: source identity, split turns, failure boundaries and actual summary requests."""
import json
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
        for flags,error in [(('--no-session',),'InMemorySession'),(('--session-id','empty'),'NothingToCompact')]:
            with self.rpc(*flags,script={}) as c:self.assertEqual(c.call('compact',ok=False),error)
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
                self.assertEqual(c.call('get_entries')['leafId'],'a')
                self.assertEqual(c.call('get_last_assistant_text')['text'],'tail only')
            self.assertEqual(len([r for r in c.trace if r['type']=='request']),2)
            self.assertEqual(src.read_bytes(),before);self.assertFalse((self.wd/'never').exists())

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
