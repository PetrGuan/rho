"""Black-box checks. Only temporary directories and a loopback HTTP fixture; no Pi or account."""
import base64
import copy
import json
import os
from pathlib import Path
import queue
import select
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import unittest

from contract import CASES, SYSTEM, Server, isolated, load, normalized, pack, read_call, stream

APP, REPLAY = [Path(name).resolve() for name in sys.argv[1:3]]
del sys.argv[1:3]
PROMPT = ['--no-session', '--system-prompt', SYSTEM, '-p', 'inspect']
READ = dict(name='read', description='Read a text file within the working directory. Returns at most 2000 lines or 50KB. Use offset (1-based) and limit to continue.',
            parameters=dict(type='object', required=['path'], properties=dict(path=dict(type='string'),
                offset=dict(type='integer', minimum=1), limit=dict(type='integer', minimum=0)), additionalProperties=False))
MISSING = "ENOENT: no such file or directory, access '$WORK/missing.txt'"


def lines(raw):
    assert not raw or raw.endswith(b'\n'), 'incomplete last line'
    return [json.loads(line) for line in raw.split(b'\n')[:-1]]


def expected_events(data):
    """Assert Pi's exact values before accounting for the documented M1 wire differences."""
    def adapt(v):
        if isinstance(v, list):
            return [adapt(x) for x in v]
        if not isinstance(v, dict):
            return 'FileNotFound' if v == MISSING else v
        v = dict(v)
        if v.get('role') == 'system':
            assert v['content'] == '' and [d['name'] for d in v['toolsAdded']] == ['read']
            v['content'] = [dict(type='text', text='\n\n'.join(v.pop('sections').values()))]
            v['toolsAdded'] = [READ]  # M1 has no image read or paths outside cwd.
        if 'cost' in v:
            cost = v.pop('cost')  # No prices for user-supplied local models.
            assert set(cost) >= {'input', 'output', 'cacheRead', 'cacheWrite', 'total'} and not any(cost.values())
        if 'details' in v:
            assert v.pop('details') == {}
        return {k: adapt(value) for k, value in v.items()}

    if 'rpc' in data:
        # The upstream cancellation was triggered through RPC; Rho's test provider injects it.
        events = data['rpc']['stdout']
        assert events[0]['data'] == {'disposition': 'started'} and events[-1]['command'] == 'abort'
        return adapt(events[1:-1])
    return adapt(data['json']['stdout'])


def expected_requests(data):
    reqs = copy.deepcopy(data['requests'])
    for req in reqs:
        # Rho doesn't force the catalog defaults on local servers.
        assert req.pop('store') is False and req.pop('max_completion_tokens') == 16384
        assert len(req['tools']) == 1 and req['tools'][0]['function']['name'] == 'read'
        req['tools'][0]['function'] = READ
        for m in req['messages']:
            if m.get('content') == MISSING:
                m['content'] = 'FileNotFound'
    return reqs


class Case(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.wd = Path(directory.name).resolve()
        self.env = isolated(self.wd)
        self.script = self.wd / 'replay.json'
        self.env['RHO_TEST_SCRIPT'] = str(self.script)

    def replay(self, responses, args=PROMPT, stdin=b'', **opts):
        self.script.write_text(pack(dict(responses=responses, **opts)))
        with tempfile.TemporaryFile() as log:
            env = dict(self.env, RHO_TEST_TRACE_FD=str(log.fileno()))
            p = subprocess.run([REPLAY, *args], cwd=self.wd, input=stdin, capture_output=True,
                               env=env, timeout=12, pass_fds=(log.fileno(),))
            log.seek(0)
            records = lines(log.read())
        self.assertEqual([r['type'] for r in records].count('dispose'), 1, p.stderr[:1000])
        self.assertEqual(records[-1], {'type': 'dispose'})
        requests = [r['body'] for r in records if r['type'] == 'request']
        events = [r['event'] for r in records if r['type'] == 'event']
        return p, normalized(requests, self.wd), normalized(events, self.wd)

    def test_version_and_build_separation(self):
        for exe in APP, REPLAY:
            p = subprocess.run([exe, '--version'], cwd=self.wd, env=self.env, capture_output=True, timeout=4)
            self.assertEqual((p.returncode, p.stdout, p.stderr), (0, b'rho 0.1.0-dev\n', b''))
        self.assertFalse(list(self.wd.iterdir()))
        self.assertNotIn(b'RHO_TEST_SCRIPT', APP.read_bytes())
        self.assertNotIn(b'ScriptExhausted', APP.read_bytes())
        for args in (['--mode', 'bad'], ['-x'], ['--mode', 'rpc', '@a'], ['--unknown=x'], ['-p', 'inspect']):
            p = subprocess.run([APP, *args], cwd=self.wd, env=self.env, capture_output=True, timeout=4)
            self.assertEqual((p.returncode, p.stdout), (1, b''))
            self.assertTrue(p.stderr)

    def test_differential_all_cases(self):
        for name in CASES:
            with self.subTest(case=name):
                data = load(name)
                (self.wd / 'example.txt').write_text(data['input'])
                expected = expected_events(data)
                for size in (1, 137):
                    p, requests, events = self.replay(data['responses'], chunk=size, cancel_on_request=1 if name == 'cancel' else None)
                    self.assertEqual(requests, expected_requests(data))
                    self.assertEqual(events, expected[1:] if name != 'cancel' else expected)
                    if name == 'cancel':
                        self.assertEqual((p.returncode, p.stdout, p.stderr), (1, b'', b'Request aborted\n'))
                    else:
                        for attr, field in [('stdout','stdout'), ('stderr','stderr'), ('returncode','exit')]:
                            actual = getattr(p, attr)
                            self.assertEqual(actual.decode() if isinstance(actual, bytes) else actual, data['text'][field])
                self.assertEqual(sorted(p.name for p in self.wd.iterdir()), ['example.txt', 'replay.json'])
                if name == 'read':
                    self.assertEqual(len(requests), 2)
                    self.assertEqual(sum(e['type'] == 'tool_execution_start' for e in events), 1)
                    self.assertEqual(requests[-1]['messages'][-1], dict(role='tool', content=data['input'], tool_call_id='read-id'))
                    self.assertEqual([e['type'] for e in events[-3:]], ['turn_end','agent_end','agent_settled'])

    def test_real_cli_json_against_loopback_and_pi(self):
        for name in ('read','missing','length','eof'):
            with self.subTest(case=name):
                data = load(name)
                (self.wd / 'example.txt').write_text(data['input'])
                with Server(data['responses']) as server:
                    p = subprocess.run([APP, '--model', 'mock', '--base-url', server.url, '--mode', 'json', *PROMPT],
                                       input=b'', cwd=self.wd, env=self.env, capture_output=True, timeout=10)
                self.assertEqual((p.returncode, p.stderr.decode()), (data['json']['exit'], data['json']['stderr']))
                self.assertEqual(normalized(server.requests, self.wd), expected_requests(data))
                self.assertEqual(normalized(lines(p.stdout), self.wd), expected_events(data))

    def test_comparator_rejects_sequence_and_payload_changes(self):
        data = load('read')
        expected = expected_events(data)
        for kind in ('duplicate','swap','token'):
            mutated = copy.deepcopy(expected)
            i = next(i for i,e in enumerate(mutated) if e.get('message',{}).get('role') == 'toolResult')
            if kind == 'duplicate':
                mutated.insert(i, mutated[i])
            if kind == 'swap':
                mutated[i], mutated[i+1] = mutated[i+1], mutated[i]
            if kind == 'token':
                mutated[-2]['messages'][-1]['usage']['input'] += 1
            with self.assertRaises(AssertionError):
                self.assertEqual(normalized(mutated, self.wd), expected)

    def test_exhaustion_no_fallback(self):
        p, req, events = self.replay([read_call('absent')])
        self.assertEqual(len(req), 1)
        self.assertEqual(p.returncode, 1)
        self.assertIn(b'ScriptExhausted', p.stderr)
        self.assertEqual(events[-3]['message']['stopReason'], 'error')

    def test_input_order_and_tool_selection(self):
        for name, data in [('file', b'\xef\xbb\xbfHello'), ('two', b'two\n'), ('empty', b'')]:
            (self.wd / name).write_bytes(data)
        answer = stream([dict(content='answer')])
        other = stream([dict(content='second')])
        p, req, _ = self.replay([answer, other], ['--no-tools', '-p', '--model', 'm', '@file','@empty','@two','def','ghi'], b'  abc\n')
        self.assertEqual((p.returncode, p.stdout), (0, b'second\n'))
        self.assertEqual(req[0]['messages'][1]['content'][0]['text'], 'abc<file name="$WORK/file">\nHello\n</file>\n<file name="$WORK/two">\ntwo\n\n</file>\ndef')
        self.assertEqual(req[1]['messages'][-1]['content'][0]['text'], 'ghi')
        self.assertNotIn('tools', req[0])
        self.assertIn('$WORK', req[0]['messages'][0]['content'])
        p, req, _ = self.replay([answer, other], ['-p', 'def','ghi'], b'  abc\n')
        self.assertEqual([r['messages'][-1]['content'][0]['text'] for r in req], ['abcdef','ghi'])
        p, req, _ = self.replay([answer], ['-p','@file','@absent','foo'])
        self.assertEqual((p.returncode,p.stdout,req), (1,b'',[]))
        self.assertIn(b'FileNotFound',p.stderr)
        p, req, _ = self.replay([], ['-p'], b'  \t\n ')
        self.assertEqual((p.returncode,p.stdout,req), (1,b'',[]))

    def test_images_retain_bytes_or_only_a_hint(self):
        data = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII='
        (self.wd/'one.bin').write_bytes(base64.b64decode(data))
        (self.wd/'bad.png').write_bytes(b'\x89PNG\r\n\x1a\nbroken')
        p, req, _ = self.replay([stream([dict(content='ok')])], ['-p','@one.bin','@bad.png','check'])
        self.assertEqual(p.returncode,0,p.stderr)
        content = req[0]['messages'][1]['content']
        self.assertEqual(len(content), 2, content)
        self.assertEqual(content[1]['image_url']['url'], 'data:image/png;base64,' + data)
        self.assertEqual(content[0]['text'], '<file name="$WORK/one.bin"></file>\n<file name="$WORK/bad.png">[Image omitted: could not be converted to a supported inline image format.]</file>\ncheck')

    def test_bmp_converts_without_resizing(self):
        # A single blue BGR pixel and a padding byte, no third-party sample data.
        bmp = struct.pack('<2sIHHIIIIHHIIIIII', b'BM', 58, 0, 0, 54, 40, 1, 1, 1, 24, 0, 4, 0, 0, 0, 0)
        (self.wd/'pixel.bmp').write_bytes(bmp + b'\xff\0\0\0')
        p, req, _ = self.replay([stream([dict(content='ok')])], ['-p','@pixel.bmp'])
        self.assertEqual(p.returncode, 0, p.stderr)
        original, converted = req[0]['messages'][1]['content']
        self.assertIn('converted from image/bmp to image/png', original['text'])
        png = base64.b64decode(converted['image_url']['url'].split(',')[1])
        self.assertEqual(png[:8], b'\x89PNG\r\n\x1a\n')
        self.assertEqual(struct.unpack('>II', png[16:24]), (1,1))

    def test_read_matches_whole_file_utf8_and_exact_limits(self):
        path = self.wd/'example.txt'
        data = b'\xef\xbb\xbf' + b'a' * (32768-4) + '月🌊'.encode() + b'\n\xed\xa0\x80\r\n\xe2\x82'
        for raw in (data, b'word\n'*2000, b'abcd' * (50*1024//4), b''):
            path.write_bytes(raw)
            p, requests, _ = self.replay(CASES['read'])
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertEqual(requests[-1]['messages'][-1]['content'], raw.decode(errors='replace'))
        path.write_bytes(b'one\ntwo\nthree\n')
        p, requests, events = self.replay([read_call('example.txt', extra=dict(offset='2',limit='1')), CASES['read'][1]])
        self.assertEqual(p.returncode,0,p.stderr)
        response = requests[-1]['messages']
        self.assertEqual(response[-1]['content'], 'two\n\n[2 more lines in file. Use offset=3 to continue.]')
        self.assertEqual(json.loads(response[-2]['tool_calls'][0]['function']['arguments'])['offset'],'2')
        self.assertEqual(events[-2]['messages'][2]['content'][-1]['arguments']['limit'],'1')

    def test_tree_boundary_rejects_symlinks_and_outside_files(self):
        with tempfile.TemporaryDirectory() as private:
            other = Path(private)/'not-granted'
            other.write_text('outside-contents')
            (self.wd/'link').symlink_to(other)
            (self.wd/'dir').symlink_to(Path(private))
            os.mkfifo(self.wd/'pipe')
            for path in ('link','dir/not-granted','pipe',str(other),'../not-granted','\x00file'):
                p, req, events = self.replay([read_call(path), stream([dict(content='denied')])])
                self.assertEqual(p.stdout,b'denied\n',p.stderr)
                self.assertNotIn('outside-contents', pack(req))
                self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'))

    def test_length_and_missing_finish(self):
        (self.wd/'example.txt').write_text('do-not-execute')
        p, req, events = self.replay([read_call('example.txt','length')])
        self.assertEqual((p.returncode, p.stdout, len(req)), (1,b'look\n',1))
        self.assertNotIn('do-not-execute',pack(events))
        self.assertTrue(events[-3]['toolResults'][0]['isError'])
        p, _, events = self.replay([CASES['eof'][0]+'data: [DONE]'], require_finish=False)
        self.assertEqual(p.stdout, b'partial\n')
        self.assertEqual(events[-3]['message']['stopReason'],'stop')

    def test_json_subscribe_before_bind_and_backpressure(self):
        part = 'hi月'*128
        count = 512
        data = stream([dict(content=part)]*count)
        p, req, events = self.replay([data], ['--mode','json','--thinking','invalid','-p','hi'], chunk=701, append_on_bind=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn(b'warning',p.stderr)
        rows = lines(p.stdout)
        self.assertEqual([r['type'] for r in rows[:2]], ['session','entry_appended'])
        self.assertEqual(rows[1]['entry']['content'][0]['text'],'bound')
        self.assertEqual(req[0]['messages'][1]['content'][0]['text'],'bound')
        self.assertEqual(events,normalized(rows[1:],self.wd))
        updates = [e for e in rows if e['type']=='message_update']
        self.assertTrue(all('partial' not in e['assistantMessageEvent'] and 'message' not in e and 'usage' in e for e in updates))
        self.assertEqual(''.join(e['assistantMessageEvent'].get('delta','') for e in updates),part*count)
        self.assertEqual(rows[-3]['message']['content'][0]['text'],part*count)
        self.assertLess(len(p.stdout), len(data)*8)

    def test_slow_pipe_is_lossless_in_print_and_json(self):
        text = '界' * 131072
        self.script.write_text(pack(dict(chunk=4096,responses=[stream([dict(content=text)])])))
        for mode in ('text','json'):
            with subprocess.Popen([REPLAY,'--mode',mode,*PROMPT], env=self.env, cwd=self.wd,
                                  stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
                try:
                    buf = bytearray()
                    while True:
                        self.assertTrue(select.select([child.stdout],[],[],6)[0], 'stalled pipe')
                        block = os.read(child.stdout.fileno(), 997)
                        if not block: break
                        buf.extend(block)
                    self.assertEqual(child.wait(timeout=4),0)
                    self.assertFalse(child.stderr.read())
                    if mode=='text':
                        self.assertEqual(buf,(text+'\n').encode())
                    else:
                        records = lines(buf)
                        self.assertEqual(records[-1]['type'],'agent_settled')
                        self.assertEqual(records[-3]['message']['content'][0]['text'],text)
                finally:
                    if child.poll() is None: child.kill()

    def test_rpc_without_eof_subscribe_before_rebind(self):
        self.script.write_text(pack(dict(responses=[], append_on_bind=True)))
        with subprocess.Popen([REPLAY,'--mode','rpc','-p'], stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=self.wd,env=self.env) as p:
            try:
                q = queue.Queue()
                reader = threading.Thread(target=lambda: [q.put(json.loads(s)) for s in p.stdout],daemon=True)
                reader.start()
                self.assertEqual(q.get(timeout=4)['type'],'entry_appended')
                def send(kind):
                    p.stdin.write(pack(dict(id='a\u2028字\u2029',type=kind)).encode()+b'\r\n');p.stdin.flush()
                p.stdin.write(b'\xff\n{\n')
                send('get_state')
                for _ in range(2):
                    self.assertEqual(q.get(timeout=4)['command'], 'parse')
                state = q.get(timeout=4)
                self.assertEqual(state['id'],'a\u2028字\u2029')
                self.assertEqual(state['data']['messageCount'],1)
                send('new_session')
                self.assertEqual(q.get(timeout=4)['type'],'entry_appended')
                self.assertEqual(q.get(timeout=4)['command'],'new_session')
                send('get_state')
                replaced = q.get(timeout=4)['data']
                self.assertNotEqual(state['data']['sessionId'],replaced['sessionId'])
                self.assertEqual(replaced['messageCount'],1)
                p.stdin.close()
                self.assertEqual(p.wait(4),0)
                reader.join(4)
                self.assertFalse(reader.is_alive())
                self.assertTrue(q.empty())
            finally:
                if p.poll() is None: p.kill()

    def test_abort_real_request(self):
        for sig in (signal.SIGTERM, signal.SIGHUP):
            with Server(['']) as srv, subprocess.Popen([APP,'--base-url',srv.url,'--model','mock',*PROMPT],
                    stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=self.env,cwd=self.wd) as child:
                try:
                    self.assertTrue(srv.entered.wait(4))
                    child.send_signal(sig)
                    out, _ = child.communicate(timeout=5)
                    self.assertEqual((child.returncode,out),(128+sig,b''))
                finally:
                    srv.release.set()
                    if child.poll() is None: child.kill()

    def test_signal_while_disposing(self):
        self.script.write_text(pack(dict(responses=[stream([dict(content='ok')])])))
        for sig,repeat in [(signal.SIGTERM,False),(signal.SIGHUP,False),(signal.SIGTERM,True)]:
            source, sink = os.pipe()
            hold, control = os.pipe()
            env = dict(self.env, RHO_TEST_TRACE_FD=str(sink), RHO_TEST_HOLD_FD=str(hold))
            with os.fdopen(source,'rb') as log, subprocess.Popen([REPLAY,*PROMPT], pass_fds=(sink,hold),
                    stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=env,cwd=self.wd) as child:
                os.close(sink); os.close(hold)
                try:
                    q = queue.Queue()
                    reader = threading.Thread(target=lambda: [q.put(json.loads(s)) for s in log],daemon=True)
                    reader.start()
                    while q.get(timeout=4)['type']!='dispose': pass
                    child.send_signal(sig)
                    os.write(control,b'?')
                    self.assertEqual(q.get(timeout=4),dict(type='holding',status=128+sig))
                    if repeat: child.send_signal(sig)
                    else: os.write(control,b'.')
                    out, err = child.communicate(timeout=4)
                    self.assertEqual((child.returncode,out,err), (128+sig,b'ok\n',b''))
                    reader.join(4)
                    self.assertTrue(q.empty())
                finally:
                    os.close(control)
                    if child.poll() is None: child.kill()


if __name__ == '__main__':
    unittest.main(verbosity=2)
