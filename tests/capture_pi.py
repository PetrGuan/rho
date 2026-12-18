"""Development-only: capture pinned Pi twice against a scripted, non-forwarding HTTP peer."""
import argparse
import json
from pathlib import Path
import queue
import shutil
import subprocess
import tempfile
import threading

from contract import CASES, FIXTURES, PI_SHA, SYSTEM, Server, isolated, normalized, pack, sha256


def cancel(proc, server):
    # Synchronize on the first HTTP request; an arbitrary delay can cancel startup instead.
    proc.stdin.write(pack(dict(id='p', type='prompt', message='inspect')) + '\n')
    proc.stdin.flush()
    assert server.entered.wait(7), 'Pi did not issue a request'
    proc.stdin.write(pack(dict(id='a', type='abort')) + '\n')
    proc.stdin.flush()
    records = queue.Queue()
    reader = threading.Thread(target=lambda: [records.put(s) for s in proc.stdout], daemon=True)
    reader.start()
    events = []
    while True:
        e = json.loads(records.get(timeout=6))
        events.append(e)
        if e.get('id') == 'a' and e['type'] == 'response':
            assert e['success']
            break
    server.release.set()
    proc.stdin.close()
    assert proc.wait(timeout=5) == 0
    reader.join(5)
    assert not reader.is_alive()
    while not records.empty():
        events.append(json.loads(records.get_nowait()))
    assert any(e['type'] == 'agent_settled' and e.get('aborted') for e in events)
    return events, proc.stderr.read()


def capture(cli, case):
    script = CASES[case]
    record = dict(upstream=PI_SHA, responses=script, input='sample-123\n')
    for mode in (['rpc'] if case == 'cancel' else ['text', 'json']):
        with tempfile.TemporaryDirectory() as tmp, Server(script) as server:
            wd = Path(tmp).resolve()
            conf = wd / 'config'
            conf.mkdir()
            (wd / 'example.txt').write_text(record['input'])
            (conf / 'settings.json').write_text(pack(dict(retry={'enabled': False}, compaction={'enabled': False}, cacheWarming='off')))
            (conf / 'models.json').write_text(pack({'providers': {'local': dict(
                apiKey='fixture-only', api='openai-completions', baseUrl=server.url,
                models=[dict(id='mock', reasoning=True)])}}))
            flags = ['--offline', '--no-extensions', '--no-skills', '--no-context-files', '--no-session',
                     '--model', 'local/mock', '--tools', 'read', '--thinking', 'off', '--system-prompt', SYSTEM, '--mode', mode]
            if mode != 'rpc':
                flags += ['-p', 'inspect']
            # Pi's start event borrows mutable block storage. Deliver headers first, then
            # wait for the start record to cross stdout before sending content.
            started = queue.Queue()
            if mode == 'json':
                server.before_body = lambda: started.get(timeout=5)
            cmd = [shutil.which('node'), str(cli), *flags]
            with subprocess.Popen(cmd, text=True, env=isolated(wd), cwd=wd,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    if mode == 'rpc':
                        stdout, stderr = cancel(p, server)
                    elif mode == 'json':
                        p.stdin.close()
                        stdout = []
                        def collect():
                            for line in p.stdout:
                                event = json.loads(line)
                                stdout.append(event)
                                if event['type'] == 'message_start' and event['message']['role'] == 'assistant':
                                    started.put(True)
                        reader = threading.Thread(target=collect, daemon=True)
                        reader.start()
                        p.wait(timeout=15)
                        reader.join(5)
                        assert not reader.is_alive() and stdout[-1]['type'] == 'agent_settled'
                        stderr = p.stderr.read()
                    else:
                        stdout, stderr = p.communicate('', timeout=12)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
            assert len(server.requests) == len(script), (case, p.returncode, stderr)
            requests = normalized(server.requests, wd)
            assert record.setdefault('requests', requests) == requests
            record[mode] = normalized(dict(command=['node', '$PI_CLI', *flags], stdout=stdout, stderr=stderr, exit=p.returncode), wd)
    if case == 'read':
        assert record['text']['stdout'] == 'done:月\n'
        results = [m for m in record['requests'][1]['messages'] if m['role'] == 'tool']
        assert results == [dict(role='tool', content=record['input'], tool_call_id='read-id')]
    return record


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('checkout', type=Path, help='clean Pi checkout with built, unbundled CLI')
    parser.add_argument('--write', action='store_true', help='explicitly accept fresh snapshots')
    args = parser.parse_args()
    root = args.checkout.resolve()
    assert subprocess.check_output(['git', '-C', root, 'rev-parse', 'HEAD'], text=True).strip() == PI_SHA
    assert not subprocess.check_output(['git', '-C', root, 'status', '--porcelain', '--untracked-files=no'])
    cli = root / 'packages/coding-agent/dist/cli.js'
    data = {}
    for case in CASES:
        a = capture(cli, case)
        b = capture(cli, case)
        assert a == b, f'non-deterministic Pi trace: {case}'
        raw = (pack(a) + '\n').encode()
        for forbidden in (b'/Users/', b'/private/', b'/home/', b'/var/folders/', b'fixture-only', b'Bearer ', b'Authorization:'):
            assert forbidden not in raw, f'private value in {case}'
        data[case + '.json'] = raw
        print(case, len(raw), sha256(raw))
    data['sha256.json'] = (json.dumps({k: sha256(v) for k, v in data.items()}, indent=2) + '\n').encode()
    if args.write:
        FIXTURES.mkdir(exist_ok=True)
    for name, raw in data.items():
        path = FIXTURES / name
        if args.write:
            path.write_bytes(raw)
        else:
            assert raw == path.read_bytes(), f'Pi behavior changed: {path}'


if __name__ == '__main__':
    main()
