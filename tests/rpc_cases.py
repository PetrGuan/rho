"""Real JSONL pipes. Never wait on EOF to receive the first response."""
import contextlib
import json
import os
from pathlib import Path
import queue
import select
import signal
import subprocess as sp
import tempfile
import threading
import time

from contract import CASES, Server, batch, pack, stream
from check_rpc import matrix
from session_cases import file_rows


class Client:
    def __init__(self, proc):
        self.proc = proc
        self.incoming = queue.Queue()
        self.seen = []
        self.serial = 0
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        for line in self.proc.stdout:
            self.incoming.put(line)
        self.incoming.put(None)

    def write(self, raw):
        self.proc.stdin.write(raw)
        self.proc.stdin.flush()

    def send(self, kind, **fields):
        self.serial += 1
        key = fields.pop('id', str(self.serial))
        self.write(pack(dict(id=key,type=kind,**fields)).encode()+b'\n')
        return key

    def next(self):
        raw = self.incoming.get(timeout=7)
        assert raw is not None and raw.endswith(b'\n'), (self.proc.poll(),raw)
        record = json.loads(raw)
        self.seen.append(record)
        return record

    def until(self, kind, key=None):
        stop = time.monotonic()+10
        while time.monotonic() < stop:
            obj = self.next()
            if obj['type']==kind and (key is None or obj.get('id')==key): return obj
        raise AssertionError((kind,key))

    def call(self, kind, ok=True, **fields):
        obj = self.until('response', self.send(kind,**fields))
        assert obj['command']==kind and obj['success']==ok, obj
        return obj.get('data') if ok else obj['error']

    def finish(self, status=0):
        if not self.proc.stdin.closed: self.proc.stdin.close()
        assert self.proc.wait(6)==status, self.proc.returncode
        self.reader.join(4)
        assert not self.reader.is_alive()
        while not self.incoming.empty():
            raw = self.incoming.get_nowait()
            if raw is not None:
                assert raw.endswith(b'\n')
                self.seen.append(json.loads(raw))
        ids=[row['id'] for row in self.seen if row['type']=='response' and 'id' in row]
        assert len(set(ids))==len(ids), ids


class RpcCases:
    @contextlib.contextmanager
    def rpc(self,*flags,script=None,status=0,stderr=b''):
        with tempfile.TemporaryFile() as log, tempfile.TemporaryFile() as err:
            env=self.env
            app=self.app
            if script is not None:
                app=self.replay_app
                self.script.write_text(pack(dict(responses=[],**script) if 'responses' not in script else script))
                env=dict(env,RHO_TEST_TRACE_FD=str(log.fileno()))
            with sp.Popen([app,'--mode','rpc',*flags],stdin=sp.PIPE,stdout=sp.PIPE,stderr=err,
                          env=env,cwd=self.wd,pass_fds=(log.fileno(),)) as proc:
                client=Client(proc)
                try:
                    yield client
                    client.finish(status)
                    err.seek(0)
                    errors=err.read()
                    if stderr: self.assertIn(stderr,errors)
                    else: self.assertEqual(errors,b'')
                    client.errors=errors
                    log.seek(0)
                    client.trace=[json.loads(line) for line in log]
                    if script is not None:
                        self.assertEqual([e['type'] for e in client.trace].count('dispose'),1)
                        self.assertEqual(client.trace[-1]['type'],'dispose')
                finally:
                    if proc.poll() is None: proc.kill()
                    client.reader.join(4)

    def test_rpc_preflight_can_be_queried_and_cancelled_without_starting_a_request(self):
        with self.rpc(script=dict(wait_first_preflight=True,responses=[stream([dict(content='ok')])])) as c:
            key=c.send('prompt',message='blocked')
            state=c.call('get_state')
            self.assertTrue(state['isPreflighting'])
            self.assertFalse(state['isStreaming'])
            self.assertEqual(c.call('new_session',ok=False),'Busy')
            self.assertEqual(c.call('prompt',message='no',ok=False),'Busy')
            self.assertEqual(c.call('prompt',message='pending',streamingBehavior='steer'),dict(disposition='queued'))
            c.call('abort')
            self.assertEqual(c.seen[-2],dict(type='response',id=key,command='prompt',success=False,error='Aborted'))
            self.assertFalse(self.logs())
            self.assertEqual(c.call('clear_queue'),dict(steering=['pending'],followUp=[]))
            c.call('new_session')
            c.call('prompt',message='next')
            c.until('agent_settled')
        self.assertEqual(sum(e['type']=='request' for e in c.trace),1)
        self.assertEqual(sum(e['type']=='agent_start' for e in c.seen),1)

    def test_rpc_abort_during_queue_preflight_is_not_a_policy_failure(self):
        with self.rpc('--no-session',script=dict(wait_input='waiting')) as c:
            c.call('steer',message='waiting')
            c.call('prompt',message='first')
            c.until('turn_start')
            c.call('abort')
            self.assertEqual(c.seen[-2],dict(type='agent_settled',aborted=True,error='Aborted'))
            self.assertEqual(c.call('clear_queue')['steering'],['waiting'])
            self.assertEqual(c.call('get_messages')['messages'],[])
        self.assertFalse(any(e['type']=='request' for e in c.trace))

    def test_rpc_queue_preflight_has_the_same_policy_and_does_not_drop_rejected_input(self):
        with self.rpc('--no-session',script=dict(reject_input='denied',responses=[stream([dict(content='ok')])])) as c:
            self.assertEqual(c.call('prompt',message='denied',ok=False),'ScriptedPreflightFailure')
            for kind in ('steer','follow_up'):
                c.call(kind,message='denied')
                c.call('prompt',message='request')
                self.assertEqual(c.until('agent_settled')['error'],'QueuedInputRejected')
                self.assertNotIn('denied',pack(c.call('get_messages')))
                self.assertEqual(c.call('get_state')['pendingMessageCount'],1)
                self.assertIn(['denied'],c.call('clear_queue').values())
        self.assertEqual(sum(e['type']=='request' for e in c.trace),1)

    def test_rpc_preflight_rejects_once_and_leaves_navigation_usable(self):
        with self.rpc(script=dict(fail_first_preflight=True,rpc_hooks=True,responses=[stream([dict(content='ok')])])) as c:
            self.assertEqual(c.call('prompt',message='veto',ok=False),'ScriptedPreflightFailure')
            self.assertEqual(c.call('get_messages'),dict(messages=[]))
            self.assertFalse(c.call('get_state')['isStreaming'])
            self.assertFalse(self.logs())
            self.assertEqual(c.call('new_session'),dict(cancelled=False))
            self.assertEqual(c.call('prompt',message='/handled'),dict(disposition='handled'))
            self.assertEqual(c.call('prompt',message='retry explicitly'),dict(disposition='started'))
            c.until('agent_settled')
        self.assertEqual(sum(e['type']=='agent_start' for e in c.seen),1)
        self.assertEqual(sum(e['type']=='agent_settled' for e in c.seen),1)
        self.assertEqual(sum(e['type']=='request' for e in c.trace),1)

    def test_rpc_deferred_note_block_limit_matches_restore(self):
        for n in (256,257):
            name=f'n{n}'
            p,_,_=self.replay([CASES['read'][1]],['--session-id',name,'-p','inspect'],turn_note=['note']*n)
            self.assertEqual(p.returncode,0 if n==256 else 1,p.stderr)
            with self.rpc('--session',name) as c:
                rows=c.call('get_entries')['entries']
                notes=[r['message'] for r in rows if r.get('message',{}).get('role')=='custom']
                self.assertEqual([len(m['content']) for m in notes],[256] if n==256 else [])

    def test_rpc_one_committed_message_per_end_and_turn_notes_after_tools(self):
        (self.wd/'example.txt').write_text('sample')
        script=dict(responses=CASES['read'],replacement_text='canonical',turn_note=['note'])
        with self.rpc('--session-id','boundaries',script=script) as c:
            c.call('prompt',message='inspect')
            c.until('agent_settled')
            messages=c.call('get_messages')['messages']
            self.assertEqual(c.call('get_last_assistant_text'),dict(text='canonical'))
            records=c.call('get_entries')['entries']
            self.assertEqual([r['message'] for r in records if r['type']=='message'],messages)
            self.assertEqual([m['role'] for m in messages],['system','user','assistant','toolResult','custom','assistant','custom'])
            public=[e['message'] for e in c.seen if e['type']=='message_end' and e['message']['role']=='assistant']
            self.assertEqual(public,[messages[2],messages[5]])
            self.assertEqual(public,[e['message'] for e in c.seen if e['type']=='turn_end'])
            self.assertEqual([e['messages'] for e in c.seen if e['type']=='agent_end'],[messages])
            self.assertEqual(sum(e['type']=='entry_appended' for e in c.seen),2)
        persisted=[e['row'] for e in c.trace if e['type']=='persisted']
        self.assertEqual([r['message'] for r in persisted],public)
        self.assertEqual([r['type'] for r in c.trace if r['type'] in ('finalize','persisted')],['finalize','persisted']*2)
        for i,r in enumerate(c.trace):
            if r['type']=='persisted':
                self.assertEqual(c.trace[i+1]['event']['type'],'message_end')
                self.assertEqual(c.trace[i+1]['event']['message'],r['row']['message'])
        log,=self.logs()
        self.assertEqual(file_rows(log)[1:],records)
        requests=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual(len(requests),2)
        self.assertEqual(requests[1]['messages'][-3]['content'],'canonical')
        self.assertEqual(requests[1]['messages'][-2]['role'],'tool')
        self.assertEqual(requests[1]['messages'][-1]['content'][0]['text'],'note')

    def test_rpc_wire_preflight_large_record_and_unterminated_last_command(self):
        with self.rpc('--no-session') as c:
            self.assertIn('ExpectedModel',c.call('prompt',ok=False,message='no model'))
            self.assertIn('MissingField',c.call('prompt',ok=False))
            self.assertIn('InvalidStreaming',c.call('prompt',message='a',streamingBehavior='run',ok=False))
            self.assertIn('Invalid',c.call('prompt',message='photo',images=[dict(type='image',mimeType='image/png',data='YQ==')],ok=False))
            self.assertEqual(c.call('get_last_assistant_text'),{'text':None})
            self.assertIn('Unsupported',c.call('no-such-command',ok=False))
            for command,status in matrix().items():
                if status=='否': self.assertIn('Unsupported',c.call(command,command='touch nope',ok=False))
            c.write(b'x'*(8*1024*1024+10)+b'\n{bad}\r\n')
            for _ in range(2): self.assertEqual(c.next()['command'],'parse')
            key='line\u2028中\u2029x'
            c.write(pack(dict(type='get_state',id=key)).encode())
        self.assertEqual(c.seen[-1]['id'],key)
        self.assertEqual(c.seen[-1]['data']['messageCount'],0)
        self.assertFalse((self.wd/'nope').exists())
        self.assertFalse(self.logs())

    def test_rpc_read_loopback_and_incremental_raw_entries(self):
        (self.wd/'example.txt').write_text('sample-123\n')
        for flags in (['--no-session'],['--session-id','persistent']):
            with Server(CASES['read']+[stream([dict(content='again')])]) as peer, self.rpc(*flags,'--base-url',peer.url,'--model','mock') as c:
                self.assertEqual(c.call('get_entries'),dict(entries=[],leafId=None))
                key=c.send('prompt',message='inspect')
                self.assertEqual(c.next(),dict(type='response',id=key,command='prompt',success=True,data={'disposition':'started'}))
                self.assertFalse(c.until('agent_settled')['aborted'])
                self.assertEqual(len(peer.requests),2)
                self.assertEqual(peer.requests[1]['messages'][-1]['content'],'sample-123\n')
                state=c.call('get_state')
                self.assertFalse(state['isStreaming'])
                self.assertEqual(c.call('get_last_assistant_text'),dict(text='done:月'))
                messages=c.call('get_messages')['messages']
                self.assertEqual([m['role'] for m in messages],['system','user','assistant','toolResult','assistant'])
                raw=c.call('get_entries')
                self.assertEqual(raw['leafId'],raw['entries'][-1]['id'])
                self.assertEqual([e['message'] for e in raw['entries'] if e['type']=='message'],messages)
                if '--no-session' in flags:
                    self.assertNotIn('sessionFile',state)
                    self.assertFalse(self.logs())
                else:
                    self.assertEqual(raw['entries'],file_rows(Path(state['sessionFile']))[1:])
                self.assertEqual(c.call('get_entries',since=raw['leafId']),dict(entries=[],leafId=raw['leafId']))
                self.assertEqual(c.call('get_entries',since='missing',ok=False),'EntryNotFound')
                self.assertEqual(c.call('prompt',message='next'),{'disposition':'started'})
                c.until('agent_settled')
                delta=c.call('get_entries',since=raw['leafId'])
                self.assertEqual([e['message']['role'] for e in delta['entries']],['user','assistant'])
                self.assertEqual(len(peer.requests),3)
                self.assertEqual(c.call('get_last_assistant_text'),dict(text='again'))
            for kind,n in [('agent_settled',2),('agent_end',2),('tool_execution_start',1),('turn_end',3)]:
                self.assertEqual(sum(e['type']==kind for e in c.seen),n)

    def test_rpc_lazy_session_id_can_still_match_a_unique_prefix(self):
        self.saved('--session-id','work-old')
        with self.rpc('--session-id','work') as c:
            self.assertNotIn('sessionFile',c.call('get_state'))
            self.assertFalse(c.call('switch_session',sessionPath='work')['cancelled'])
            self.assertEqual(c.call('get_state')['sessionId'],'work-old')
        self.assertEqual([p.name for p in self.logs()],['work-old.jsonl'])

    def test_rpc_import_and_branch_switch_do_not_rewrite_source_or_projected_entries(self):
        source=self.wd/'external.jsonl'
        rows=[dict(type='session',version=3,id='legacy',cwd=str(self.wd/'gone')),
              dict(type='message',id='root',parentId=None,message=dict(role='user',content='root')),
              dict(type='message',id='inactive',parentId='root',message=dict(role='user',content='inactive')),
              dict(type='model_change',id='m',parentId='root',provider='local',modelId='restored'),
              dict(type='thinking_level_change',id='t',parentId='m',thinkingLevel='high')]
        data='\n'.join(map(pack,rows)).encode()
        source.write_bytes(data)
        with self.rpc('--session-id','original',script={}) as c:
            old=c.call('get_state')
            self.assertIn('MissingSessionCwd',self.manage('--import-session',str(source),fail=True))
            self.assertEqual(c.call('get_state'),old)
            self.assertFalse(self.logs())
            self.assertEqual(self.manage('--import-session',str(source),'--use-current-cwd'),'legacy\n')
            self.assertEqual(self.manage('--import-session',str(source),'--use-current-cwd'),'legacy-1\n')
            self.assertEqual(c.call('switch_session',sessionPath='legacy-1'),dict(cancelled=False))
            state=c.call('get_state')
            self.assertEqual((state['model']['id'],state['thinkingLevel']),('restored','high'))
            self.assertEqual(c.call('get_entries',since='root'),dict(entries=rows[2:],leafId='t'))
            self.assertEqual(len(c.call('get_messages')['messages']),1)
            self.assertEqual(c.call('get_entries',since='inactive')['entries'],rows[3:])
        self.assertEqual(source.read_bytes(),data)

    def test_rpc_queues_clear_and_delivery_modes_while_provider_waits(self):
        for mode,n in [('all',3),('one-at-a-time',5)]:
            with Server([stream([dict(content='ok')])]*n) as peer, self.rpc('--base-url',peer.url,'--model','m','--no-session') as c:
                peer.before_body=lambda:peer.release.wait(5)
                c.call('set_steering_mode',mode=mode)
                c.call('set_follow_up_mode',mode=mode)
                self.assertEqual(c.call('prompt',message='start'),dict(disposition='started'))
                self.assertTrue(peer.entered.wait(3))
                self.assertEqual(c.call('prompt',ok=False,message='busy'),'Busy')
                self.assertTrue(c.call('get_state')['isStreaming'])
                self.assertEqual(c.call('get_messages')['messages'][-1]['content'][0]['text'],'start')
                self.assertEqual(c.call('set_thinking_level',ok=False,level='low'),'Busy')
                self.assertEqual(c.call('prompt',message='discard',streamingBehavior='steer'),dict(disposition='queued'))
                self.assertEqual(c.call('prompt',message='discard',streamingBehavior='followUp'),dict(disposition='queued'))
                self.assertEqual(c.call('clear_queue'),dict(steering=['discard'],followUp=['discard']))
                for kind,text in [('follow_up','F1'),('steer','S1'),('steer','S2'),('follow_up','F2')]:
                    self.assertEqual(c.call(kind,message=text),dict(disposition='queued'))
                self.assertEqual(c.call('get_state')['pendingMessageCount'],4)
                peer.release.set()
                c.until('agent_settled')
                self.assertEqual(c.call('get_state')['pendingMessageCount'],0)
                self.assertEqual(len(peer.requests),n)
                self.assertEqual([m['content'][0]['text'] for m in peer.requests[-1]['messages'] if m['role']=='user'],['start','S1','S2','F1','F2'])
                last=next(e for e in reversed(c.seen) if e['type']=='queue_update')
                self.assertEqual(last,dict(type='queue_update',steering=[],followUp=[]))

    def test_rpc_abort_waits_for_settlement_and_next_request_can_start(self):
        with Server(['',stream([dict(content='ok')])]) as peer, self.rpc('--base-url',peer.url,'--model','m') as c:
            c.call('prompt',message='start')
            self.assertTrue(peer.entered.wait(3))
            c.call('abort')
            self.assertEqual(c.seen[-2],dict(type='agent_settled',aborted=True))
            self.assertFalse(c.call('get_state')['isStreaming'])
            self.assertEqual(c.call('get_messages')['messages'][-1]['stopReason'],'aborted')
            peer.release.set()
            self.assertEqual(c.call('prompt',message='next'),dict(disposition='started'))
            self.assertFalse(c.until('agent_settled')['aborted'])
            self.assertEqual(c.call('get_last_assistant_text'),dict(text='ok'))
            self.assertEqual(len(peer.requests),2)

    def test_rpc_switch_preflights_before_cancelling_and_drains_active_tools_to_old_log(self):
        self.saved('--session-id','target','--thinking','high','--model','target-model',prompt='prior')
        target,=self.logs()
        old_data=target.read_bytes()
        cmd='echo $$ > active; echo ready; sleep 30'
        with Server([batch(('bash',dict(command=cmd))),stream([dict(content='done')])]) as peer, self.rpc('--allow-effects','shell','--base-url',peer.url,'--model','fixed','--session-id','outgoing') as c:
            c.call('prompt',message='command')
            c.until('tool_execution_update')
            pid=int((self.wd/'active').read_text())
            state=c.call('get_state')
            self.assertTrue(state['isStreaming'])
            old=Path(state['sessionFile'])
            self.assertEqual(c.call('switch_session',sessionPath='missing',ok=False),'SessionNotFound')
            self.assertEqual(c.call('switch_session',sessionPath=str(self.wd/'outside'),ok=False),'UseImportSession')
            self.assertTrue(c.call('get_state')['isStreaming'])
            os.kill(pid,0)
            self.assertEqual(c.call('switch_session',sessionPath=str(target)),dict(cancelled=False))
            self.assertEqual(c.seen[-2],dict(type='agent_settled',aborted=True))
            with self.assertRaises(ProcessLookupError): os.kill(pid,0)
            result=file_rows(old)[-1]['message']
            self.assertEqual(result['role'],'toolResult')
            self.assertTrue(result['isError'])
            self.assertEqual(target.read_bytes(),old_data)
            switched=c.call('get_state')
            self.assertEqual(switched['sessionId'],'target')
            self.assertEqual(switched['thinkingLevel'],'high')
            self.assertEqual(switched['model']['id'],'fixed')
            c.call('prompt',message='continue')
            c.until('agent_settled')
            self.assertEqual(len(peer.requests),2)
            self.assertEqual(peer.requests[-1]['messages'][1]['content'][0]['text'],'prior')
            self.assertNotIn('command', [m['content'][0]['text'] for m in peer.requests[-1]['messages'] if m['role']=='user'])
            self.assertEqual(file_rows(old)[-1]['message'],result)

    def test_rpc_cancel_switch_and_failed_rebind_never_publish_stale_state(self):
        with self.rpc(script={'rpc_hooks':True,'veto_switch':True,'append_on_bind':True}) as c:
            self.assertEqual(c.next()['type'],'entry_appended')
            old=c.call('get_state')
            self.assertEqual(c.call('new_session'),dict(cancelled=True))
            self.assertEqual(c.call('switch_session',sessionPath='missing'),dict(cancelled=True))
            self.assertEqual(old,c.call('get_state'))
        self.assertEqual([r['type'] for r in c.trace],['bound','event','dispose'])
        with self.rpc(script={'rpc_hooks':True,'fail_on_bind':2},status=1,stderr=b'ScriptedBindFailure') as c:
            self.assertEqual(c.call('new_session',ok=False),'ScriptedBindFailure')
            self.assertEqual(c.proc.wait(4),1)
        self.assertEqual([r['type'] for r in c.trace],['bound','shutdown','detach','bound','dispose'])

    def test_rpc_handled_input_ui_roundtrip_and_shutdown_while_bound(self):
        diag=dict(type='configuration',message='fixture')
        with self.rpc('--no-session',script={'rpc_hooks':True,'diagnostics':[diag,diag,dict(diag,type='data')]},stderr=b'fixture') as c:
            self.assertEqual(c.call('prompt',message='/handled'),dict(disposition='handled'))
            q=c.send('prompt',message='/confirm')
            ask=c.next()
            self.assertEqual((ask['type'],ask['method']),('extension_ui_request','confirm'))
            c.write(b'{broken\n')
            self.assertEqual(c.next()['command'],'parse')
            c.send('extension_ui_response',id='late',confirmed=True)
            self.assertFalse(c.call('get_state')['isStreaming'])
            c.send('extension_ui_response',id=ask['id'],confirmed=True)
            answer=c.next()
            self.assertEqual((answer['id'],answer['data']),(q,dict(disposition='handled')))
            c.send('extension_ui_response',id=ask['id'],confirmed=True)
            q=c.send('prompt',message='/confirm')
            ask=c.next()
            c.send('extension_ui_response',id=ask['id'],cancelled=True)
            self.assertEqual(c.next(),dict(id=q,type='response',command='prompt',success=False,error='Cancelled'))
            q=c.send('prompt',message='/confirm')
            self.assertEqual(c.next()['type'],'extension_ui_request')
            self.assertEqual(c.call('prompt',message='/shutdown'),dict(disposition='handled'))
            self.assertIsNone(c.proc.poll())
            c.call('abort')
            self.assertEqual(c.proc.wait(4),0)
        self.assertEqual(c.errors,b'rho: configuration: fixture\nrho: data: fixture\n')
        self.assertEqual([r.get('confirmed') for r in c.trace if r['type']=='answer'],[True,None,None])
        self.assertNotIn('agent_start',[e['type'] for e in c.seen])
        with self.rpc(script={'rpc_hooks':True,'shutdown_on_bind':True,'append_on_bind':True}) as c:
            self.assertEqual(c.next()['type'],'entry_appended')
            self.assertEqual(c.proc.wait(4),0)

    def test_rpc_repeat_diagnostics_and_requested_shutdown_wait_for_active_run(self):
        diag=dict(type='configuration',message='first')
        script=dict(rpc_hooks=True,diagnostics=[diag],replacement_diagnostics=[dict(diag,message='second'),diag])
        with self.rpc('--no-session',script=script,stderr=b'first') as c:
            for _ in range(2): c.call('new_session')
        self.assertEqual(c.errors,b'rho: configuration: first\nrho: configuration: second\n')
        command='echo ready; while [ ! -f finish ]; do sleep 0.02; done'
        script=dict(rpc_hooks=True,responses=[batch(('bash',dict(command=command,timeout=5))),stream([dict(content='done')])])
        with self.rpc('--no-session','--allow-effects','shell',script=script) as c:
            c.call('prompt',message='start')
            c.until('tool_execution_update')
            self.assertEqual(c.call('prompt',message='/shutdown'),dict(disposition='handled'))
            self.assertIsNone(c.proc.poll())
            (self.wd/'finish').touch()
            self.assertEqual(c.until('agent_settled')['aborted'],False)
            self.assertEqual(c.proc.wait(4),0)
        self.assertEqual(sum(r['type']=='request' for r in c.trace),2)

    def test_rpc_recoverable_history_failure_keeps_prior_messages_available(self):
        with self.rpc('--no-session',script=dict(append_on_bind=True,history_room=16384,responses=[stream([dict(content='after')])])) as c:
            self.assertEqual(c.next()['type'],'entry_appended')
            c.call('steer',message='pending')
            self.assertEqual(c.call('prompt',message='x'*65536),dict(disposition='started'))
            self.assertEqual(c.until('agent_settled')['error'],'HistoryLimitExceeded')
            messages=c.call('get_messages')['messages']
            self.assertEqual(messages[0]['content'][0]['text'],'bound')
            self.assertFalse(any(m['role']=='user' for m in messages))
            self.assertEqual([e['message'] for e in c.call('get_entries')['entries'] if e['type']=='message'],messages)
            self.assertEqual(c.call('clear_queue'),dict(steering=['pending'],followUp=[]))
            c.call('set_steering_mode',mode='all')
            for text in ['kept','x'*32768,'tail']:
                c.call('steer',message=text)
            c.call('prompt',message='short')
            self.assertEqual(c.until('agent_settled')['error'],'HistoryLimitExceeded')
            self.assertEqual(c.call('clear_queue')['steering'],['x'*32768,'tail'])
            self.assertEqual([m['content'][0]['text'] for m in c.call('get_messages')['messages'] if m['role']=='user'],['short','kept'])
            c.call('new_session')
            c.call('prompt',message='again')
            self.assertFalse(c.until('agent_settled')['aborted'])
        self.assertEqual([r['type'] for r in c.trace].count('request'),1)

    def test_rpc_slow_frame_does_not_block_stopping_an_active_child(self):
        source=self.wd/'large.jsonl'
        rows=[dict(type='session',version=3,id='large',cwd=str(self.wd)),
              dict(type='message',id='big',parentId=None,message=dict(role='user',content='x'*(2*1024*1024)))]
        source.write_text('\n'.join(map(pack,rows)))
        command='echo $$ > pid; echo ready; sleep 30'
        for case in ('abort','eof','queued','full','overloaded','after','bad-switch'):
            ident=self.manage('--import-session',str(source)).strip()
            with Server([batch(('bash',dict(command=command))),stream([dict(content='next')])]) as peer, sp.Popen([self.app,'--mode','rpc','--model','m',
                     '--base-url',peer.url,'--session',ident,'--allow-effects','shell'],cwd=self.wd,env=self.env,
                     stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                try:
                    proc.stdin.write(b'{"type":"prompt","message":"inspect"}\n')
                    proc.stdin.flush()
                    seen=b''
                    while b'"type":"tool_execution_update"' not in seen:
                        self.assertTrue(select.select([proc.stdout],[],[],5)[0])
                        piece=os.read(proc.stdout.fileno(),16384)
                        self.assertTrue(piece)
                        seen+=piece
                    pid=int((self.wd/'pid').read_text())
                    proc.stdin.write(b'{"type":"get_messages","id":"big"}\n')
                    proc.stdin.flush()
                    while b'"id":"big"' not in seen:
                        self.assertTrue(select.select([proc.stdout],[],[],5)[0])
                        piece=os.read(proc.stdout.fileno(),1024)
                        self.assertTrue(piece)
                        seen+=piece
                    if case=='bad-switch':
                        proc.stdin.write(b'{"type":"new_session","parentSession":"x","id":"bad"}\n{"type":"switch_session","id":"missing"}\n')
                        proc.stdin.write(b'{"type":"switch_session","sessionPath":"/other/log.jsonl","id":"outside"}\n')
                        current=next(path for path in self.logs() if path.stem==ident)
                        cases=[('same-id',ident),('same-path',str(current.parent)+'/./'+current.name)]
                        upper=current.with_name(current.stem.upper()+'.jsonl')
                        if upper.exists() and upper.samefile(current): cases.append(('alias',str(upper)))
                        for key,target in cases:
                            proc.stdin.write((pack(dict(type='switch_session',sessionPath=target,id=key))+'\n').encode())
                        proc.stdin.write(b'{"type":"prompt","message":"still busy","id":"busy"}\n')
                    if case=='queued':
                        proc.stdin.write(b'{"type":"prompt","message":"later","streamingBehavior":"followUp","id":"q"}\n')
                    if case in ('full','overloaded'):
                        proc.stdin.write(b'{"type":"get_state"}\n'*(256 if case=='full' else 257))
                    if case=='eof':
                        proc.stdin.close()
                        proc.stdin=None
                    else:
                        if case!='overloaded': proc.stdin.write(b'{"type":"abort","id":"a"}\n')
                        if case=='after': proc.stdin.write(b'{"type":"prompt","message":"new","id":"after"}\n')
                        proc.stdin.flush()
                    # Wait for real process termination before letting the response finish.
                    deadline=time.monotonic()+3
                    while time.monotonic()<deadline:
                        try: os.kill(pid,0)
                        except ProcessLookupError: break
                        time.sleep(.01)
                    else: self.fail('child still active behind response backpressure')
                    if case=='after':
                        response=bytearray()
                        while response.count(b'"type":"agent_settled"')<2:
                            self.assertTrue(select.select([proc.stdout],[],[],5)[0])
                            part=os.read(proc.stdout.fileno(),65536)
                            self.assertTrue(part)
                            response.extend(part)
                        seen+=bytes(response)
                    rest,err=proc.communicate(timeout=6)
                    self.assertEqual(proc.returncode,0,err)
                    if case=='overloaded': self.assertIn(b'backlog full',err)
                    else: self.assertFalse(err,err)
                    events=list(map(json.loads,(seen+rest).splitlines()))
                    big,=[r for r in events if r.get('id')=='big']
                    self.assertEqual(len(big['data']['messages'][0]['content'][0]['text']),2*1024*1024)
                    self.assertEqual(sum(r.get('id')=='a' for r in events),int(case not in ('eof','overloaded')))
                    if case=='bad-switch':
                        self.assertEqual([r['error'] for r in events if r.get('id') in ('bad','missing','outside')],['ParentSessionUnsupported','MissingField','UseImportSession'])
                        for key,_ in cases:
                            row,=[r for r in events if r.get('id')==key]
                            self.assertEqual(row['error'],'SessionBusy')
                        self.assertEqual(next(r for r in events if r.get('id')=='busy')['error'],'Busy')
                    if case=='queued':
                        answer,=[r for r in events if r.get('id')=='q']
                        self.assertEqual(answer['data'],{'disposition':'queued'})
                    if case=='after':
                        after,=[r for r in events if r.get('id')=='after']
                        self.assertEqual(after['data'],dict(disposition='started'))
                    else: self.assertEqual(len(peer.requests),1)
                    if case in ('full','overloaded'):
                        self.assertEqual(sum(r.get('command')=='get_state' for r in events),256 if case=='full' else 257)
                    settled=[r for r in events if r['type']=='agent_settled']
                    self.assertTrue(settled[0]['aborted'])
                    self.assertEqual(len(settled),2 if case=='after' else 1)
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                        proc.communicate(timeout=6)

    def test_rpc_pre_read_prompt_respects_turn_and_agent_end_boundaries(self):
        for terminal,nested in [(False,False),(False,True),(True,False)]: self.slow_rpc_end(terminal,nested)

    def test_rpc_switch_to_self_does_not_defer_busy_prompt_after_turn_end(self):
        self.slow_rpc_end(False,False,self_switch=True)

    def slow_rpc_end(self,terminal,nested,self_switch=False):
        replies=[stream([dict(content='x'*(512*1024))]),stream([dict(content='after')])]
        flags=['--session-id','owned'] if self_switch else ['--no-session']
        with Server(replies) as peer, sp.Popen([self.app,'--mode','rpc',*flags,'--model','m','--base-url',peer.url],
                cwd=self.wd,env=self.env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            try:
                proc.stdin.write(b'{"type":"prompt","message":"start"}\n')
                proc.stdin.flush()
                seen=bytearray()
                def until(marker,times):
                    while seen.count(marker)<times:
                        self.assertTrue(select.select([proc.stdout],[],[],5)[0])
                        piece=os.read(proc.stdout.fileno(),65536)
                        self.assertTrue(piece)
                        seen.extend(piece)
                until(b'"type":"agent_end"' if terminal else b'"type":"turn_end"',1)
                self.assertNotIn(b'"type":"agent_settled"',seen)
                if nested:
                    proc.stdin.write(b'{"id":"nested","type":"get_messages"}\n')
                    proc.stdin.flush()
                    until(b'"id":"nested"',1)
                if self_switch: proc.stdin.write(b'{"type":"switch_session","id":"same","sessionPath":"owned"}\n')
                if not terminal: proc.stdin.write(b'{"type":"prompt","id":"busy","message":"no policy"}\n')
                if not self_switch: proc.stdin.write(b'{"type":"prompt","streamingBehavior":"followUp","id":"next","message":"continue"}\n')
                proc.stdin.flush()
                until(b'"type":"agent_settled"',2 if terminal else 1)
                tail,err=proc.communicate(timeout=4)
                self.assertEqual((proc.returncode,err),(0,b''))
                events=list(map(json.loads,(seen+tail).splitlines()))
                if self_switch:
                    self.assertEqual([(e['id'],e['error']) for e in events if 'id' in e],[('same','SessionBusy'),('busy','Busy')])
                    self.assertEqual(len(peer.requests),1)
                    return
                second,=[r for r in events if r.get('id')=='next']
                self.assertEqual(second['data'],dict(disposition='started' if terminal else 'queued'))
                if not terminal:
                    busy,=[r for r in events if r.get('id')=='busy']
                    self.assertEqual(busy['error'],'Busy')
                self.assertEqual(sum(r['type']=='agent_start' for r in events),2 if terminal else 1)
                self.assertEqual(len(peer.requests),2)
            finally:
                if proc.poll() is None: proc.kill()

    def test_rpc_switch_uses_launch_defaults_and_reports_skipped_records(self):
        self.manage('--set-settings',pack(dict(defaultModel='configured',defaultThinkingLevel='low')))
        self.saved('--session-id','first','--model','old','--thinking','high')
        source=self.wd/'other.jsonl'
        source.write_text(pack(dict(type='session',id='other',version=3,cwd=str(self.wd)))+'\ninvalid\n')
        self.assertEqual(self.manage('--import-session',str(source)),'other\n')
        with self.rpc('--session','first',script={'responses':[stream([dict(content='ok')])]},stderr=b'last at line 2') as c:
            self.assertEqual(c.call('get_state')['model']['id'],'old')
            c.call('switch_session',sessionPath='other')
            state=c.call('get_state')
            self.assertEqual((state['model']['id'],state['thinkingLevel']),('configured','low'))
            c.call('prompt',message='hi')
            c.until('agent_settled')
        req,=[r['body'] for r in c.trace if r['type']=='request']
        self.assertIn('model configured',req['messages'][0]['content'])

    def test_rpc_signal_and_eof_join_once_and_release_pending_ui(self):
        for sig in (None,signal.SIGTERM,signal.SIGHUP):
            with self.rpc(script={'rpc_hooks':True},status=128+sig if sig else 0) as c:
                key=c.send('prompt',message='/confirm')
                self.assertEqual(c.next()['type'],'extension_ui_request')
                if sig: c.proc.send_signal(sig)
                c.proc.stdin.close()
                self.assertEqual(c.next(),dict(id=key,type='response',command='prompt',success=False,error='Cancelled'))

    def test_rpc_eof_during_request_settles_in_its_own_file(self):
        with Server(['']) as peer, self.rpc('--base-url',peer.url,'--model','m') as c:
            c.call('prompt',message='wait')
            self.assertTrue(peer.entered.wait(4))
            c.proc.stdin.close()
            self.assertTrue(c.until('agent_settled')['aborted'])
            self.assertEqual(c.proc.wait(5),0)
        log,=self.logs()
        self.assertEqual(file_rows(log)[-1]['message']['stopReason'],'aborted')

    def test_rpc_session_model_restoration_and_old_authority_not_loaded(self):
        self.saved('--session-id','saved','--model','alpha','--thinking','medium','--allow-effects','shell')
        with self.rpc(script=dict(responses=[stream([dict(content='ok')])],rpc_hooks=True)) as c:
            self.assertEqual(c.call('switch_session',sessionPath='saved'),dict(cancelled=False))
            self.assertEqual(c.call('get_state')['model']['id'],'alpha')
            self.assertEqual(c.call('cycle_thinking_level'),dict(level='high'))
            c.call('set_thinking_level',level='low')
            c.call('prompt',message='next')
            c.until('agent_settled')
            self.assertEqual(c.call('new_session'),dict(cancelled=False))
            self.assertEqual(c.call('get_state')['model']['id'],'mock')
            self.assertEqual(c.call('get_messages'),dict(messages=[]))
        req,=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual((req['model'],req['reasoning_effort']),('alpha','low'))
        self.assertIn('model alpha',req['messages'][0]['content'])
        self.assertEqual([t['function']['name'] for t in req['tools']],['read'])
        self.assertEqual([r['type'] for r in c.trace if r['type'] not in ('event','request')],['bound','shutdown','detach','bound','shutdown','detach','bound','dispose'])
