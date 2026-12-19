"""macOS CLI comparison. Run from the repo after building both install and replay targets."""
import argparse
import contextlib
import json
import math
import os
from pathlib import Path
import platform
import re
import select
import shutil
import subprocess as sp
import tempfile
import time

from contract import FIXTURES, PI_SHA, Server, batch, isolated, load, pack, sha256, stream

VERSION = b'rho 0.1.0-dev\n'
STATE = b'{"type":"get_state","id":"bench"}\n'


def output(*args, **opts):
    return sp.check_output(args, text=True, timeout=30, **opts).strip()


def binaries(prefix, work):
    app, replay = prefix/'bin/rho', prefix/'test/rho'
    assert app.is_file() and replay.is_file()
    payload = work/'unsigned'
    shutil.copyfile(app, payload)
    signature = output('codesign', '-dv', app, stderr=sp.STDOUT)
    assert 'Signature=adhoc' in signature
    sp.run(['codesign','--remove-signature',payload],check=True,timeout=10)
    mach = output('otool','-l',app)
    settings = re.search(r'LC_BUILD_VERSION.*?minos\s+([.\d]+)\s+sdk\s+([.\d]+)',mach,re.S)
    return dict(minos=settings[1],sdk=settings[2],unsigned_bytes=payload.stat().st_size, signed_bytes=app.stat().st_size,
                signing='linker ad hoc', sha256=sha256(app.read_bytes()),
                install_bytes=sum(p.stat().st_size for p in prefix.rglob('*')
                                  if p.is_file() and 'test' not in p.relative_to(prefix).parts),
                test_only_replay_bytes=replay.stat().st_size,
                dylibs=[s.split(' (compatibility')[0].strip() for s in output('otool','-L',app).splitlines()[1:]],
                arch=output('lipo','-archs',app), sections=output('size','-m',app).splitlines())


def spawn_rpc(app, work, *args, env=None):
    p = sp.Popen([app,'--mode','rpc',*args], cwd=work, env=env or isolated(work), stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE)
    try:
        p.stdin.write(STATE)
        p.stdin.flush()
        if not select.select([p.stdout],[],[],5)[0]:
            raise TimeoutError('get_state')
        line = p.stdout.readline()
        ready = time.perf_counter_ns()
        reply = json.loads(line)
        assert reply['id']=='bench' and reply['success'] and not reply['data']['isStreaming']
        if args:
            assert reply['data']['sessionId']=='sample' and reply['data']['messageCount']==1000
        return p, ready
    except BaseException:
        p.kill()
        p.wait()
        raise


def close_rpc(p):
    try:
        rest, err = p.communicate(timeout=5)
        assert p.returncode == 0 and not rest and not err
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()


def memory(pid):
    # Report modes separately. Counting every resident library mapping as private is wrong.
    report = output('vmmap','-wide','-pages','-resident',str(pid))
    page = int(re.search(r'VM page size:\s*(\d+)',report)[1])
    groups = {}
    for pages, mode in re.findall(r'\[\s*[\d.]+\s+([\d.]+)\s+[\d.]+\s+[\d.]+\s*\].*?SM=(\w+)', report):
        groups[mode] = groups.get(mode,0) + round(page * float(pages))
    assert groups.get('PRV',0)>0
    rss = int(output('ps','-o','rss=','-p',str(pid))) * 1024
    foot = re.search(r'Physical footprint:\s*([\d.]+)([KMG]?)', report)
    return dict(private_resident_bytes=groups['PRV'], resident_bytes_by_vmmap_mode=groups,
                ps_rss_bytes=rss, physical_footprint_bytes=round(float(foot[1])*1024**(' KMG'.index(foot[2]))))


def group_memory(app, work, count):
    assert 1 <= count <= 100
    with contextlib.ExitStack() as stack:
        processes = []
        for _ in range(count):
            child, _ = spawn_rpc(app,work)
            stack.callback(close_rpc,child)
            processes.append(child)
        return [memory(child.pid) for child in processes]


def run_timed(command, work, env, expected):
    p = sp.run(command, cwd=work, env=env, input=b'', capture_output=True, timeout=10)
    done = time.perf_counter_ns()
    assert (p.returncode, p.stdout, p.stderr) == (0, expected, b''), p.stderr[:180]
    return done


def timed_edit(replay, work, env, miss):
    # Fixture setup and assertions are outside the interval; the subprocess includes JSON output.
    path = work/'edit.txt'
    if miss:
        path.write_bytes(b'a'*(512*1024))
    else:
        path.unlink(missing_ok=True)
    start = time.perf_counter_ns()
    p = sp.run([replay,'--no-session','--mode','json','--allow-effects','write','-p','edit'], cwd=work,
               env=env, input=b'', capture_output=True, timeout=10)
    end = time.perf_counter_ns()
    assert p.returncode == 0 and not p.stderr, p.stderr[:180]
    events = [json.loads(s) for s in p.stdout.split(b'\n') if s]
    results = next(e['toolResults'] for e in events if e['type']=='turn_end')
    assert events[-1]['type']=='agent_settled' and events[-3]['message']['stopReason']=='stop'
    if miss:
        assert len(results)==1 and results[0]['isError'] and results[0]['content'][0]['text']=='OldTextNotFound'
        assert path.read_bytes()==b'a'*(512*1024)
    else:
        assert [r['isError'] for r in results]==[False,False] and results[1]['details']['firstChangedLine']==2
        assert path.read_bytes()=='header\r\nnew\r\nlast\n'.encode()
    return start,end


def peak(replay, work, env, large):
    size = 200 * 1024 * 1024 if large else 11
    if large:
        with (work/'example.txt').open('wb') as f:
            f.truncate(size)
    with tempfile.TemporaryFile() as f:
        p = sp.run(['/usr/bin/time','-lp',replay,'--no-session','-p','inspect'],cwd=work,
                   env=dict(env,RHO_TEST_TRACE_FD=str(f.fileno())),input=b'',capture_output=True,
                   timeout=30,pass_fds=(f.fileno(),))
        assert p.returncode==0 and p.stdout=='done:月\n'.encode(),p.stderr
        f.seek(0)
        calls = [v['body'] for v in map(json.loads,f) if v['type']=='request']
    assert len(calls)==2
    result = calls[1]['messages'][-1]['content']
    assert result == ('[Line 1 is 209715200 bytes, exceeds 50KB limit.]' if large else 'sample-123\n')
    def counter(label):
        return int(re.search(rb'(\d+)\s+'+label,p.stderr)[1])
    return dict(input_bytes=size,max_rss_bytes=counter(b'maximum resident set size'),
                peak_footprint_bytes=counter(b'peak memory footprint'), result=result)


def summary(samples):
    values = sorted(samples)
    def percentile(p):
        return round(values[math.ceil(len(values)*p) - 1] / 1e6,4)
    return dict(p50_ms=percentile(.50),p95_ms=percentile(.95),failed=0,samples_ns=samples)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('small',type=Path)
    parser.add_argument('fast',type=Path)
    parser.add_argument('--stress',type=int,choices=[50,100],help='also measure this many idle instances')
    args = parser.parse_args()
    assert platform.system() == 'Darwin' and platform.machine() == 'arm64'
    assert not sp.check_output(['git','diff','HEAD','--','build.zig','src','tests','.zigversion'])
    assert output('zig','version') == Path('.zigversion').read_text().strip()
    profiles = {'ReleaseSmall':args.small.resolve(),'ReleaseFast':args.fast.resolve()}
    assert profiles['ReleaseSmall'] != profiles['ReleaseFast']
    report = dict(commit=output('git','rev-parse','HEAD'), cpu=output('sysctl','-n','machdep.cpu.brand_string'),
                  os=output('sw_vers','-productVersion'), sdk=output('xcrun','-sdk','macosx','--show-sdk-version'),
                  zig=output('zig','version'), pi=PI_SHA, fixture_hashes=json.loads((FIXTURES/'sha256.json').read_text()),
                  cold_start='not measured; no verified cache eviction', warmup=5, iterations=50,
                  not_applicable=['TUI','durable history index','remote inference'], profiles={})
    probe = sp.run(['zig','test','src/scale_test.zig','-lc','-O','ReleaseSmall','--test-filter','1x/2x'],
                   env=dict(os.environ, RHO_STREAM_STATS='1'),text=True,capture_output=True,timeout=90,check=True)
    report['stream']=[json.loads(s) for s in re.findall('RHO_METRIC (.*)',probe.stderr)]
    assert len(report['stream']) == 3
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp).resolve()
        work = home/'project'
        work.mkdir(mode=0o700)
        env = isolated(home)
        case = load('read')
        (work/'example.txt').write_text(case['input'])
        (work/'script').write_text(pack(dict(responses=case['responses'])))
        replay_env = dict(env,RHO_TEST_SCRIPT=str(work/'script'))
        for name,path in profiles.items():
            report['profiles'][name]=binaries(path,work)
        operations = {
            'write_edit':batch(('write',dict(path='edit.txt',content='header\r\nold\r\nlast\n')),
                               ('edit',dict(path='edit.txt',edits=[dict(oldText='old',newText='new')]))),
            'edit_miss':batch(('edit',dict(path='edit.txt',oldText='a'*8191+'b',newText='x'))),
        }
        run_timed([args.small.resolve()/'test/rho','--session-id','sample','-p','inspect'],work,replay_env,'done:月\n'.encode())
        sample, = home.glob('.rho/agent/sessions/*/sample.jsonl')
        header = sample.read_bytes().split(b'\n')[0]
        body = b''.join((pack(dict(type='message',id=str(i),parentId=str(i-1) if i else None,
                                    message=dict(role='user',content='测'*100,timestamp=i)))+'\n').encode() for i in range(1000))
        sample.write_bytes(header+b'\n'+body)
        report['fixture_hashes']['restore_1000_body']=sha256(body)
        for task in ['version','get_state','replay','loopback','journal','restore_1000','clone_1000',*operations]:
            if task in operations:
                script=pack(dict(responses=[operations[task],stream([dict(content='ok')])])).encode()
                (work/'edits').write_bytes(script)
                report['fixture_hashes'][task]=sha256(script)
                edit_env=dict(env,RHO_TEST_SCRIPT=str(work/'edits'))
            samples={name:[] for name in profiles}
            with Server(case['responses'] * 110 if task=='loopback' else []) as srv:
                for i in range(55):
                    for name in (list(profiles) if i%2==0 else list(reversed(profiles))):
                        path = profiles[name]
                        app = path/'bin/rho'
                        start = time.perf_counter_ns()
                        if task=='version':
                            end = run_timed([app,'--version'],work,env,VERSION)
                        elif task=='get_state':
                            proc,end = spawn_rpc(app,work)
                            close_rpc(proc)
                        elif task=='journal':
                            end=run_timed([path/'test/rho','--session-id','save','-p','inspect'],work,replay_env,'done:月\n'.encode())
                            log=sample.with_name('save.jsonl')
                            assert json.loads(log.read_bytes().splitlines()[-1])['message']['stopReason']=='stop'
                            log.unlink()
                        elif task in ('restore_1000','clone_1000'):
                            proc,end=spawn_rpc(app,work,'--session','sample',env=env)
                            try:
                                if task=='clone_1000':
                                    start=time.perf_counter_ns()
                                    proc.stdin.write(b'{"type":"clone","id":"copy"}\n');proc.stdin.flush()
                                    assert select.select([proc.stdout],[],[],5)[0]
                                    line=proc.stdout.readline();end=time.perf_counter_ns()
                                    assert json.loads(line)==dict(type='response',id='copy',command='clone',success=True,data=dict(cancelled=False))
                            finally:
                                close_rpc(proc)
                            if task=='clone_1000':
                                child,=(p for p in sample.parent.glob('*.jsonl') if p!=sample)
                                new_header,copied=child.read_bytes().split(b'\n',1)
                                assert copied==body and json.loads(new_header)['parentSession']==str(sample)
                                child.unlink()
                        elif task in operations:
                            start,end = timed_edit(path/'test/rho',work,edit_env,task=='edit_miss')
                        elif task=='replay':
                            end = run_timed([path/'test/rho','--no-session','-p','inspect'],work,replay_env,'done:月\n'.encode())
                        else:
                            end = run_timed([app,'--base-url',srv.url,'--model','mock','--no-session','-p','inspect'],work,env,'done:月\n'.encode())
                            assert srv.requests[-1]['messages'][-1]['content']==case['input']
                        if i>=report['warmup']:
                            samples[name].append(end-start)
                if task=='loopback': assert len(srv.requests)==220
            for name in profiles:
                report['profiles'][name][task]=summary(samples[name])
        for name,path in profiles.items():
            row = report['profiles'][name]
            counts = [1,10]+([args.stress] if args.stress else [])
            row['idle']={n:group_memory(path/'bin/rho',work,n) for n in counts}
            (work/'example.txt').write_text(case['input'])
            row['peak_replay'] = [peak(path/'test/rho',work,replay_env,large) for large in (False,True)]
    print(json.dumps(report,ensure_ascii=False,indent=2))


if __name__=='__main__':
    main()
