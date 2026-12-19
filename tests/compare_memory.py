"""Compare real requests and projected checkpoint boundaries with and without a log."""
from pathlib import Path
import subprocess as sp
import sys
import tempfile
from contract import Server,batch,isolated,pack,stream
from fork_cases import ask
from rpc_cases import Client


def clean(obj):
    if isinstance(obj,list):return list(map(clean,obj))
    if isinstance(obj,dict):return {k:clean(v) for k,v in obj.items() if k not in ('timestamp','durationMs')}
    return obj


def run(app,work,env,flags,bits):
    def text(value):return stream([dict(content=value)])
    replies=[]
    if bits&1:replies.append(batch(('read',dict(path='file'))))
    replies.append(text('first answer '+'A'*120))
    if bits&2:replies.append(batch(('read',dict(path='file'))))
    replies.append(batch(('read',dict(path='never')),finish='length') if bits&4 else text('second answer '+'B'*80))
    snapshots=[]
    with Server(replies) as peer,sp.Popen([app,'--mode','rpc','--model','m','--base-url',peer.url,*flags],cwd=work,env=env,
            stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
        c=Client(proc)
        try:
            ask(c,'first '+'x'*180);ask(c,'second '+'y'*100)
            for n in range(2):
                start=len(peer.requests)
                peer.script[start:]=[text(f'checkpoint-{n}'),text(f'prefix-{n}')]
                before=c.call('get_entries');key=c.send('compact');reply=c.until('response',key)
                after=c.call('get_entries');rows=after['entries']
                if reply['success']:
                    assert rows[:-1]==before['entries'] and rows[-1]['type']=='compaction'
                    assert rows[-1]['parentId']==before['leafId'] and rows[-1]['id']==after['leafId']
                    result=reply['data'];first=result.pop('firstKeptEntryId')
                    assert rows[-1]['firstKeptEntryId']==first
                    # Physical ordinals include model metadata only on disk. Compare the referenced source.
                    target,=[r for r in rows if r['id']==first]
                    assert target['type']=='message'
                    result['kept']=target['message']
                    assert len(peer.requests) in (start+1,start+2)
                else:
                    result=reply['error'];assert result=='NothingToCompact' and before==after and len(peer.requests)==start
                snapshots.append((clean(result),clean(c.call('get_messages'))))
                peer.script[len(peer.requests):]=[text('continued '+'C'*80)]
                ask(c,'next '+'🌙'*32)
            c.finish();assert not proc.stderr.read()
        finally:
            if proc.poll() is None:proc.kill()
        return snapshots,peer.requests


def main(app):
    app=Path(app).resolve();count=0;published=0
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        (work/'file').write_text('sample-123\n'*12)
        for keep in (1,15,25,36,48,70,99,1000):
            sp.run([app,'--set-settings',pack(dict(compaction=dict(keepRecentTokens=keep)))],cwd=work,env=env,
                   stdin=sp.DEVNULL,capture_output=True,timeout=6,check=True)
            for bits in range(8):
                files=set(home.rglob('*.jsonl'))
                expected=run(app,work,env,('--no-session',),bits)
                assert set(home.rglob('*.jsonl'))==files
                actual=run(app,work,env,('--session-id',f'fixture-{count}'),bits)
                assert expected==actual,(keep,bits,expected[0],actual[0])
                count+=1;published+=sum(isinstance(r,dict) for r,_ in expected[0])
    print(f'Matched memory/log: {count} conversations, {count*2} cuts ({published} published), projected messages and actual requests')


if __name__=='__main__':main(*sys.argv[1:])
