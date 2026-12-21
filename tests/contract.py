"""Protocol-only test inputs shared by the upstream recorder and process tests."""
import hashlib
import http.server
import json
from pathlib import Path
import re
import tempfile
import threading

if not __debug__:
    raise RuntimeError('Do not disable assertions for the differential tests or benchmarks')

PI_SHA = 'fae62104252ec8ff765fcac8ee16b9692033d66e'
ROOT = Path(__file__).resolve().parent
FIXTURES = ROOT / 'fixtures'
SYSTEM = 'Inspect the current directory.'


def pack(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'))


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def stream(deltas, finish='stop', turn=1):
    frames = []
    if finish is not None:
        deltas = deltas + [{}]
    for i, delta in enumerate(deltas):
        reason = finish if i == len(deltas) - 1 else None
        packet = dict(id=f'chatcmpl-{turn}', object='chat.completion.chunk', model='mock', created=1,
                      choices=[dict(index=0, delta=delta, finish_reason=reason)])
        # Pi can publish a usage snapshot before or after a buffered delta is read.
        # A constant cumulative sample makes either scheduler interleaving equivalent.
        packet['usage'] = dict(prompt_tokens=8, completion_tokens=4, total_tokens=12)
        frames.append('data: ' + pack(packet) + '\r\n\r\n')
    if finish:
        frames.append('data: [DONE]\r\n\r\n')
    return ''.join(frames)


def batch(*operations, finish='tool_calls'):
    calls = [dict(index=i, id=f'op-{i}', type='function', function=dict(name=name, arguments=pack(args)))
             for i, (name, args) in enumerate(operations)]
    return stream([dict(tool_calls=calls)], finish)


def read_call(path, reason='tool_calls', extra=None):
    args = pack(dict(path=path, **(extra or {})))
    return stream([
        dict(role='assistant'), dict(reasoning_content='plan'), dict(content='look'),
        dict(tool_calls=[dict(index=0, id='read-id', type='function',
                              function=dict(name='read', arguments=args[:8]))]),
        dict(tool_calls=[dict(index=0, function=dict(arguments=args[8:]))]),
    ], reason)


CASES = {
    'read': [read_call('example.txt'), stream([dict(content='done:'), dict(content='月')], turn=2)],
    'missing': [read_call('missing.txt'), stream([dict(content='missing')], turn=2)],
    'length': [stream([dict(content='partial')], 'length')],
    'eof': [stream([dict(content='partial')], None)],
    'cancel': [''],
}


def temporary_home():
    # Private mkdtemp leaf under a root-owned sticky directory. macOS's user-owned TMPDIR
    # changes ctime when unrelated apps work, invalidating an explicitly pinned Pi alias.
    return tempfile.TemporaryDirectory(dir='/tmp')


def isolated(path):
    return dict(HOME=str(path), PATH='/usr/bin:/bin', TMPDIR=str(path), SHELL='/bin/bash',
                NO_COLOR='1', LANG='en_US.UTF-8', PI_OFFLINE='1', PI_NO_LOCAL_LLM='1',
                PI_CODING_AGENT_DIR=str(path / 'config'))


class Server(http.server.HTTPServer):
    """Loopback only. No request forwarding; response slot is consumed on receipt."""
    allow_reuse_address = True

    def __init__(self, script):
        super().__init__(('127.0.0.1', 0), Handler)
        self.url = f'http://127.0.0.1:{self.server_port}/v1'
        self.script = script
        self.requests = []
        self.entered = threading.Event()
        self.release = threading.Event()
        self.before_body = None
        self.failed = False

    def __enter__(self):
        self.thread = threading.Thread(target=self.serve_forever, args=(0.02,), daemon=True)
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.release.set()
        self.shutdown()
        self.thread.join(5)
        self.server_close()
        assert not self.thread.is_alive() and not self.failed

    def handle_error(self, *args):
        self.failed = True
        super().handle_error(*args)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        server = self.server
        assert self.path == '/v1/chat/completions'
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        slot = len(server.requests)
        server.requests.append(request)
        server.entered.set()
        if slot >= len(server.script):
            self.send_error(400, 'No more scripted replies')
            return
        reply = server.script[slot]
        if not reply:
            assert server.release.wait(8), 'abort did not arrive'
            return
        b = reply.encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        if server.before_body:
            server.before_body()
        self.wfile.write(b)


def normalized(value, wd):
    """Keep call IDs, token counts, costs, payloads and ordering. Never import live logs."""
    ids = {}
    roots = sorted({str(wd), str(wd.resolve())}, key=len, reverse=True)

    def visit(x):
        if isinstance(x, list):
            return [visit(y) for y in x]
        if isinstance(x, dict):
            # Pi can omit durationMs for a message timestamped before stream creation.
            return {k: 0 if k == 'timestamp' else visit(v) for k, v in x.items() if k != 'durationMs'}
        if isinstance(x, str):
            for root in roots:
                x = x.replace(root, '$WORK')
            if re.fullmatch('[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}|[0-9a-f]{32}', x):
                return ids.setdefault(x, f'$ID{len(ids)}')
        return x

    return visit(value)


def load(case):
    path = FIXTURES / (case + '.json')
    raw = path.read_bytes()
    assert sha256(raw) == json.loads((FIXTURES / 'sha256.json').read_text())[path.name]
    data = json.loads(raw)
    assert data['upstream'] == PI_SHA and data['responses'] == CASES[case]
    return data
