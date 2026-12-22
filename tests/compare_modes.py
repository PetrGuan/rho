"""macOS ReleaseSmall gate: two CLI builds, same real loopback conversations and fault cases."""
import json
from pathlib import Path
import re
import signal
import subprocess as sp
import sys
import tempfile

from contract import CASES,PI_SHA,Server,isolated,sha256
from rpc_cases import Client
from rpc_matrix import canonical,capture,comparable,SAMPLES


def inspect(app,headless):
    binary=app.read_bytes()
    symbols=set(sp.check_output(['nm','-u',app],text=True,timeout=10).split())
    tty={'_cfmakeraw','_tcflush','_tcgetattr','_tcgetpgrp','_tcsetattr','_ttyname_r','_newlocale','_freelocale','_wcwidth_l'}
    assert symbols&tty==(set() if headless else tty)
    assert '_isatty' in symbols  # Mode selection and print sanitization are shared.
    for marker in (b'\x1b[?2004h',b'RHO_PROGRAM_STATUS',b'OSC7577_TOKEN',b'Allow once: type',
                   b'CFStringGetRangeOfComposedCharactersAtIndex',b'u_getIntPropertyValue',b'u_foldCase',b'[Selecting branch',b'[Completion unavailable]',b'\x1b[?1049h',b'\x1b[?1049l',
                   b'RHO_TERMINAL_IMAGES',b'f=100,a=T',b'\x1b_Gq=2,i=',b'\x1b[?2031h',b'\x1b]4;15;?\x07',b'COLORFGBG',b'COLORTERM'):
        assert (marker in binary)!=headless,(app,marker)
    assert b'RHO_TEST_SCRIPT' not in binary and b'RHO_TEST_COMPLETION_' not in binary and b'RHO_TEST_DRAFT_FD' not in binary and b'callback-fired' not in binary
    # Only inspect stripped distributions: build paths in debug information can contain these names.
    for marker in (b'radius.pi.dev',b'PI_RADIUS_GATEWAY',b'RADIUS_API_KEY',b'pi.dev/api/latest-version',
                   b'pi.dev/session/',b'clankolas.png',b'pi has joined Earendil',b'pi-coding-agent',
                   b'/arminsayshi',b'/dementedelves',b'Sign in with Radius',b'pi-messages'):
        assert marker not in binary,(app,marker)
    libs=[s.split(' (compatibility')[0].strip() for s in sp.check_output(['otool','-L',app],text=True,timeout=10).splitlines()[1:]]
    assert set(libs)=={'/usr/lib/libSystem.B.dylib','/usr/lib/libcurl.4.dylib'},libs
    return dict(sha256=sha256(binary),signed_bytes=len(binary),terminal_imports=sorted(symbols&tty),dylibs=libs)


def exchange(app,mode,name,work,env):
    with Server(CASES[name]) as peer:
        args=[app,'--no-session','--model','mock','--base-url',peer.url]
        if mode!='print':args+=['--mode',mode]
        if mode!='rpc':args+=['-p','inspect']
        with sp.Popen(args,env=env,cwd=work,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            try:
                if mode=='rpc':
                    client=Client(proc);key=client.send('prompt',message='inspect')
                    start=client.next()
                    assert start==dict(type='response',command='prompt',id=key,success=True,data=dict(disposition='started'))
                    if name=='cancel':
                        assert peer.entered.wait(4);client.call('abort')
                    else:client.until('agent_settled')
                    client.finish();stdout=client.seen;stderr=proc.stderr.read()
                else:
                    proc.stdin.close();proc.stdin=None
                    if name=='cancel':
                        assert peer.entered.wait(4);proc.send_signal(signal.SIGINT)
                    raw,stderr=proc.communicate(timeout=6)
                    assert b'\x1b]' not in raw and (not raw or raw.endswith(b'\n'))
                    stdout=raw.decode() if mode=='print' else [json.loads(line) for line in raw.split(b'\n')[:-1]]
            finally:
                if proc.poll() is None:proc.kill()
        code=proc.returncode
        assert len(peer.requests)==len(CASES[name]),(mode,name,peer.requests)
        tool=name in ('read','missing')
        if tool:
            result=peer.requests[-1]['messages'][-1]
            expected='FileNotFound' if name=='missing' else 'sample-123\n'
            assert result==dict(role='tool',content=expected,tool_call_id='read-id'),result
        assert b'\x1b]' not in stderr and b'terminal-fixture-key' not in stderr
        if mode=='print':
            assert stdout=={'read':'done:月\n','missing':'missing\n','length':'partial\n','eof':'','cancel':''}[name]
            assert code==int(name not in ('read','missing')) and bool(stderr)==bool(code),(name,code,stderr)
        else:
            if mode=='json':
                assert stdout[0]['type']=='session' and re.fullmatch('[0-9a-f]{32}',stdout[0]['id'])
                assert code==int(name=='cancel'),(name,code,stderr)
            else:assert code==0 and not stderr
            events=[e for e in stdout if e['type'] not in ('response','session')]
            assert events[0]['type']=='agent_start' and events[-1]['type']=='agent_settled'
            assert events[-1]['aborted']==(name=='cancel')
            starts=[e for e in events if e['type']=='tool_execution_start']
            ends=[e for e in events if e['type']=='tool_execution_end']
            assert len(starts)==len(ends)==int(tool)
            if tool:
                assert starts[0]['toolCallId']==ends[0]['toolCallId']=='read-id'
                assert ends[0]['isError'] is (name=='missing')
            replies=[e['message'] for e in events if e['type']=='message_end' and e['message']['role']=='assistant']
            reasons=['toolUse','stop'] if tool else [{'length':'length','cancel':'aborted','eof':'error'}[name]]
            assert [m['stopReason'] for m in replies]==reasons
            assert all(type(m.get('durationMs')) is int and m['durationMs']>=0 for m in replies),name
            assert replies[-1].get('requestOutcomeUnknown',False) is (name in ('eof','cancel'))
        return canonical(dict(status=code,stdout=stdout,stderr=stderr.decode(),requests=peer.requests),work)


def compare(standard,headless):
    apps=[Path(p).resolve() for p in (standard,headless)]
    profiles={label:inspect(app,i==1) for i,(label,app) in enumerate(zip(('standard','headless'),apps))}
    samples=comparable(json.loads(SAMPLES.read_text()))
    for app in apps: assert comparable(capture(app))==samples
    results={}
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700)
        env=dict(isolated(home),TERM='xterm-256color',RHO_PROGRAM_STATUS='1',OSC7577_TOKEN='terminal-fixture-key')
        (work/'example.txt').write_text('sample-123\n')
        for name in ('read','missing','length','eof','cancel'):
            modes={}
            for mode in ('print','json','rpc'):
                first,second=[exchange(app,mode,name,work,env) for app in apps]
                assert comparable(first)==comparable(second),(name,mode,first,second)
                assert 'terminal-fixture-key' not in comparable(first)
                modes[mode]=first
            assert all(comparable(m['requests'])==comparable(modes['print']['requests']) for m in modes.values()),name
            assert comparable(modes['json']['stdout'][1:])==comparable([e for e in modes['rpc']['stdout'] if e['type']!='response']),name
            results[name]={mode:dict(exit=data['status'],requests=len(data['requests']),normalized_sha256=sha256(comparable(data).encode())) for mode,data in modes.items()}
        assert list(work.iterdir())==[work/'example.txt'] and not (home/'.rho').exists()
    return dict(pi=PI_SHA,profiles=profiles,commands_sha256=sha256(samples.encode()),cases=results)


if __name__=='__main__': print(json.dumps(compare(*sys.argv[1:]),indent=2))
