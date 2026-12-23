"""Explicit opt-in: pressure, omission, fresh projection and bounded continuation."""
import json
import os
import select
import socket
import subprocess as sp
from compaction_cases import summary,answer
from context_cases import compact,edit,message
from contract import batch,pack
from rpc_cases import Client
from session_cases import file_rows
from transport_cases import endpoint


def completion(text,used=8,output=4,finish='stop',cached=0):
    usage=dict(prompt_tokens=used,prompt_tokens_details=dict(cached_tokens=cached))
    if output is not None:usage['completion_tokens']=output
    return 'data: '+pack(dict(choices=[dict(delta=dict(content=text),finish_reason=finish)],usage=usage))+'\n\ndata: [DONE]\n\n'


REFUSED=pack(dict(error=dict(code='context_length_exceeded',message='private refusal body')))


def events(c,kind):return [e for e in c.seen if e['type']==kind]


class RecoveryCases:
    def auto_settings(self,**options):
        policy=dict(enabled=True,contextWindow=10000,keepRecentTokens=8,reserveTokens=1000)
        self.manage('--set-settings',pack(dict(compaction={**policy,**options})))

    def measured(self,**usage):
        # Restore the exact launch projection (including cwd) rather than inventing a key.
        if not hasattr(self,'context_key'):
            with self.rpc('--model','m',script=dict(responses=[summary('sample')])) as c:
                c.call('prompt',message='sample');c.until('agent_settled')
                self.context_key=c.call('get_messages')['messages'][-1]['usage']['contextKey']
        return dict(usage,contextKey=self.context_key)

    def recovery_log(self,name='context',tail=()):
        return self.context_log([message('old',None,'user','old material '*40),answer('a','old','prior reply'),
                                 message('tail','a','user','retained text '*6),*tail],name)

    def test_auto_settings_scoped_off_by_default_and_rpc_switch_does_not_persist(self):
        self.manage('--approve','--set-project-settings',pack(dict(compaction=dict(enabled=True,contextWindow=10,maxTokens=1))))
        self.recovery_log()
        with self.rpc('--session','context','--model','m','--approve',script=dict(responses=[completion('done',200000)])) as c:
            self.assertFalse(c.call('get_state')['autoCompactionEnabled'])
            c.call('prompt',message='new');c.until('agent_settled')
            self.assertFalse(events(c,'compaction_start'))
            self.assertEqual(c.call('set_auto_compaction',enabled='yes',ok=False),'InvalidCompactionSettings')
            c.call('set_auto_compaction',enabled=True);self.assertTrue(c.call('get_state')['autoCompactionEnabled'])
        request,=[r['body'] for r in c.trace if r['type']=='request'];self.assertNotIn('max_tokens',request)
        with self.rpc('--session','context') as c:self.assertFalse(c.call('get_state')['autoCompactionEnabled'])
        self.auto_settings()
        for bad in (dict(enabled=1),dict(keepRecentTokens=9000),dict(reserveTokens=10000),dict(maxTokens=0),dict(contextWindow=1<<32)):
            self.assertIn('settings',self.manage('--set-settings',pack(dict(compaction=bad)),fail=True))
        self.manage('--set-settings',pack(dict(compaction=dict(reserveTokens=12))))
        with self.rpc('--no-session') as c:
            self.assertTrue(c.call('get_state')['autoCompactionEnabled'])
            c.call('set_auto_compaction',enabled=False)
            self.assertFalse(c.call('get_state')['autoCompactionEnabled'])

    def test_auto_threshold_and_silent_overflow_keep_success_without_ever_resubmitting_it(self):
        self.auto_settings()
        for used,reason in ((9000,None),(9001,'threshold'),(10000,'threshold'),(10001,'overflow')):
            key='usage'+str(used);log=self.recovery_log(key)
            with self.rpc('--session',key,'--model','m',script=dict(responses=[completion('yes',used,0,cached=100),summary('memo')])) as c:
                c.call('prompt',message='new');self.assertFalse(c.until('agent_settled')['aborted'])
                self.assertEqual(len(events(c,'agent_start')),1)
                self.assertFalse(events(c,'entry_appended'))
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],[reason] if reason else [])
                if reason:
                    end,=events(c,'compaction_end');self.assertFalse(end['aborted'] or end['willRetry'])
                    self.assertEqual(end['result']['tokensBefore'],used)
                    self.assertEqual(file_rows(log)[-1]['type'],'compaction')
                    self.assertEqual(c.call('get_last_assistant_text'),dict(text='yes'))
            calls=[r['body'] for r in c.trace if r['type']=='request']
            self.assertEqual(len(calls),1+int(reason is not None))
            if reason:self.assertNotIn('tools',calls[1])

    def test_auto_print_preserves_answer_after_compaction_replaces_history(self):
        self.auto_settings();self.recovery_log()
        with endpoint(lambda p,i:p.reply(summary('memo') if i else completion('real answer',11000))) as srv:
            result=self.transport('--session','context','--model','m','--base-url',srv.url,'-p','question')
            self.assertEqual((result.returncode,result.stdout,result.stderr),(0,b'real answer\n',b''))
            self.assertEqual(len(srv.requests),2)

    def test_auto_typed_rejection_recovers_once_and_never_sends_the_hidden_attempt(self):
        self.auto_settings();self.retry_settings();log=self.recovery_log()
        def respond(peer,i):
            if i==1:peer.reply(summary('checkpoint'));return
            peer.reply(REFUSED,400)
        with endpoint(respond) as srv,self.rpc('--session','context','--model','m','--base-url',srv.url) as c:
            c.call('prompt',message='ask');c.until('agent_settled')
            self.assertEqual(len(srv.requests),3)
            before,short,after=srv.requests
            self.assertEqual(before['tools'],after['tools']);self.assertEqual(before['messages'][0],after['messages'][0])
            self.assertNotIn('tools',short);self.assertIn('old material',pack(short));self.assertNotIn('ask',pack(short))
            self.assertNotIn('old material',pack(after));self.assertIn('checkpoint',pack(after));self.assertNotIn('ContextLengthExceeded',pack(after))
            self.assertEqual(after['messages'][-1]['content'][0]['text'],'ask')
            self.assertEqual(len(events(c,'auto_retry_start')),0)
            self.assertEqual(len(events(c,'compaction_start')),1)
            one,two=events(c,'compaction_end');self.assertTrue(one['willRetry']);self.assertFalse(two['willRetry']);self.assertIn('one compact',two['errorMessage'])
            self.assertEqual(len(events(c,'agent_settled')),1);self.assertEqual(len(events(c,'agent_start')),2)
            raw=c.call('get_entries')['entries'];self.assertEqual(raw,file_rows(log)[1:])
            failures=[r for r in raw if r.get('message',{}).get('errorMessage')=='ContextLengthExceeded']
            self.assertEqual(len(failures),2)
            self.assertEqual([r['targetId'] for r in raw if r['type']=='context_edit'],[failures[0]['id']])
            self.assertEqual(sum(m.get('errorMessage')=='ContextLengthExceeded' for m in c.call('get_messages')['messages']),1)
        self.assertNotIn('private refusal body',pack(c.seen)+log.read_text()+pack(srv.requests))

    def test_auto_rejects_text_ambiguous_status_partial_and_oversized_error_bodies(self):
        self.auto_settings()
        wrong=pack(dict(error=dict(message='context_length_exceeded')))
        for n,(code,body) in enumerate([(400,wrong),(400,REFUSED+'!'),(400,' '*8192+REFUSED),(503,REFUSED),
                (400,pack(dict(error=dict(code='context_length_exceeded'),choices=[]))),
                (200,'data: '+REFUSED+'\n\n'),(400,None)]):
            key='wrong'+str(n);log=self.recovery_log(key)
            def respond(peer,i):
                if body is not None:peer.reply(body,code);return
                peer.headers_for(code,len(REFUSED)+1);peer.wfile.write(REFUSED.encode())
            with endpoint(respond) as srv,self.rpc('--session',key,'--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='ask');c.until('agent_settled')
                self.assertFalse(events(c,'compaction_start') or events(c,'entry_appended'))
            self.assertEqual(len(srv.requests),1);self.assertNotIn('private refusal body',log.read_text()+pack(c.seen))

    def test_auto_recoverable_length_uses_original_limit_and_tool_batch_is_never_executed(self):
        self.auto_settings(maxTokens=8000);log=self.recovery_log()
        def respond(peer,i):
            if i==0:
                cap=peer.server.requests[i]['max_tokens'];self.assertGreater(cap,0);self.assertLess(cap,8000)
                truncated=batch(('bash',dict(command='touch never')),finish='length').replace('"completion_tokens":4','"completion_tokens":'+str(cap))
                peer.reply(truncated)
            else:peer.reply(summary('memo' if i==1 else 'ok'))
        with endpoint(respond) as srv,self.rpc('--session','context','--model','m','--base-url',srv.url,'--allow-effects','shell') as c:
            c.call('prompt',message='ask');c.until('agent_settled')
            self.assertEqual(c.call('get_last_assistant_text'),dict(text='ok'))
            self.assertFalse((self.wd/'never').exists());self.assertEqual(len(srv.requests),3)
            self.assertNotIn('touch never',pack(srv.requests[1:]));self.assertNotIn('op-0',pack(srv.requests[1:]))
            raw=file_rows(log);failed,result=[r for r in raw if r.get('message',{}).get('role')=='toolResult' or r.get('message',{}).get('stopReason')=='length']
            self.assertEqual(failed['message']['rawStopReason'],'length');self.assertTrue(result['message']['isError'])
            self.assertEqual([r['targetId'] for r in raw if r['type']=='context_edit'],[failed['id'],result['id']])
            self.assertEqual(len(events(c,'compaction_start')),1)
        with self.rpc('--session','context') as c:
            self.assertNotIn('op-0',pack(c.call('get_messages')))
            self.assertEqual(c.call('get_last_assistant_text'),dict(text='ok'))

    def test_auto_length_exact_limit_missing_usage_and_ninety_nine_percent(self):
        for n,(used,output,limit,expected) in enumerate(((9899,0,None,False),(9900,0,None,True),(10000,None,1000,False),(8,1000,1000,False),(8,999,1000,True))):
            self.auto_settings(**(dict(maxTokens=limit) if limit else {}))
            key='length'+str(n);self.recovery_log(key)
            with self.rpc('--session',key,'--model','m',script=dict(responses=[completion('part',used,output,'length',100 if used>100 else 0),summary('memo'),summary('ok')])) as c:
                c.call('prompt',message='ask');c.until('agent_settled')
                self.assertEqual([e['willRetry'] for e in events(c,'compaction_end')],[True] if expected else [False] if n==0 else [])
            self.assertEqual(sum(r['type']=='request' for r in c.trace),3 if expected else 2 if n==0 else 1)

    def test_auto_tool_results_survive_once_and_recovery_does_not_start_a_refusal_loop(self):
        self.auto_settings();self.retry_settings()
        for i,code in enumerate((200,429)):
            key=f'command-{i}';self.recovery_log(key)
            def respond(p,n):
                if n==0:p.reply(batch(('bash',dict(command='echo once >> marks;echo previous-result'))))
                elif n==1:p.reply(REFUSED,400)
                elif n==2:p.reply(summary('checkpoint'))
                elif n==3:p.reply(summary('prefix'))
                elif n==4:p.reply(summary('done'),code)
                else:self.fail('extra request')
            with endpoint(respond) as srv,self.rpc('--session',key,'--model','m','--allow-effects','shell','--base-url',srv.url) as c:
                c.call('prompt',message='act');c.until('agent_settled')
                self.assertFalse(events(c,'auto_retry_start'))
                self.assertEqual(len(events(c,'tool_execution_end')),1)
            self.assertEqual(len(srv.requests),5);self.assertEqual((self.wd/'marks').read_text(),'once\n'*(i+1))
            self.assertTrue(all('tools' not in r for r in srv.requests[2:4]))
            for r in (srv.requests[1],srv.requests[4]):
                result,=[m for m in r['messages'] if m['role']=='tool']
                self.assertEqual((result['tool_call_id'],result['content']),('op-0','previous-result\n'))

    def test_auto_threshold_queued_steer_and_followup_are_new_inputs_not_retries(self):
        self.auto_settings();self.recovery_log()
        def respond(peer,i):
            if i==1:self.assertTrue(peer.server.release.wait(5))
            peer.reply([completion('answer',9500),summary('memo'),summary('steered'),summary('done')][i])
        with endpoint(respond) as srv,self.rpc('--session','context','--model','m','--base-url',srv.url) as c:
            c.call('prompt',message='first');c.until('compaction_start')
            state=c.call('get_state');self.assertTrue(state['isCompacting'] and state['autoCompactionEnabled'])
            self.assertEqual(c.call('set_auto_compaction',enabled=False,ok=False),'Busy')
            self.assertEqual(c.call('prompt',message='oops',ok=False),'Busy')
            for behavior in ('steer','followUp'):
                self.assertEqual(c.call('prompt',message=behavior,streamingBehavior=behavior),dict(disposition='queued'))
            srv.release.set();c.until('agent_settled')
            self.assertEqual([e['willRetry'] for e in events(c,'compaction_end')],[False])
            self.assertEqual(c.call('get_state')['pendingMessageCount'],0)
        self.assertEqual(len(srv.requests),4)
        self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in srv.requests[2:]],['steer','followUp'])
        self.assertNotIn('oops',pack(srv.requests))

    def test_auto_failed_or_cancelled_recovery_retains_omission_and_pending_input(self):
        self.auto_settings();self.retry_settings()
        for n,mode in enumerate(('abort','incomplete','refused','tool')):
            key='fail'+str(n);log=self.recovery_log(key)
            def respond(peer,i):
                if not i:peer.reply(REFUSED,400);return
                if mode=='abort':peer.server.release.wait(5);return
                self.assertTrue(peer.server.release.wait(5))
                if mode=='refused':peer.reply(REFUSED,429)
                elif mode=='tool':peer.reply(batch(('bash',dict(command='touch never'))))
                else:peer.reply(completion('bad',8,1,'length'))
            with endpoint(respond) as srv,self.rpc('--session',key,'--model','m','--allow-effects','shell','--base-url',srv.url) as c:
                c.call('prompt',message='ask');c.until('compaction_start')
                c.call('follow_up',message='pending')
                if mode=='abort':c.call('abort');srv.release.set()
                else:srv.release.set();c.until('agent_settled')
                end,=events(c,'compaction_end');self.assertFalse(end['willRetry']);self.assertEqual(end['aborted'],mode=='abort')
                self.assertEqual(len(events(c,'agent_settled')),1)
                self.assertEqual(c.call('clear_queue'),dict(steering=[],followUp=['pending']))
                self.assertNotIn('ContextLengthExceeded',pack(c.call('get_messages')))
                self.assertEqual(file_rows(log)[-1]['type'],'context_edit')
                self.assertFalse((self.wd/'never').exists());self.assertFalse(events(c,'auto_retry_start'))
            self.assertLessEqual(len(srv.requests),2)

    def test_auto_stale_usage_not_recovered_and_valid_pre_prompt_threshold_excludes_new_input(self):
        self.auto_settings()
        old=answer('history','tail','old answer',usage=self.measured(input=19996,output=4,totalTokens=20000))
        for n,tail in enumerate(([old,edit('e','history','old','replacement')],
                [old,compact('cp','history','tail','prior'),message('keep','cp','user','recent')],
                [dict(old,message=dict(old['message'],model='other'))],
                [dict(old,message=dict(old['message'],stopReason='length',usage=dict(input=2,output=1)))],
                [old])):
            key='stale'+str(n);self.recovery_log(key,tail)
            with self.rpc('--session',key,'--model','m',script=dict(responses=[summary('H'),summary('P'),summary('final')])) as c:
                c.call('prompt',message='pending original');c.until('agent_settled')
                self.assertFalse(events(c,'entry_appended'))
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'] if n==4 else [])
            requests=[r['body'] for r in c.trace if r['type']=='request']
            self.assertIn('pending original',pack(requests[-1]));self.assertNotIn('pending original',pack(requests[:-1]))
            self.assertEqual(len(requests),2 if n==4 else 1)

    def test_auto_recovery_cannot_summarize_away_a_new_image_and_prompt(self):
        self.auto_settings();self.recovery_log()
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC')
        for args,count in ((['--session','context'],3),(['--session-id','empty'],1)):
            def respond(p,i):
                if i==0:p.reply(REFUSED,400)
                else:p.reply(summary('memo' if i==1 else 'done'))
            with endpoint(respond) as srv,self.rpc(*args,'--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='analyze the attached diagram '+('x'*100),images=[image]);c.until('agent_settled')
                self.assertEqual(len(srv.requests),count)
                if count==1:self.assertFalse(events(c,'compaction_start'));continue
                self.assertEqual(srv.requests[-1]['messages'][-1],srv.requests[0]['messages'][-1])
                self.assertIn(image['data'],pack(srv.requests[-1]))
                self.assertNotIn('analyze the attached',pack(srv.requests[1]))

    def test_auto_preparation_size_limit_preserves_success_and_keeps_rpc_alive(self):
        self.auto_settings(contextWindow=8000000)
        text='X'*(4*1024*1024)
        for mode in ('print','rpc'):
            log=self.context_log([message('one',None,'user',text),answer('two','one',text),message('tail','two','user','recent '*8)],mode)
            with endpoint(lambda p,i:p.reply(completion('real',8000001))) as srv:
                flags=['--session',mode,'--model','m','--base-url',srv.url]
                if mode=='rpc':
                    with self.rpc(*flags) as c:
                        c.call('prompt',message='ask');c.until('agent_settled')
                        self.assertEqual(c.call('get_last_assistant_text'),dict(text='real'))
                        self.assertEqual(events(c,'compaction_end')[0]['errorMessage'],'SummaryInputTooLarge')
                else:
                    result=self.transport(*flags,'-p','ask')
                    self.assertEqual((result.returncode,result.stdout),(0,b'real\n'))
                    self.assertIn(b'SummaryInputTooLarge',result.stderr)
                self.assertEqual(len(srv.requests),1)
            self.assertEqual(file_rows(log)[-1]['message']['stopReason'],'stop')

    def test_auto_partial_completion_does_not_erase_large_prompt_or_become_a_future_anchor(self):
        self.auto_settings();log=self.recovery_log()
        raw='data: '+pack(dict(choices=[dict(delta=dict(content='answer'),finish_reason='stop')],usage=dict(completion_tokens=10)))+'\n\n'
        with self.rpc('--session','context','--model','m',script=dict(responses=[raw,completion('partial',8,4,'length')])) as c:
            c.call('prompt',message='x'*38000);c.until('agent_settled')
            self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
            self.assertEqual(events(c,'compaction_end')[0]['errorMessage'],'IncompleteSummary')
        usage=file_rows(log)[-1]['message']['usage'];self.assertTrue(usage['contextIncomplete']);self.assertEqual(usage['output'],10)
        with self.rpc('--session','context','--model','m',script=dict(responses=[summary('summary'),summary('done')])) as c:
            self.assertEqual(c.call('get_messages')['messages'][-1]['usage'],usage)
            c.call('prompt',message='another');c.until('agent_settled')
            self.assertEqual(events(c,'compaction_end')[0]['reason'],'threshold')
            self.assertGreater(events(c,'compaction_end')[0]['result']['tokensBefore'],9500)
        self.assertNotIn('another',pack([r['body'] for r in c.trace if r['type']=='request'][0]))

    def test_auto_threshold_after_tool_results_checks_before_continuing(self):
        self.auto_settings();self.recovery_log()
        (self.wd/'large').write_text('x'*40000)
        with self.rpc('--session','context','--model','m',script=dict(responses=[batch(('read',dict(path='large'))),summary('memo'),summary('prefix'),summary('done')])) as c:
            c.call('prompt',message='read');c.until('agent_settled')
            self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
            self.assertFalse(events(c,'compaction_end')[0]['willRetry'])
            self.assertEqual(len(events(c,'tool_execution_end')),1)
            self.assertEqual(c.call('get_last_assistant_text')['text'],'done')
        before,h,prefix,after=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual(after['tools'],before['tools']);self.assertNotIn('tools',h);self.assertNotIn('tools',prefix)
        self.assertEqual(after['messages'][-2]['tool_calls'][0]['id'],after['messages'][-1]['tool_call_id'])
        self.assertEqual(after['messages'][-1]['content'],'x'*40000)

    def test_auto_successful_recovery_tool_followup_has_its_own_refusal_budget(self):
        self.auto_settings();self.retry_settings();self.recovery_log()
        def respond(p,n):
            if n==0:p.reply(REFUSED,400)
            elif n==1:p.reply(summary('memo'))
            elif n==2:p.reply(batch(('bash',dict(command='echo once >> marks'))))
            elif n==3:p.reply('rejected',429)
            else:p.reply(summary('done'))
        with endpoint(respond) as srv,self.rpc('--session','context','--allow-effects','shell','--model','m','--base-url',srv.url) as c:
            c.call('prompt',message='go');c.until('agent_settled')
            self.assertEqual([e['success'] for e in events(c,'auto_retry_end')],[True])
            self.assertEqual(len(srv.requests),5);self.assertEqual(srv.requests[3],srv.requests[4])
        self.assertEqual((self.wd/'marks').read_text(),'once\n')

    def test_auto_blocked_images_cost_one_placeholder_not_four_attachments(self):
        self.auto_settings(contextWindow=4096,reserveTokens=512,keepRecentTokens=8,maxTokens=1024);self.recovery_log()
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC')
        with self.rpc('--session','context','--model','m','--block-images',script=dict(responses=[completion('part',60,12,'length'),summary('memo'),summary('done')])) as c:
            c.call('prompt',message='photo',images=[image]*4);c.until('agent_settled')
            end,=events(c,'compaction_end');self.assertTrue(end['willRetry'])
            self.assertLess(end['result']['tokensBefore'],4096);self.assertLess(end['result']['estimatedTokensAfter'],4096)
            self.assertEqual(pack(c.call('get_messages')).count(image['data']),4)
        first,short,after=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual(first['max_tokens'],1024);self.assertEqual(first['messages'][-1],after['messages'][-1]);self.assertNotIn(image['data'],pack([first,short,after]))
        self.assertEqual(pack(first).count('Image reading is disabled.'),1)

    def test_auto_old_image_usage_cannot_erase_newly_visible_attachments(self):
        self.auto_settings(contextWindow=4096,reserveTokens=512,keepRecentTokens=8,maxTokens=1024);log=self.recovery_log()
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC')
        with self.rpc('--session','context','--model','m','--block-images',script=dict(responses=[completion('answer',100)])) as c:
            c.call('prompt',message='photo',images=[image]*4);c.until('agent_settled')
            self.assertFalse(events(c,'compaction_start'))
        saved=file_rows(log)[-1]['message']['usage']
        with self.rpc('--session','context','--model','m',script=dict(responses=[summary('memo'),summary('done')])) as c:
            c.call('prompt',message='more');c.until('agent_settled')
            self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
            self.assertGreater(events(c,'compaction_end')[0]['result']['tokensBefore'],4800)
        self.assertEqual(saved['imageProjection'],'blocked')
        self.assertEqual([r['body'] for r in c.trace if r['type']=='request'][-1]['max_tokens'],1)

    def test_auto_dropped_foreign_thinking_cannot_fund_a_larger_retry(self):
        self.auto_settings(keepRecentTokens=1,maxTokens=1024)
        for key,model,signature in (('foreign','other','reasoning_content'),('invalid','m','not-a-field')):
            old=message('a','u','assistant',[dict(type='thinking',thinking='x'*4000,thinkingSignature=signature),dict(type='text',text='OK')],
                        provider='local',api='openai-completions',model=model,stopReason='stop')
            self.context_log([message('u',None,'user','go'),old],key)
            with self.rpc('--session',key,'--model','m',script=dict(responses=[completion('part',100,10,'length'),summary('larger than OK'),summary('extra')])) as c:
                c.call('prompt',message='question');c.until('agent_settled')
                end,=events(c,'compaction_end');self.assertFalse(end['willRetry']);self.assertEqual(end['errorMessage'],'ContextNotReduced')
            calls=[r['body'] for r in c.trace if r['type']=='request'];self.assertEqual(len(calls),2);self.assertNotIn('x'*100,pack(calls))

    def test_auto_pre_prompt_checkpoint_reserves_queued_inputs_metadata_and_answer(self):
        self.auto_settings()
        for i,(n,steer,meta,ok) in enumerate(((3,False,False,False),(4,False,False,True),(4,True,False,False),(5,True,True,False),(6,True,True,True))):
            key='capacity-'+str(i)
            log=self.recovery_log(key,[answer('last','tail','answer',usage=self.measured(totalTokens=9500),thinkingLevel='off')])
            self.reserve_log_rows(log,n);before=log.read_bytes()
            with self.rpc('--session',key,'--model','m',*(['--name','named'] if meta else []),script=dict(responses=[summary('memo'),summary('done')])) as c:
                if steer:c.call('steer',message='early')
                c.call('prompt',message='ask');end=c.until('agent_settled')
                if ok:
                    self.assertFalse(end['aborted']);self.assertEqual(c.call('get_last_assistant_text')['text'],'done')
                else:
                    self.assertEqual(end['error'],'HistoryLimitExceeded');self.assertEqual(log.read_bytes(),before)
                    self.assertEqual(c.call('clear_queue')['steering'],['early'] if steer else [])
            self.assertEqual(sum(e['type']=='request' for e in c.trace),2 if ok else 0)

    def test_auto_small_window_does_not_clamp_a_fresh_request_to_one_token(self):
        self.auto_settings(contextWindow=4096,reserveTokens=512,keepRecentTokens=512,maxTokens=1024)
        with self.rpc('--no-tools','--model','m',script=dict(responses=[completion('done')])) as c:
            c.call('prompt',message='hello');c.until('agent_settled')
        req,=[r['body'] for r in c.trace if r['type']=='request'];self.assertEqual(req['max_tokens'],1024)

    def test_auto_larger_summary_never_retries_the_same_oversized_context(self):
        self.auto_settings();log=self.recovery_log()
        def respond(p,i):
            if not i:p.reply(REFUSED,400)
            else:p.reply(summary('even larger '*400))
        with endpoint(respond) as srv,self.rpc('--session','context','--model','m','--base-url',srv.url) as c:
            c.call('prompt',message='original');c.until('agent_settled')
            end,=events(c,'compaction_end');self.assertFalse(end['willRetry'])
            self.assertEqual(end['errorMessage'],'ContextNotReduced')
            self.assertEqual(file_rows(log)[-1]['type'],'context_edit')
        self.assertEqual(len(srv.requests),2)

    def test_auto_legacy_zero_input_and_null_input_cannot_anchor_estimates(self):
        self.auto_settings()
        for i,usage in enumerate((dict(input=10,output=0,totalTokens=10),dict(input=0,output=10,totalTokens=10),dict(input=None,output=10))):
            key='legacy'+str(i)
            self.recovery_log(key,[message('large','tail','user','x'*38000 if i else 'question'),answer('last','large','done' if i else 'y'*38000,usage=usage)])
            responses=[summary('memo')]+([summary('prefix')] if i==0 else [])+[summary('ok')]
            with self.rpc('--session',key,'--model','m',script=dict(responses=responses)) as c:
                c.call('prompt',message='unsent-marker');c.until('agent_settled')
                self.assertEqual(c.call('get_last_assistant_text')['text'],'ok')
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
                self.assertGreater(events(c,'compaction_end')[0]['result']['tokensBefore'],9500)
            self.assertNotIn('unsent-marker',pack([r['body'] for r in c.trace if r['type']=='request'][0]))

    def test_auto_reestimate_counts_checkpoint_and_branch_wrappers_before_the_next_prompt(self):
        self.auto_settings(contextWindow=4096,reserveTokens=512)
        system=f's\n\n<model>\nYou are powered by the model m (provider: local).\n</model>\n\n<cwd>\n{self.wd}\n</cwd>'
        # Exactly 3570 without the wrapper; either serialized wrapper crosses 3584.
        text='s'*((3570-(len(system)+3)//4-16)*4)
        stamp='2024-02-29T00:00:00.123Z'
        for key,first in [('checkpoint',compact('cp',None,'cp',text)),
                          ('branch',dict(type='branch_summary',id='cp',parentId=None,fromId=None,summary=text,timestamp=stamp))]:
            self.context_log([first,message('old','cp','user','x'*32),message('tail','old','user','t'*32)],key)
            with self.rpc('--session',key,'--model','m','--no-tools','--system-prompt','s',script=dict(responses=[summary('memo'),summary('done')])) as c:
                c.call('prompt',message='n'*2020);c.until('agent_settled')
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
                self.assertGreater(events(c,'compaction_end')[0]['result']['tokensBefore'],3584)
            short,after=[r['body'] for r in c.trace if r['type']=='request']
            self.assertNotIn('n'*2020,pack(short));self.assertEqual(after['messages'][-1]['content'][0]['text'],'n'*2020)

    def test_auto_cache_only_legacy_report_is_not_a_context_total(self):
        self.auto_settings(contextWindow=4096,reserveTokens=512)
        usage=dict(input=0,output=0,cacheRead=100,totalTokens=0)
        self.recovery_log(tail=[message('long','tail','user','x'*16000),answer('previous','long','prior',usage=usage)])
        with self.rpc('--session','context','--model','m',script=dict(responses=[summary('memo'),summary('ok')])) as c:
            cached=c.call('get_messages')['messages'][-1]['usage']
            c.call('prompt',message='after');c.until('agent_settled')
            self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
            self.assertTrue(cached.get('contextIncomplete'));self.assertEqual(cached['cacheRead'],100)

    def test_auto_changed_system_and_tools_cannot_reuse_previous_usage(self):
        self.auto_settings(contextWindow=4096,reserveTokens=512,maxTokens=1024)
        for n,flags in enumerate((['--no-tools','--append-system-prompt','a'*11200],['--tools','read'])):
            key='change-'+str(n);log=self.recovery_log(key)
            with self.rpc('--session',key,'--system-prompt','same','--no-tools','--model','m',script=dict(responses=[completion('short',996)])) as c:
                c.call('prompt',message='x'*(3600 if n==0 else 14500));c.until('agent_settled')
                self.assertFalse(events(c,'compaction_start'))
            old=file_rows(log)[-1]['message']['usage']
            with self.rpc('--session',key,'--system-prompt','same','--model','m',*flags,script=dict(responses=[summary('memo'),summary('done')])) as c:
                c.call('prompt',message='new');c.until('agent_settled')
                self.assertEqual([e['reason'] for e in events(c,'compaction_start')],['threshold'])
                self.assertGreater(events(c,'compaction_end')[0]['result']['tokensBefore'],3584)
            sent=[r['body'] for r in c.trace if r['type']=='request']
            self.assertLess(sent[-1]['max_tokens'],1024)
            self.assertNotEqual(old['contextKey'],file_rows(log)[-1]['message']['usage']['contextKey'])

    def test_auto_verified_zero_output_survives_restart_as_distinct_from_legacy_partial_usage(self):
        self.auto_settings();log=self.recovery_log()
        with self.rpc('--session','context','--model','m',script=dict(responses=[completion('answer',9500,0),summary(' ')])) as c:
            c.call('prompt',message='short');c.until('agent_settled')
            self.assertEqual(events(c,'compaction_end')[0]['errorMessage'],'EmptySummary')
        self.assertIs(file_rows(log)[-1]['message']['usage']['contextIncomplete'],False)
        with self.rpc('--session','context','--model','m',script=dict(responses=[summary('memo'),summary('ok')])) as c:
            c.call('prompt',message='other');c.until('agent_settled')
            self.assertEqual(events(c,'compaction_end')[0]['result']['tokensBefore'],9500)
            self.assertEqual(c.call('get_last_assistant_text')['text'],'ok')

    def test_auto_preempted_abort_gets_one_failure_reply_even_if_sync_fails_behind_output(self):
        self.auto_settings()
        self.recovery_log(tail=[message('big','tail','user','x'*(2*1048576)),answer('last','big','answer',usage=dict(totalTokens=9500))])
        self.script.write_text(pack(dict(responses=[summary('memo')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session','context','--model','m'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_FAIL_CHECKPOINT_SYNC='1',RHO_TEST_CHECKPOINT_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            seen=bytearray();parent.settimeout(4)
            def send(data):proc.stdin.write(data);proc.stdin.flush()
            try:
                send(b'{"id":"ask","type":"prompt","message":"do not send"}\n')
                self.assertEqual(parent.recv(1),b'!')
                send(b'{"id":"big","type":"get_messages"}\n')
                def drain_to(size):
                    while len(seen)<size:
                        self.assertTrue(select.select([proc.stdout],[],[],4)[0]);data=os.read(proc.stdout.fileno(),32768);self.assertTrue(data);seen.extend(data)
                drain_to(512*1024)
                self.assertIn(b'"id":"big"',seen)
                send(b'{"type":"get_state"}\n'*12+b'{"id":"pending","type":"prompt","message":"never"}\n'+b'{"id":"stop","type":"abort"}\n')
                drain_to(1048576)
                parent.sendall(b'!');rest,err=proc.communicate(timeout=7)
                self.assertEqual(proc.returncode,1);self.assertIn(b'sync failed',err)
                rows=list(map(json.loads,(seen+rest).splitlines()))
                self.assertEqual([r.get('error') for r in rows if r.get('id')=='stop'],['SessionSyncFailed'])
                self.assertEqual([r.get('error') for r in rows if r['type']=='agent_settled'],['SessionSyncFailed'])
                self.assertFalse(any(r.get('id')=='pending' for r in rows))
            finally:
                if proc.poll() is None:proc.kill()

    def test_auto_pre_prompt_sync_failure_responds_to_a_held_abort(self):
        self.auto_settings();self.recovery_log(tail=[answer('last','tail','answer',usage=self.measured(totalTokens=9500))])
        self.script.write_text(pack(dict(responses=[summary('memo')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session','context','--model','m'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_FAIL_CHECKPOINT_SYNC='1',RHO_TEST_CHECKPOINT_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                c.call('prompt',message='not sent');c.until('compaction_start');self.assertEqual(parent.recv(1),b'!')
                stop=c.send('abort');self.assertTrue(c.call('get_state')['isCompacting']);parent.sendall(b'!')
                self.assertEqual(c.until('agent_settled')['error'],'SessionSyncFailed')
                c.finish(1);self.assertIn(b'sync failed',proc.stderr.read())
                self.assertEqual([e.get('error') for e in c.seen if e.get('id')==stop],['SessionSyncFailed'])
            finally:
                if proc.poll() is None:proc.kill()

    def test_auto_recovery_does_not_consume_new_steering_on_resubmission(self):
        self.auto_settings();self.retry_settings()
        for code in (200,429):
            key='steer-'+str(code);self.recovery_log(key)
            def respond(p,n):
                if n==0:p.reply(REFUSED,400)
                elif n==1:self.assertTrue(p.server.release.wait(5));p.reply(summary('memo'))
                elif n==2:p.reply(summary('done'),code)
                else:p.reply(summary('next'))
            with endpoint(respond) as srv,self.rpc('--session',key,'--model','m','--base-url',srv.url) as c:
                c.call('prompt',message='first');c.until('compaction_start');c.call('steer',message='second')
                srv.release.set();c.until('agent_settled')
                self.assertNotIn('second',pack(srv.requests[2]))
                self.assertEqual(c.call('clear_queue')['steering'],[] if code==200 else ['second'])
                self.assertEqual(len(srv.requests),4 if code==200 else 3)
                if code==200:self.assertEqual(srv.requests[3]['messages'][-1]['content'][0]['text'],'second')

    def test_auto_abort_after_pre_prompt_sync_never_commits_trigger_or_consumes_steer(self):
        self.auto_settings()
        for queued in (False,True):self.pre_prompt_abort(queued)

    def pre_prompt_abort(self,queued):
        key='sync-'+str(queued);log=self.recovery_log(key,[answer('last','tail','answer',usage=self.measured(totalTokens=9500))])
        self.script.write_text(pack(dict(responses=[summary('memo')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session',key,'--model','m'],cwd=self.wd,
                 env=dict(self.env,RHO_TEST_CHECKPOINT_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                 stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                if queued:c.call('steer',message='queued steer')
                c.call('prompt',message='not sent');c.until('compaction_start')
                self.assertEqual(parent.recv(1),b'!');stop=c.send('abort');self.assertTrue(c.call('get_state')['isCompacting'])
                parent.sendall(b'!');self.assertTrue(c.until('agent_settled')['aborted']);self.assertTrue(c.until('response',stop)['success'])
                self.assertEqual(c.call('clear_queue')['steering'],['queued steer'] if queued else [])
                self.assertEqual(file_rows(log)[-1]['type'],'compaction');self.assertNotIn('not sent',log.read_text())
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_auto_abort_after_sync_publishes_checkpoint_but_never_retries(self):
        self.auto_settings();log=self.recovery_log()
        self.script.write_text(pack(dict(responses=[completion('part',9900,0,'length'),summary('memo')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--session','context','--model','m'],cwd=self.wd,
                 env=dict(self.env,RHO_TEST_CHECKPOINT_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                 stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                c.call('prompt',message='ask');c.until('compaction_start');self.assertEqual(parent.recv(1),b'!')
                self.assertEqual(file_rows(log)[-1]['type'],'compaction')
                stop=c.send('abort');self.assertTrue(c.call('get_state')['isCompacting'])
                self.assertEqual(c.call('abort',ok=False),'AlreadyAborting')
                self.assertEqual(c.call('get_entries',ok=False),'Busy')
                self.assertEqual(c.call('get_fork_messages',ok=False),'Busy')
                parent.sendall(b'!');end=c.until('compaction_end')
                self.assertFalse(end['willRetry'] or end['aborted']);self.assertEqual(end['result']['summary'],'memo')
                self.assertTrue(c.until('agent_settled')['aborted']);self.assertTrue(c.until('response',stop)['success'])
                self.assertEqual(len(events(c,'agent_start')),1);self.assertEqual(c.call('get_messages')['messages'][0]['summary'],'memo')
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()
