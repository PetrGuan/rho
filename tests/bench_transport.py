"""Warm, interleaved ReleaseSmall A/B on a single synthetic loopback Chat endpoint."""
import json
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time

from bench import VERSION, memory, output, run_timed, summary
from contract import Server, isolated, sha256, stream


def record_first(app,work,env,url):
    start=time.perf_counter_ns()
    with sp.Popen([app,'--mode','json','-p','ping','--no-session','--model','mock','--no-tools','--base-url',url],
                  cwd=work,env=env,stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
        try:
            for line in proc.stdout:
                event=json.loads(line)
                if event.get('assistantMessageEvent',{}).get('type')=='text_delta':
                    first=time.perf_counter_ns()
                    assert event['assistantMessageEvent']['delta']=='pong'
                    break
            else: raise AssertionError('stream ended before first delta')
            rows=[json.loads(line) for line in proc.stdout]
            assert rows[-1]==dict(type='agent_settled',aborted=False)
            assert proc.wait(5)==0 and proc.stderr.read()==b''
        finally:
            if proc.poll() is None: proc.kill()
    return first-start


def footprint(app,work,env,url):
    with sp.Popen([app,'--mode','rpc','--no-session','--model','mock','--no-tools','--base-url',url],
                  cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
        try:
            proc.stdin.write(b'{"type":"get_state"}\n');proc.stdin.flush()
            assert json.loads(proc.stdout.readline())['success']
            before=memory(proc.pid)
            proc.stdin.write(b'{"type":"prompt","message":"ping"}\n');proc.stdin.flush()
            while json.loads(proc.stdout.readline())['type']!='agent_settled': pass
            after=memory(proc.pid)
            proc.stdin.close()
            assert proc.wait(5)==0 and proc.stderr.read()==b''
        finally:
            if proc.poll() is None: proc.kill()
    return dict(before=before,after=after)


def main(old,new):
    baseline=json.loads(Path('docs/measurements/m2-boundaries-macos-arm64.json').read_text())
    apps={'before':Path(old).resolve(),'after':Path(new).resolve()}
    hashes={name:sha256(app.read_bytes()) for name,app in apps.items()}
    assert hashes['before']==baseline['profiles']['ReleaseSmall']['sha256']
    assert not sp.check_output(['git','diff','HEAD','--','src','build.zig','tests','.zigversion'])
    payload=stream([dict(content='pong')])
    result=dict(before=baseline['commit'],after=output('git','rev-parse','HEAD'),sha256=hashes,
                cpu=output('sysctl','-n','machdep.cpu.brand_string'),os=output('sw_vers','-productVersion'),zig=output('zig','version'),
                response_sha256=sha256(payload.encode()),baseline='same system libcurl, loopback HTTP only',warmup=5,iterations=50,
                memory='RPC before prompt and after one settled answer, includes session history and worker costs',profiles={})
    for name,app in apps.items():
        result['profiles'][name]=dict(signed_bytes=app.stat().st_size,dependencies=output('otool','-L',app).splitlines()[1:],memory=[])
    with tempfile.TemporaryDirectory() as d, Server([payload]*120) as srv:
        home=Path(d).resolve();work=home/'project';work.mkdir();env=isolated(home)
        for task in ('version','http_first_text_delta'):
            times={k:[] for k in apps}
            for i in range(55):
                for name in list(apps)[::1 if i%2==0 else -1]:
                    app=apps[name]
                    if task=='version':
                        start=time.perf_counter_ns();elapsed=run_timed([app,'--version'],work,env,VERSION)-start
                    else: elapsed=record_first(app,work,env,srv.url)
                    if i>=5: times[name].append(elapsed)
            for name,samples in times.items(): result['profiles'][name][task]=summary(samples)
        for i in range(5):
            for name in list(apps)[::1 if i%2==0 else -1]:
                result['profiles'][name]['memory'].append(footprint(apps[name],work,env,srv.url))
        assert len(srv.requests)==120 and all(m['model']=='mock' for m in srv.requests)
    print(json.dumps(result,indent=2))


if __name__=='__main__':
    main(*sys.argv[1:])
