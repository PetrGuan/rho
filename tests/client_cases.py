"""Use the actual standalone Zig client, with a child we control or an isolated Rho."""
import json
import os
import signal
import subprocess as sp
import sys

from contract import CASES,Server


PEER=r'''
import json,os,sys,time
assert sys.argv[1:]==['--mode','rpc']
assert 'OPENAI_API_KEY' not in os.environ and 'OSC7577_TOKEN' not in os.environ
mode=os.environ['CASE']
def read():
    row=json.loads(sys.stdin.buffer.readline())
    with open('requests','a') as f: f.write(json.dumps(row)+'\n')
    return row
def send(obj,end=b'\n'):
    sys.stdout.buffer.write(json.dumps(obj,ensure_ascii=False).encode()+end);sys.stdout.buffer.flush()
def reply(req,**data):
    return dict(type='response',id=req['id'],command=req['type'],success=True,data=data)
def barrier():
    end=time.monotonic()+5
    while not os.path.exists('callback-fired'):
        assert time.monotonic()<end
        time.sleep(.005)
if mode=='closed_input':
    os.close(0);send(dict(type='ready'));barrier();sys.exit(0)
if mode=='partial': barrier();sys.exit(0)
if mode=='close': sys.stdin.buffer.read();sys.exit(0)
one=read()
if mode.startswith('prompt'):
    assert one['message']=='hello'
    if mode=='prompt_handled':send(reply(one,disposition='handled'))
    elif mode=='prompt_rejected':send(dict(type='response',command='prompt',id=one['id'],success=False,error='rejected'))
    else:
        send(dict(type='agent_start'));send(dict(type='message_update',delta='a\u2028b'))
        send(dict(type='agent_end'))
        if mode!='prompt_timeout':send(dict(type='agent_settled'))
        send(reply(one,disposition='started'))
        if mode=='prompt_warmed':
            two=read();assert two['message']=='second'
            send(dict(type='cache_warm_start'));send(dict(type='entry_appended',entry=dict(type='usage',kind='cache_warm')))
            send(dict(type='cache_warm_end',success=True));send(reply(two,disposition='started'));send(dict(type='agent_start'))
            send(dict(type='entry_appended',entry=dict(type='custom_message',content=[])));send(dict(type='agent_settled'))
    sys.stdin.buffer.read();sys.exit(0)
if mode.startswith('tail_'):
    if mode=='tail_run':send(reply(one,disposition='started'));send(dict(type='agent_start'))
    send(dict(type='ready'));barrier()
    tail=sys.stdin.buffer.read()
    assert tail and b'\n' not in tail
    send(dict(type='response',success=False,command='parse',error='Invalid JSON command'))
    if mode=='tail_run':send(dict(type='message_end'));send(dict(type='agent_settled',aborted=True))
    else:send(reply(one,active=False))
    sys.exit(0)
if mode=='half':
    os.close(0);send(dict(type='ready'));barrier();send(reply(one,done=True));sys.exit(0)
two=read()
if mode=='deep': os.write(1,b'{"type":"oversize","extra":'+b'['*129+b'0'+b']'*129+b'}\n');sys.exit(0)
if mode=='exit': sys.exit(43)
if mode=='signal': os.kill(os.getpid(),15)
if mode=='closed_output': os.close(1);barrier();os._exit(0)
if mode=='wrong': send(dict(reply(one),command='wrong'));sys.exit(0)
if mode=='invalid': os.write(1,b'not-json\n');sys.exit(0)
if mode=='late':
    barrier();send(reply(one));send(reply(two));sys.stdin.buffer.read();sys.exit(0)
if mode=='last':
    send(reply(two),b'');sys.exit(43)
if mode=='large':
    send(reply(one,large='q'*(9*1024*1024)));send(reply(two));sys.exit(0)
assert mode=='reverse'
send(reply(two,n=2),b'\r\n');send(dict(type='progress',id=one['id']))
send(reply(two,n=88));send(dict(type='extension_ui_request',method='confirm',id=one['id']))
answer=read();assert answer==dict(type='extension_ui_response',id=one['id'],confirmed=False)
send(dict(type='delta',text='x\u2028y\u2029z'))
send(reply(one,n=1));sys.stdin.buffer.read()
'''


class ClientCases:
    def drive_client(self,mode,url=None):
        if self.client_probe is None: self.skipTest('requires zig build client-probe or zig build test')
        (self.wd/'callback-fired').unlink(missing_ok=True)
        peer=self.wd/'fake agent'
        peer.write_text(f'#!{sys.executable} -I\n'+PEER);peer.chmod(0o700)
        self.env.update(OPENAI_API_KEY='ignored-synthetic',OSC7577_TOKEN='ignored-synthetic')
        p=sp.run([self.client_probe,mode,self.app if url else peer,self.wd,*([url] if url else [])],
                 env=self.env,cwd=self.wd,input=b'',capture_output=True,timeout=9)
        self.assertEqual((p.returncode,p.stderr),(0,b''),p.stdout[:1000])
        records=list(map(json.loads,p.stdout.splitlines()))
        if mode!='close' and not mode.startswith('prompt'):
            self.assertIn(dict(pending=0),records)
            sent=next(r for r in records if 'one' in r)
            self.assertCountEqual([r['id'] for r in records if 'id' in r],[sent['one'],sent['two']])
        return records

    def test_client_prompt_waiter_does_not_own_an_independent_cache_refresh(self):
        rows=self.drive_client('prompt_warmed')
        events=['agent_start','message_update','agent_end','agent_settled']
        next_run=['agent_start','entry_appended','agent_settled']
        self.assertEqual([r['global'] for r in rows if 'global' in r],events+['cache_warm_start','entry_appended','cache_warm_end']+next_run)
        self.assertEqual([r['event'] for r in rows if 'event' in r],events+next_run)
        self.assertEqual([r['disposition'] for r in rows if 'disposition' in r],['started','started'])

    def test_client_reverse_responses_listener_snapshot_ui_and_duplicate(self):
        rows=self.drive_client('reverse')
        self.assertEqual([r['reply'] for r in rows if 'reply' in r],['clear_queue','get_state'])
        self.assertEqual([json.loads(r['data']) for r in rows if 'reply' in r],[dict(n=2),dict(n=1)])
        self.assertEqual([r['first'] for r in rows if 'first' in r],['progress'])
        self.assertEqual([r['event'] for r in rows if 'event' in r],['progress','extension_ui_request','delta'])
        self.assertEqual(rows[-1],dict(exit=0))
        self.assertEqual(len((self.wd/'requests').read_text().splitlines()),3)

    def test_client_timeout_only_removes_that_waiter_without_resending(self):
        rows=self.drive_client('late')
        one=rows[0]['one']
        self.assertIn(dict(id=one,failed='timeout'),rows)
        self.assertEqual([r['reply'] for r in rows if 'reply' in r],['clear_queue'])
        self.assertFalse(any('event' in r for r in rows))
        self.assertEqual(len((self.wd/'requests').read_text().splitlines()),2)

    def test_client_process_exit_signal_and_output_eof_are_distinct(self):
        for mode,reason,last in [('exit','process_exited',dict(exit=43)),('signal','process_exited',dict(signal=signal.SIGTERM)),
                                 ('closed_output','output_closed',dict(exit=0)),('closed_input','write_failed',dict(exit=0)),
                                 ('close','stopped',dict(exit=0))]:
            rows=self.drive_client(mode)
            self.assertEqual([r['failed'] for r in rows if 'failed' in r],[reason]*2,(mode,rows))
            self.assertEqual(rows[-1],last)
        rows=self.drive_client('last')
        self.assertEqual([r['reply'] for r in rows if 'reply' in r],['clear_queue'])
        self.assertIn(dict(id=rows[0]['one'],failed='process_exited'),rows)
        self.assertEqual(rows[-1],dict(exit=43))

    def test_client_broken_input_still_drains_earlier_written_requests(self):
        rows=self.drive_client('half')
        ids=next(r for r in rows if 'one' in r)
        self.assertIn(dict(id=ids['two'],failed='write_failed'),rows)
        ack,=[r for r in rows if r.get('id')==ids['one']]
        self.assertEqual((ack['reply'],json.loads(ack['data'])),('get_state',dict(done=True)))
        self.assertEqual(len((self.wd/'requests').read_text().splitlines()),1)

    def test_client_partial_eof_parse_failure_does_not_hide_an_older_response_or_settlement(self):
        for mode in ('tail_ack','tail_run'):
            rows=self.drive_client(mode)
            ids=next(r for r in rows if 'one' in r)
            self.assertIn(dict(id=ids['two'],failed='timeout'),rows)
            self.assertIn(dict(answer_error='Disconnected'),rows)
            first,=[r for r in rows if r.get('id')==ids['one']]
            self.assertTrue(first.get('ok'),rows)
            self.assertFalse(any('step_error' in r for r in rows))
            self.assertEqual(rows[-1],dict(exit=0))
            if mode=='tail_run':
                self.assertEqual([r['event'] for r in rows if 'event' in r],['agent_start','ready','message_end','agent_settled'])

    def test_client_partial_frame_timeout_does_not_append_the_next_command(self):
        rows=self.drive_client('partial')
        self.assertIn(dict(id=rows[0]['one'],failed='timeout'),rows)
        self.assertIn(dict(id=rows[0]['two'],failed='write_failed'),rows)
        self.assertFalse((self.wd/'requests').exists())

    def test_client_large_reply_and_bad_envelope_are_not_matched_as_other_commands(self):
        for mode in ('wrong','invalid'):
            rows=self.drive_client(mode)
            self.assertIn(dict(step_error='InvalidRpcRecord'),rows)
            self.assertEqual([r['failed'] for r in rows if 'failed' in r],['protocol_error']*2)
        deep=self.drive_client('deep')
        self.assertIn(dict(step_error='LimitExceeded'),deep)
        self.assertFalse(any('event' in r for r in deep))
        rows=self.drive_client('large')
        self.assertEqual([r['reply'] for r in rows if 'reply' in r],['get_state','clear_queue'])
        self.assertGreater(next(r['size'] for r in rows if 'size' in r),9*1048576)

    def test_client_prompt_subscribes_before_write_and_uses_settlement(self):
        rows=self.drive_client('prompt_early')
        self.assertEqual([r['event'] for r in rows if 'event' in r],['agent_start','message_update','agent_end','agent_settled'])
        self.assertIn(dict(disposition='started'),rows)
        self.assertIn(dict(disposition='handled'),self.drive_client('prompt_handled'))
        rejected=self.drive_client('prompt_rejected')
        self.assertIn(dict(prompt_error='CommandRejected'),rejected)
        self.assertIn(dict(rejected='rejected'),rejected)
        rows=self.drive_client('prompt_timeout')
        self.assertIn(dict(prompt_error='SettlementTimeout'),rows)
        self.assertIn(dict(retry='UnattributableRun'),rows)
        self.assertEqual(len((self.wd/'requests').read_text().splitlines()),4)

    def test_client_drives_real_agent_clone_and_state_without_a_js_runtime(self):
        (self.wd/'example.txt').write_text('sample-123\n')
        with Server(CASES['read']) as srv:
            rows=self.drive_client('prompt_real',srv.url)
        self.assertEqual(len(srv.requests),2)
        self.assertEqual(srv.requests[1]['messages'][-1]['content'],'sample-123\n')
        events=[r['event'] for r in rows if 'event' in r]
        self.assertEqual((events[0],events[-1]),('agent_start','agent_settled'))
        self.assertEqual(events.count('tool_execution_end'),1)
        replies=[r for r in rows if 'reply' in r]
        self.assertEqual([r['reply'] for r in replies],['clone','get_state'])
        self.assertTrue(all(r['ok'] for r in replies))
        self.assertEqual(json.loads(replies[0]['data']),dict(cancelled=False))
        self.assertFalse(json.loads(replies[1]['data'])['isStreaming'])
        self.assertEqual(rows[-1],dict(exit=0))
        self.assertFalse(self.logs())
