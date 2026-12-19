"""Compare the actual selected branch, preserving every original ID and parent."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from context_cases import message,edit,compact
from compaction_cases import answer
from export_cases import Viewer

REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {SessionManager} from './packages/coding-agent/src/core/session-manager.ts';
import {serializeSessionBranch} from './packages/coding-agent/src/core/session-export.ts';
console.log(JSON.stringify((await json(process.stdin)).map(path=>{
 const sm=SessionManager.open(path);
 return serializeSessionBranch(sm).trimEnd().split('\n').map(r=>JSON.parse(r));
})));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        def run(*args):
            p=sp.run([app,*args],cwd=work,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=7,check=True)
            assert not p.stderr and p.stdout.endswith(b'\n');return p.stdout.decode().strip()
        paths=[];sources=[]
        for i in range(64):
            key=f'session{i}';path=work/key;paths.append(str(path))
            header=dict(type='session',version=3,id=key,cwd=str(work),timestamp='2000-01-01T00:00:00.000Z')
            rows=[header,message('r',None,'user','问题 🌙'),answer('a','r','initial')]
            if i&1:rows.append(answer('sibling','r','not chosen'))
            rows.append(message('u','a' if i&2 else 'r','user','next'))
            if i&4:rows.append(edit('change','u','u','edited' if i&2 else None))
            if i&8:rows.append(compact('cp',rows[-1]['id'],'u','brief'))
            if i&16:rows.append(dict(type='usage',kind='cache_warm',model='m',provider='local',usage=dict(totalTokens=7),id='warm',parentId=rows[-1]['id']))
            if i&32:rows.append(dict(type='custom_message',id='memo',parentId=rows[-1]['id'],content='private memo',customType='example',display=True))
            rows.append(answer('leaf',rows[-1]['id'],'final answer'))
            for row in rows[1:]:row.setdefault('timestamp',header['timestamp'])
            path.write_text('\n'.join(map(pack,rows))+'\n');sources.append(path.read_bytes());assert run('--import-session',path)==key
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],input=pack(paths).encode(),env=env,cwd=pi,timeout=25))
        assert len(ref)==len(paths)
        for i,expected in enumerate(ref):
            key=f'session{i}';assert Path(paths[i]).read_bytes()==sources[i]
            log,=home.glob(f'.rho/agent/sessions/*/{key}.jsonl');before=log.read_bytes()
            for meta in (False,True):
                out=Path(run('--session',key,'--export',key+str(meta)+'.jsonl',*(['--export-presentation'] if meta else [])))
                raw=out.read_bytes();assert raw.endswith(b'\n') and not raw.endswith(b'\n\n')
                got=list(map(json.loads,raw[:-1].split(b'\n')))
                if meta:
                    tail=got.pop();assert tail['parentId']==got[-1]['id'] and tail['timestamp']==got[0]['timestamp'] and tail['id'] not in [r['id'] for r in got]
                    assert tail['data']['entryCount']==len(got)-1 and tail['data']['messageCount']==sum(r['type']=='message' for r in got)
                assert got[0]['timestamp']!='2000-01-01T00:00:00.000Z'
                got[0]['timestamp']=expected[0]['timestamp'];assert got==expected,(i,got,expected)
            page=Path(run('--session',key,'--export',key+'.html')).read_text()
            assert Viewer(page).ids==[row['id'] for row in expected[1:]] and 'not chosen' not in page
            assert log.read_bytes()==before
        print(f'{PI_SHA}: {len(ref)} active branches matched raw JSONL, presentation-only tails and flat HTML IDs')


if __name__=='__main__':main(*sys.argv[1:])
