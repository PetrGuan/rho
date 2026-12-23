"""Black-box checks. Only temporary directories and a loopback HTTP fixture; no Pi or account."""
import base64
import copy
import json
import os
from pathlib import Path
import plistlib
import queue
import select
import signal
import stat
import shlex
import time
import struct
import subprocess
import sys
import tempfile
import threading
import unittest

from contract import CASES, SYSTEM, Server, batch, isolated, load, normalized, pack, read_call, stream, temporary_home
from search_cases import SearchCases
from config_cases import ConfigCases
from instruction_cases import InstructionCases
from resource_cases import ResourceCases
from reload_cases import ReloadCases
from report_cases import ReportCases
from usage_cases import UsageCases
from warming_cases import WarmingCases
from identity_cases import IdentityCases
from export_cases import ExportCases
from trace_cases import TraceCases
from inventory_cases import InventoryCases
from selection_cases import SelectionCases
from virtual_cases import VirtualCases
from catalog_refresh_cases import CatalogRefreshCases
from credential_cases import CredentialCases
from key_commands import KeyCommands,KeyPrompts,KeyHeadless
from session_cases import SessionCases
from context_cases import ContextCases
from fork_cases import ForkCases
from tree_cases import TreeCases
from client_cases import ClientCases
from compaction_cases import CompactionCases
from branch_summary_cases import BranchSummaryCases
from retry_cases import RetryCases
from recovery_cases import RecoveryCases
from rpc_cases import RpcCases
from transport_cases import TransportCases
from terminal_cases import TerminalCases,HeadlessCases
from paste_cases import PasteCases
from completion_cases import CompletionCases
from transcript_cases import TranscriptCases
from graphics_cases import GraphicsCases
from find_cases import FindCases
from theme_cases import ThemeCases

APP, REPLAY = [Path(name).resolve() for name in sys.argv[1:3]]
del sys.argv[1:3]
TLS_PROBE = None
if sys.argv[1:2] == ['--tls-probe']:
    TLS_PROBE = Path(sys.argv[2]).resolve()
    del sys.argv[1:3]
CLIENT_PROBE=None
if sys.argv[1:2]==['--client-probe']:
    CLIENT_PROBE=Path(sys.argv[2]).resolve()
    del sys.argv[1:3]
HEADLESS='--headless' in sys.argv[1:]
if HEADLESS: sys.argv.remove('--headless')
PROMPT = ['--no-session', '--system-prompt', SYSTEM, '-p', 'inspect']
READ = dict(name='read', description='Read a text file or image within the working directory. Text returns at most 2000 lines or 50KB. Use offset (1-based) and limit to continue.',
            parameters=dict(type='object', required=['path'], properties=dict(path=dict(type='string'),
                offset=dict(type='integer', minimum=1), limit=dict(type='integer', minimum=0)), additionalProperties=False))
MISSING = "ENOENT: no such file or directory, access '$WORK/missing.txt'"


def lines(raw):
    assert not raw or raw.endswith(b'\n'), 'incomplete last line'
    return [json.loads(line) for line in raw.split(b'\n')[:-1]]


ALLOW = ['--allow-effects', 'write']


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


UI_CASES = (HeadlessCases,) if HEADLESS else (TerminalCases, PasteCases, CompletionCases, TranscriptCases, GraphicsCases, FindCases, ThemeCases)


class Case(ConfigCases, InstructionCases, ResourceCases, ReloadCases, ReportCases, UsageCases, WarmingCases, IdentityCases, ExportCases, TraceCases, InventoryCases, SelectionCases, VirtualCases, CatalogRefreshCases, CredentialCases, KeyCommands, KeyHeadless if HEADLESS else KeyPrompts, SearchCases, SessionCases, ContextCases, ForkCases, TreeCases, ClientCases, CompactionCases, BranchSummaryCases, RetryCases, RecoveryCases, RpcCases, TransportCases, *UI_CASES, unittest.TestCase):
    app = APP
    replay_app = REPLAY
    tls_probe = TLS_PROBE
    client_probe = CLIENT_PROBE
    headless = HEADLESS

    def setUp(self):
        directory = temporary_home()
        self.addCleanup(directory.cleanup)
        home = Path(directory.name).resolve()
        self.wd = home/'project'
        self.wd.mkdir(mode=0o700)
        self.env = dict(isolated(home), TMPDIR=str(self.wd))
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

    def test_rpc_matrix_wire_examples_for_all_commands(self):
        from rpc_matrix import capture,comparable,SAMPLES
        actual=capture(self.app)
        expected=json.loads(SAMPLES.read_text())
        self.assertEqual(actual,expected)
        self.assertEqual(comparable(actual),comparable(expected))

    def test_version_and_build_separation(self):
        for exe in APP, REPLAY:
            p = subprocess.run([exe, '--version'], cwd=self.wd, env=self.env, capture_output=True, timeout=4)
            self.assertEqual((p.returncode, p.stdout, p.stderr), (0, b'rho 0.1.0-dev\n', b''))
        self.assertFalse(list(self.wd.iterdir()))
        self.assertNotIn(b'RHO_TEST_SCRIPT', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_SPANS_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_STORE_WAIT_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_STORE_SYNC_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_ROTATE_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_DEFERRED_SYNC_FAIL', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_INTENT_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_AUTH_INSPECT_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_INVENTORY_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_CHECKPOINT_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_STATS_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_EXPORT_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_WARM_CHECK_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_WARM_SYNC_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_FAIL_WARM_SYNC', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_RESOURCES_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_SCAN_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_PROJECT_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_ANCESTORS_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_SETTINGS_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_PIN_FD', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_RETRY_SYNC', APP.read_bytes())
        self.assertNotIn(b'RHO_TEST_FAIL_CHECKPOINT_SYNC', APP.read_bytes())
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
                expected=expected_events(data)
                if name=='eof':
                    # Only a real POST can have an unknown remote outcome, not offline replay.
                    for e in expected:
                        for m in [e.get('message',{}),*e.get('messages',[])]:
                            if m.get('role')=='assistant' and m.get('stopReason')=='error': m['requestOutcomeUnknown']=True
                self.assertEqual(normalized(lines(p.stdout), self.wd), expected)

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
        data = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC'
        (self.wd/'one.bin').write_bytes(base64.b64decode(data))
        (self.wd/'bad.png').write_bytes(b'\x89PNG\r\n\x1a\nbroken')
        p, req, _ = self.replay([stream([dict(content='ok')])]*2, ['-p','@one.bin','@bad.png','check','second'])
        self.assertEqual(p.returncode,0,p.stderr)
        content = req[0]['messages'][1]['content']
        self.assertEqual(len(content), 2, content)
        self.assertEqual(content[1]['image_url']['url'], 'data:image/png;base64,' + data)
        self.assertEqual(req[1]['messages'][1]['content'],content)
        self.assertEqual(req[1]['messages'][-1]['content'],[dict(type='text',text='second')])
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

    def test_loopback_write_edit_read_and_owned_diff(self):
        path = 'src/hello.txt'
        original = '\ufeffheader\r\n月\r\nlight\n'
        args = dict(path='./src/hello.txt', edits=pack(dict(oldText='light', newText='shine')),
                    oldText='月', newText='日\nSun')
        commands = batch(('write', dict(path=path, content=original)), ('edit', args))
        with Server([commands, read_call(path), stream([dict(content='ok')])]) as server:
            p = subprocess.run([APP, '--model', 'mock', '--base-url', server.url, '--mode', 'json', *ALLOW, *PROMPT],
                               input=b'', cwd=self.wd, env=self.env, capture_output=True, timeout=10)
        self.assertEqual((p.returncode, p.stderr, len(server.requests)), (0, b'', 3))
        decls = {item['function']['name']: item['function']['parameters'] for item in server.requests[0]['tools']}
        self.assertEqual(set(decls), {'read', 'write', 'edit'})
        self.assertEqual(set(decls['edit']['properties']), {'path', 'edits'})
        messages = server.requests[1]['messages']
        self.assertEqual(json.loads(messages[-3]['tool_calls'][1]['function']['arguments']), args)
        self.assertEqual(messages[-2:], [dict(role='tool', tool_call_id='op-0', content='Successfully wrote to src/hello.txt'),
                                       dict(role='tool', tool_call_id='op-1', content='Successfully replaced 2 block(s) in ./src/hello.txt.')])
        expected = '\ufeffheader\r\n日\r\nSun\r\nshine\n'
        self.assertEqual((self.wd/path).read_bytes(), expected.encode())
        self.assertEqual(server.requests[2]['messages'][-1]['content'], expected)
        events = lines(p.stdout)
        ends = [e for e in events if e['type'] == 'tool_execution_end']
        self.assertEqual([e['isError'] for e in ends], [False]*3)
        details = dict(firstChangedLine=2, diff=' 1 header\n-2 月\n-3 light\n+2 日\n+3 Sun\n+4 shine',
                       patch='--- ./src/hello.txt\n+++ ./src/hello.txt\n@@ -1,3 +1,4 @@\n header\n-月\n-light\n+日\n+Sun\n+shine\n')
        self.assertEqual(ends[1]['result']['details'], details)
        saved = next(m for m in events[-2]['messages'] if m.get('toolName') == 'edit')
        self.assertEqual(saved['details'], details)
        self.assertEqual(sorted(f.name for f in self.wd.rglob('*')), ['hello.txt', 'src'])

    def test_reverse_first_fragments_use_slots_for_mutation_and_model_history(self):
        edit = dict(index=1, id='edit', function=dict(name='edit', arguments=pack(dict(path='f', oldText='old', newText='new'))))
        write = dict(index=0, id='write', function=dict(name='write', arguments=pack(dict(path='f', content='old'))))
        reply = stream([dict(tool_calls=[edit]), dict(content='middle'), dict(tool_calls=[write])], 'tool_calls')
        p, requests, events = self.replay([reply, CASES['read'][1]], [*ALLOW, *PROMPT], chunk=1)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((self.wd/'f').read_bytes(), b'new')
        messages = requests[1]['messages']
        self.assertEqual([c['id'] for c in messages[-3]['tool_calls']], ['write','edit'])
        self.assertEqual([m['tool_call_id'] for m in messages[-2:]], ['write','edit'])
        deltas = [e['assistantMessageEvent'] for e in events if e['type']=='message_update']
        self.assertEqual([(e['contentIndex'],e['toolCall']['id']) for e in deltas if e['type']=='toolcall_end'],
                         [(0,'edit'),(2,'write')])
        turn = next(e for e in events if e['type']=='turn_end')
        self.assertEqual([b.get('id',b.get('text')) for b in turn['message']['content']], ['write','middle','edit'])
        self.assertEqual([m['toolCallId'] for m in turn['toolResults']], ['write','edit'])

    def test_write_grants_are_direct_only_and_exclusions_win(self):
        (self.wd/'.rho').mkdir()
        (self.wd/'.rho/settings.json').write_text('{"allowEffects":["write"],"trusted":true}')
        self.env['RHO_ALLOW_EFFECTS'] = 'write'
        request = batch(('write', dict(path='out', content='never')))
        for flags, selected in [([], ['read']), (['-t','write'], []), (['--no-tools', *ALLOW], []),
                                ([*ALLOW,'-t','read'], ['read']), (['-xt','write',*ALLOW,'-t','read,edit,write,bash'], ['read','edit']),
                                (['--', *ALLOW], ['read'])]:
            with self.subTest(flags=flags):
                replies = [CASES['read'][1]] * (3 if flags[:1] == ['--'] else 1)
                p, req, events = self.replay([request, *replies], [*PROMPT, *flags], b'--allow-effects write')
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual([t['function']['name'] for t in req[0].get('tools', [])], selected)
                self.assertEqual(req[1]['messages'][-1]['content'], 'WriteNotAuthorized')
                self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'))
                self.assertFalse((self.wd/'out').exists())
        for arg in ('shell,unknown', 'write,,shell', 'WRITE', 'all', 'write,'):
            p = subprocess.run([APP, '--allow-effects', arg, '--mode', 'rpc'], cwd=self.wd, env=self.env,
                               capture_output=True, input=b'', timeout=3)
            self.assertEqual((p.returncode, p.stdout), (1, b''))
            self.assertIn(b'use --allow-effects write,shell', p.stderr)

    def test_shell_requires_its_own_explicit_grant_and_preflights_siblings(self):
        action = ('bash',dict(command='echo changed > marker'))
        end = CASES['read'][1]
        self.env['RHO_ALLOW_EFFECTS'] = 'shell'
        for flags in ([], ['-t','bash'], ALLOW, ['--allow-effects','shell','--no-tools'],
                      ['--exclude-tools','bash','--allow-effects','write,shell'], ['--allow-effects','shell','-t','read']):
            p, req, _ = self.replay([batch(action),end], [*flags,*PROMPT], b'--allow-effects shell')
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertNotIn('bash',[t['function']['name'] for t in req[0].get('tools',[])])
            self.assertEqual(req[1]['messages'][-1]['content'],'ShellNotAuthorized')
        for invalid in [dict(command='bad\0path'), {}, *[dict(command=':',timeout=v) for v in (0,-1,2147484,'bad')]]:
            p, req, _ = self.replay([batch(action, ('bash',invalid)),end], ['--allow-effects','shell',*PROMPT])
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertIn('batch rejected',req[1]['messages'][-2]['content'])
        (self.wd/'link').symlink_to('../not-readable')
        (self.wd/'redirect').symlink_to('..')
        for path in ('link', 'redirect/other'):
            p, req, _ = self.replay([batch(action,('read',dict(path=path))),end], ['--allow-effects','shell',*PROMPT])
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn('batch rejected',req[1]['messages'][-2]['content'])
        shared = self.wd/'shared'
        shared.mkdir()
        for mode in (0o777,0o500):
            shared.chmod(mode)
            for dest in ('shared/new','shared/nested/new'):
                denied = ('write',dict(path=dest,content='no'))
                p, req, _ = self.replay([batch(action,denied),end], ['--allow-effects','shell,write',*PROMPT])
                self.assertEqual(p.returncode,0,p.stderr)
                self.assertIn('batch rejected',req[1]['messages'][-2]['content'])
                self.assertEqual(list(shared.iterdir()),[])
        shared.chmod(0o700)
        os.chflags(shared,stat.UF_IMMUTABLE)
        try:
            denied = ('write',dict(path='shared/new',content='no'))
            p, req, _ = self.replay([batch(action,denied),end], ['--allow-effects','shell,write',*PROMPT])
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertIn('batch rejected',req[1]['messages'][-2]['content'])
            self.assertFalse((self.wd/'marker').exists())
        finally:
            os.chflags(shared,0)
        p, _, _ = self.replay([batch(action,finish='length')], ['--allow-effects','shell',*PROMPT])
        self.assertEqual(p.returncode,1)
        self.assertFalse((self.wd/'marker').exists())

    def test_shell_loopback_combines_streams_returns_status_and_ignores_protocol_input(self):
        self.env.update(OPENAI_API_KEY='dummy-only', BASH_ENV=str(self.wd/'startup'))
        (self.wd/'startup').write_text('echo unwanted > marker')
        command = 'if read value; then echo unexpected; fi; printf "%s" "${OPENAI_API_KEY-unset}"; printf " err" >&2; printf " 月\\n"; exit 3'
        with Server([batch(('bash',dict(command=command))),stream([dict(content='handled')])]) as server:
            p = subprocess.run([APP,'--model','mock','--base-url',server.url,'--allow-effects','write,shell','--mode','json',*PROMPT],
                               input=b'prompt input',cwd=self.wd,env=self.env,capture_output=True,timeout=8)
        self.assertEqual((p.returncode,p.stderr,len(server.requests)),(0,b'',2))
        self.assertFalse((self.wd/'marker').exists())
        self.assertNotIn(b'dummy-only',p.stdout)
        self.assertEqual([x['function']['name'] for x in server.requests[0]['tools']], ['read','bash','edit','write'])
        self.assertEqual(server.requests[1]['messages'][-1]['content'], 'unset err 月\n\n\nCommand exited with code 3')
        events = [e for e in lines(p.stdout) if e['type'].startswith('tool_execution_')]
        self.assertEqual(events[0]['type'],'tool_execution_start')
        self.assertIn('tool_execution_update',[e['type'] for e in events])
        self.assertEqual([e['type'] for e in events].count('tool_execution_end'),1)
        self.assertTrue(events[-1]['isError'])
        data = events[-1]['result']['structuredContent']
        self.assertEqual((data['output'],data['exit_code'],data['reason'],data['truncated']),('unset err 月\n',3,'exited',False))

    def shell(self, command, timeout=None):
        p, req, events = self.replay([batch(('bash',dict(command=command,timeout=timeout))),CASES['read'][1]],
                                     ['--allow-effects','shell','--tools','bash',*PROMPT])
        self.assertEqual((p.returncode,len(req)), (0,2), p.stderr)
        end, = [e for e in events if e['type']=='tool_execution_end']
        result = end['result']
        self.assertEqual(req[-1]['messages'][-1]['content'],result['content'][0]['text'])
        return result['content'][0]['text'], result['structuredContent'], result.get('details')

    def test_shell_exit_pipe_lifetime_and_timeout_are_independent(self):
        text, data, _ = self.shell('true')
        self.assertEqual((text,data['output'],data['exit_code']),('(no output)','',0))
        text, data, _ = self.shell('printf started; kill -TERM $$')
        self.assertEqual(data['exit_code'],143)
        self.assertIn('started',text)
        text, data, _ = self.shell('printf begun; sleep 6; touch late',.15)
        self.assertEqual(data['reason'],'timeout')
        self.assertIn('begun',text)
        self.assertNotIn('shell exited',text)
        self.assertFalse((self.wd/'late').exists())
        text, data, _ = self.shell('(sleep .025; printf late) & exit 0',1)
        self.assertEqual((text,data['reason']),('late','exited'))
        text, data, _ = self.shell('sleep 6 & exit 9',2)
        self.assertEqual((data['exit_code'],data['reason']),(9,'inherited'))
        self.assertLess(data['wall_time_seconds'],2)
        ticker = 'import time;\nfor i in range(300):print("tick",flush=True);time.sleep(.015)'
        text, data, _ = self.shell(f'{shlex.quote(sys.executable)} -c {shlex.quote(ticker)} & sleep .2; echo boom >&2; exit 3',.65)
        self.assertIn('boom',text)
        self.assertIn('shell exited with code 3',text)
        self.assertEqual((data['reason'],data['exit_code']),('timeout',3))

    def test_background_output_without_a_deadline_cannot_wait_forever(self):
        ticker = 'import time;\nfor i in range(450):print("tick",flush=True);time.sleep(.012)'
        _, data, _ = self.shell(f'{shlex.quote(sys.executable)} -c {shlex.quote(ticker)} & sleep .2; exit 4')
        self.assertEqual((data['exit_code'],data['reason']),(4,'inherited'))
        self.assertLess(data['wall_time_seconds'],4)

    def test_unknown_subtree_stops_later_side_effects(self):
        # The short-lived child opts out of the original group and keeps the pipe open.
        worker = 'import os,time;os.setpgid(0,0);print("started",flush=True);time.sleep(1.2)'
        first = ('bash',dict(command=f'{shlex.quote(sys.executable)} -c {shlex.quote(worker)} & wait',timeout=.4))
        later = ('bash',dict(command='touch later'))
        p, req, events = self.replay([batch(first,later)], ['--allow-effects','shell',*PROMPT])
        self.assertEqual((p.returncode,len(req)),(1,1))
        self.assertIn(b'command outcome unknown',p.stderr)
        first = next(e['result'] for e in events if e['type']=='tool_execution_end')
        state = first['structuredContent']
        self.assertTrue(state['cleanup_unknown'] and state['truncated'])
        self.assertFalse(state['output_closed'])
        self.assertIn('started',state['output'])
        self.assertEqual(state['exit_code'],137)
        self.assertNotIn('fullOutputPath', first.get('details',{}))
        self.assertFalse((self.wd/'later').exists())
        self.assertEqual(events[-1]['type'],'agent_settled')
        self.assertTrue(events[-1]['aborted'])

    def test_shell_output_spill_and_multibyte_boundaries(self):
        text, data, details = self.shell('seq 1 3000')
        self.assertTrue(text.startswith('1001\n'))
        self.assertEqual((details['truncation']['totalLines'],details['truncation']['outputLines']),(3000,2000))
        self.assertEqual(data['output'],''.join(f'{i}\n' for i in range(1,3001)))
        self.assertFalse(data['truncated'])
        path = Path(details['fullOutputPath'].replace('$WORK', str(self.wd)))
        self.assertEqual(path.read_bytes(),data['output'].encode())
        self.assertEqual(path.stat().st_mode & 0o777,0o600)
        source = b'HEAD'+'🍏月'.encode()*300000+b'TAIL\xff\n'
        (self.wd/'bytes').write_bytes(source)
        text, data, details = self.shell('/bin/cat bytes')
        self.assertTrue(data['truncated'] and details['truncation']['lastLinePartial'])
        self.assertTrue(data['output'].startswith('HEAD') and data['output'].endswith('TAIL�\n'))
        self.assertIn('bytes omitted',data['output'])
        self.assertLessEqual(len(data['output'].encode()),1024*1024)
        self.assertLessEqual(details['truncation']['outputBytes'],50*1024)
        self.assertEqual(data['raw_bytes'],len(source))
        self.assertEqual(details['truncation']['totalBytes'],len(source)+2)
        self.assertEqual(Path(data['full_output_path'].replace('$WORK',str(self.wd))).read_bytes(),source)
        self.env['TMPDIR'] = str(self.wd/'missing')
        text, data, details = self.shell('seq 1 3000; exit 4')
        self.assertIn('Could not save the full output',text)
        self.assertNotIn('fullOutputPath',details)
        self.assertEqual((data['exit_code'],data['truncated']),(4,False))
        self.assertTrue(data['output'].endswith('3000\n'))

    def test_repeat_signal_finishes_while_cleanup_owns_a_child_and_stdout_is_stalled(self):
        script = 'import os,time;os.setpgid(0,0);print("x"*150000,flush=True);open("ready","w").close();time.sleep(1.5)'
        action = ('bash',dict(command=f'{shlex.quote(sys.executable)} -c {shlex.quote(script)} & wait'))
        self.script.write_text(pack(dict(responses=[batch(action)])))
        with subprocess.Popen([REPLAY,'--allow-effects','shell','--mode','json',*PROMPT],cwd=self.wd,env=self.env,
                              stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
            try:
                deadline = time.monotonic()+4
                while time.monotonic()<deadline:
                    if (self.wd/'ready').exists() and list(self.wd.glob('rho-bash-*.log')): break
                    time.sleep(.01)
                else: self.fail('child did not emit enough output to create a spill log')
                self.assertEqual(len(list(self.wd.glob('rho-bash-*.log'))),1)
                child.terminate()
                time.sleep(.03)
                child.send_signal(signal.SIGHUP)
                self.assertEqual(child.wait(timeout=2),129)
                self.assertEqual(list(self.wd.glob('rho-bash-*.log')),[])
            finally:
                if child.poll() is None:child.kill()

    def test_shell_sigterm_kills_foreground_and_background_before_return(self):
        cmd = 'sleep 10 & echo "$!" > joining; mv joining child; printf ready; wait; touch unreachable'
        self.script.write_text(pack(dict(responses=[batch(('bash',dict(command=cmd)))])))
        with subprocess.Popen([REPLAY,'--allow-effects','shell','--mode','json',*PROMPT], cwd=self.wd,env=self.env,
                              stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                deadline = time.monotonic()+4
                while not (self.wd/'child').exists() and time.monotonic()<deadline: time.sleep(.01)
                self.assertTrue((self.wd/'child').exists())
                child = int((self.wd/'child').read_text())
                p.terminate()
                out, _ = p.communicate(timeout=4)
                self.assertEqual(p.returncode,143)
                terminal, = [e for e in lines(out) if e['type']=='tool_execution_end']
                self.assertEqual(terminal['result']['structuredContent']['reason'],'aborted')
                self.assertEqual(lines(out)[-1]['type'],'agent_settled')
                self.assertFalse((self.wd/'unreachable').exists())
                for _ in range(100):
                    try: os.kill(child,0)
                    except ProcessLookupError: break
                    time.sleep(.01)
                else: self.fail('descendant survived cancellation')
            finally:
                if p.poll() is None:p.kill()

    def test_malformed_or_truncated_batch_never_starts_a_write(self):
        create = ('write', dict(path='not/created', content='never'))
        pair = dict(oldText='a', newText='b')
        for invalid in [('edit', dict(path='f', edits=edits)) for edits in ([], [pair]*257, [dict(oldText='')], 'bad', None)] + [
                ('edit', dict(path='f', edits='bad', **pair)), ('edit', dict(path='f', oldText='a')),
                ('write', dict(path='bad/../name', content='x')), ('write', dict(path='out',content=1)),
                ('write', dict(path='out', content='x', extra=True)), ('read', dict(offset=1)), ('missing', {})]:
            p, req, events = self.replay([batch(create, invalid), CASES['read'][1]], [*ALLOW, *PROMPT])
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual([r['isError'] for r in next(e['toolResults'] for e in events if e['type']=='turn_end')], [True,True])
            self.assertIn('batch rejected', req[-1]['messages'][-2]['content'])
            self.assertFalse((self.wd/'not').exists())
        for finish in ('length', None, 'stop'):
            p, req, _ = self.replay([batch(create, finish=finish)], [*ALLOW, *PROMPT])
            self.assertEqual((p.returncode, len(req)), (1, 1))
            self.assertFalse((self.wd/'not').exists())

    def test_read_scope_rejection_blocks_writes_across_worker_groups(self):
        (self.wd/'inside').write_text('ok')
        for count in (0, 3):
            commands = [('write', dict(path='out',content='never'))] + [('read',dict(path='inside'))]*count
            commands.append(('read',dict(path='../outside')))
            p, _, events = self.replay([batch(*commands), CASES['read'][1]], [*ALLOW,*PROMPT])
            self.assertEqual(p.returncode, 0, p.stderr)
            results = next(e['toolResults'] for e in events if e['type']=='turn_end')
            self.assertEqual([r['toolCallId'] for r in results], [f'op-{i}' for i in range(len(commands))])
            self.assertIn('batch rejected', results[0]['content'][0]['text'])
            self.assertEqual(results[-1]['content'][0]['text'], 'OutsideWorktree')
            self.assertFalse((self.wd/'out').exists())

    def test_writing_a_file_or_its_parent_respects_call_order(self):
        for first, second in [('a/b', 'a'), ('c', 'c/d')]:
            commands = batch(('write', dict(path=first, content='first')), ('write', dict(path=second, content='second')))
            p, _, events = self.replay([commands, CASES['read'][1]], [*ALLOW,*PROMPT])
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual((self.wd/first).read_text(), 'first')
            results = next(e['toolResults'] for e in events if e['type']=='turn_end')
            self.assertEqual([r['isError'] for r in results], [False,True])

    def test_failed_edit_releases_the_path_for_later_writers_in_order(self):
        path = self.wd/'file'
        ops = [('write', dict(path='file', content='first')),
               ('edit', dict(path='./file', oldText='missing', newText='wrong')),
               ('edit', dict(path=str(path), oldText='first', newText='second')),
               ('write', dict(path=path.as_uri(), content='third')),
               ('edit', dict(path='file', oldText='third', newText='last'))]
        p, req, events = self.replay([batch(*ops), CASES['read'][1]], [*ALLOW,*PROMPT])
        self.assertEqual(p.returncode, 0, p.stderr)
        results = next(e['toolResults'] for e in events if e['type']=='turn_end')
        self.assertEqual([r['isError'] for r in results], [False,True,False,False,False])
        self.assertEqual([r['tool_call_id'] for r in req[1]['messages'][-5:]], [f'op-{i}' for i in range(5)])
        self.assertEqual(path.read_bytes(), b'last')

    def test_failed_edit_keeps_the_original_inode_and_bytes(self):
        path = self.wd/'f'
        for data, pairs in [(b'abc', [('a','A'), ('A','B')]), (b'abc', [('ab','A'),('bc','B')]),
                            (b'abcabc', [('a','A')]), (b'abc', [('a','a')]), (b'a\xff', [('a','A')]),
                            ('e\u0301|ｅ|Ａ'.encode(), [('e','X'), ('A','Y')]),
                            (b'a\0', [('a','A')]), (b'a'+b'x'*262144, [('a','A')])]:
            path.write_bytes(data)
            before = path.stat()
            action = batch(('edit', dict(path='f', edits=[dict(oldText=x,newText=y) for x,y in pairs])))
            p, req, events = self.replay([action, CASES['read'][1]], [*ALLOW, *PROMPT])
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'))
            if len(data) > 262144:
                self.assertEqual(req[-1]['messages'][-1]['content'], 'DiffTooLarge')
            self.assertEqual((path.stat().st_ino, path.stat().st_ctime_ns, path.read_bytes()),
                             (before.st_ino, before.st_ctime_ns, data))
            self.assertEqual(sorted(f.name for f in self.wd.iterdir()), ['f','replay.json'])

    def test_write_boundary_refuses_links_nonfiles_and_escapes(self):
        with tempfile.TemporaryDirectory() as private:
            target = Path(private).resolve()/'target'
            target.write_bytes(b'safe')
            (self.wd/'link').symlink_to(target)
            (self.wd/'dir').symlink_to(target.parent)
            os.link(target, self.wd/'hard')
            os.mkfifo(self.wd/'pipe')
            for path in ('link','dir/target','hard','pipe',str(target),target.as_uri(),'../target','safe\0x',
                         self.wd.as_uri()+'/%2e%2e/target',self.wd.as_uri()+'/dir%2ftarget'):
                for op in [('edit', dict(path=path,oldText='safe',newText='bad')), ('write', dict(path=path,content='bad'))]:
                    p, _, events = self.replay([batch(op), CASES['read'][1]], [*ALLOW, *PROMPT])
                    self.assertEqual(p.returncode, 0, p.stderr)
                    self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'), op)
                    self.assertEqual(target.read_bytes(), b'safe')
            self.assertTrue((self.wd/'link').is_symlink())
            self.assertFalse((self.wd/'safe').exists())

    @unittest.skipIf(os.geteuid()==0, 'root can list search-only directories')
    def test_known_readable_files_need_search_not_directory_listing(self):
        work = self.wd/'search'
        nested = work/'more'
        nested.mkdir(parents=True)
        for folder in (work, nested):
            path = folder/'known'
            path.write_bytes(b'known')
            path.chmod(0o444)
        calls = batch(*[('read', dict(path=path)) for path in ('known','more/known','../outside')])
        self.script.write_text(pack(dict(responses=[calls, CASES['read'][1]])))
        try:
            nested.chmod(0o111)
            work.chmod(0o111)
            with self.assertRaises(PermissionError):
                list(work.iterdir())
            p = subprocess.run([REPLAY,'--mode','json',*PROMPT], cwd=work, env=self.env, input=b'', capture_output=True, timeout=5)
            self.assertEqual(p.returncode, 0, p.stderr)
            results = next(e['toolResults'] for e in lines(p.stdout) if e['type']=='turn_end')
            self.assertEqual([r['content'][0]['text'] for r in results], ['known','known','OutsideWorktree'])
        finally:
            work.chmod(0o700)
            nested.chmod(0o700)

    @unittest.skipUnless(os.getenv('RHO_TEST_NOOWNERS_APFS'), 'requires a disposable APFS image mounted with -owners off')
    def test_noowners_volume_rejects_before_creating_any_directory_entry(self):
        mount = Path(os.environ['RHO_TEST_NOOWNERS_APFS']).resolve(strict=True)
        self.assertTrue(os.path.ismount(mount))
        volume = plistlib.loads(subprocess.check_output(['/usr/sbin/diskutil','info','-plist',mount], timeout=10))
        self.assertEqual(volume['FilesystemType'], 'apfs')
        self.assertIs(volume['GlobalPermissionsEnabled'], False)
        with tempfile.TemporaryDirectory(dir=mount) as directory:
            work = Path(directory)
            self.assertEqual(work.stat().st_mode & 0o777, 0o700)
            for path in ('file', 'nested/file'):
                action = batch(('write', dict(path=path, content='never')))
                self.script.write_text(pack(dict(responses=[action, CASES['read'][1]])))
                p = subprocess.run([REPLAY,'--mode','json',*ALLOW,*PROMPT], cwd=work, env=self.env,
                                   input=b'', capture_output=True, timeout=5)
                self.assertEqual(p.returncode, 0, p.stderr)
                result = next(e['toolResults'][0] for e in lines(p.stdout) if e['type']=='turn_end')
                self.assertTrue(result['isError'])
                self.assertEqual(result['content'][0]['text'], 'UnsupportedWriteVolume')
                self.assertEqual(list(work.iterdir()), [])

    def test_shared_or_inheriting_parent_is_refused_without_changing_permissions(self):
        for name, acl in [('shared', None), ('inherited', 'user:nobody allow search,add_file,delete_child,directory_inherit'),
                          ('fileonly', 'user:nobody deny write,file_inherit,limit_inherit')]:
            directory = self.wd / name
            directory.mkdir(mode=0o700)
            if acl:
                subprocess.run(['/bin/chmod','+a',acl,directory], check=True, timeout=3)
                self.assertEqual(directory.stat().st_mode & 0o077, 0)
            else:
                directory.chmod(0o770)
            # Numeric mode avoids Directory Services alternating between a name and the ACL UUID.
            permissions = subprocess.check_output(['/bin/ls','-ldne',directory])
            for leaf in ('file', 'nested/file'):
                op = batch(('write',dict(path=f'{name}/{leaf}', content='never')))
                p, requests, _ = self.replay([op, CASES['read'][1]], [*ALLOW,*PROMPT])
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(requests[1]['messages'][-1]['content'], 'DirectoryAclUnsupported' if acl else 'SharedWriteDirectory')
                self.assertFalse(list(directory.iterdir()))
            self.assertEqual(subprocess.check_output(['/bin/ls','-ldne',directory]), permissions)

    def test_path_variants_only_follow_absence_and_writes_are_literal(self):
        plain, narrow = 'shot%# 10 AM.txt', 'shot%# 10\u202fAM.txt'
        url = (self.wd/plain).as_uri()
        fallback = self.wd/narrow
        fallback.write_text('original')
        action = batch(('edit', dict(path=url, oldText='original', newText='new')),
                       ('edit', dict(path=narrow, oldText='new', newText='later')),
                       ('write', dict(path=plain, content='literal')))
        p, req, events = self.replay([read_call(url), action, read_call(url), CASES['read'][1]], [*ALLOW,*PROMPT])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual([req[i]['messages'][-1]['content'] for i in (1,3)], ['original','literal'])
        self.assertEqual(fallback.read_text(), 'later')
        first = next(e['result'] for e in events if e['type']=='tool_execution_end' and e['toolName']=='edit')
        actual_url = normalized(fallback.as_uri(), self.wd)
        self.assertIn(actual_url, first['content'][0]['text'])
        self.assertTrue(first['details']['patch'].startswith(f'--- {actual_url}\n'))
        (self.wd/plain).unlink()
        for kind in ('dangling', 'directory', 'readonly'):
            exact = self.wd/plain
            if kind == 'dangling': exact.symlink_to('missing')
            if kind == 'directory': exact.mkdir()
            if kind == 'readonly':
                exact.write_text('later')
                exact.chmod(0o400)
            change = ('edit', dict(path=plain, oldText='later', newText='wrong'))
            p, _, events = self.replay([batch(change), CASES['read'][1]], [*ALLOW,*PROMPT])
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'))
            self.assertEqual(fallback.read_text(), 'later')
            if kind != 'readonly':
                _, _, reads = self.replay([read_call(plain), CASES['read'][1]])
                self.assertTrue(next(e['isError'] for e in reads if e['type']=='tool_execution_end'))
            if exact.is_dir():
                exact.rmdir()
            else:
                exact.unlink()
        (self.wd/'a\u3000dir').write_text('not a directory')
        (self.wd/'a dir').mkdir()
        (self.wd/'a dir/f').write_text('safe')
        _, _, events = self.replay([read_call('a\u3000dir/f'), CASES['read'][1]])
        self.assertTrue(next(e['isError'] for e in events if e['type']=='tool_execution_end'))
        for given, actual in [("d'écran.txt", 'd’écran.txt'), ('~/a\u3000b', 'a b')]:
            if given.startswith('~/'):
                self.env['HOME'] = str(self.wd)
            (self.wd/actual).write_text('variant')
            _, req, _ = self.replay([read_call(given), CASES['read'][1]])
            self.assertEqual(req[-1]['messages'][-1]['content'], 'variant')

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
