"""Compare retained path IDs, label resolution, parent/cut remapping and projected messages."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

from compare_context import cases
from contract import PI_SHA, isolated, pack
from fork_cases import label


def sample(i):
    rows=cases(i*4+int(i%2==0))
    user=next(x for x in rows if x['id']=='u')
    rows.insert(rows.index(user),label('mark',user['parentId'],'root','first'))
    user['parentId']='mark'
    for row in rows:
        if row.get('firstKeptEntryId')=='u': row['firstKeptEntryId']='mark'
    rows.insert(-1,label('other','root','root','off-path rename'))
    rows.insert(-1,label('extra','other','u','keep'))
    if i%2: rows.insert(-1,label('gone','extra','root'))
    for n,row in enumerate(rows):
        row.setdefault('timestamp',f'2026-01-01T00:00:{(i+n*7)%23:02d}.000Z')
    return rows


def stable(rows):
    ids={r['id']:'label#'+str(i) for i,r in enumerate(rows) if r['type']=='label'}
    return [dict(r,id=ids.get(r['id'],r['id']),parentId=ids.get(r['parentId'],r['parentId'])) for r in rows]


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    source='''import {SessionManager} from './packages/coding-agent/src/core/session-manager.ts';
    import {readFileSync} from 'node:fs';
    const {paths,dir,cwd}=JSON.parse(readFileSync(0,'utf8'));
    const results=paths.map(path=>{
        const manager=SessionManager.open(path,dir,cwd);
        const tree=manager.getTree();
        manager.createBranchedSession(manager.getLeafId());
        return {tree,rows:manager.getEntries(),messages:manager.buildSessionProjection().messages};
    });console.log(JSON.stringify(results));'''
    with tempfile.TemporaryDirectory() as root:
        home=Path(root).resolve();cwd=home/'work';directory=home/'pi-forks';env=isolated(home)
        cwd.mkdir(mode=0o700);directory.mkdir(mode=0o700)
        paths=[]
        for i in range(64):
            path=cwd/f'fork-{i}.jsonl'
            head=dict(type='session',id=path.stem,cwd=str(cwd),version=3,timestamp='2026-01-01T00:00:00.000Z')
            path.write_text('\n'.join(map(pack,[head,*sample(i)]))+'\n');paths.append(str(path))
        args=pack(dict(paths=paths,dir=str(directory),cwd=str(cwd))).encode()
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',source],input=args,cwd=pi,env=env,timeout=30))
        assert len(expected)==len(paths)
        raw=b'{"type":"get_tree"}\n{"type":"clone"}\n{"type":"get_entries"}\n{"type":"get_messages"}\n'
        for path,want in zip(paths,expected):
            key=sp.check_output([app,'--import-session',path],cwd=cwd,env=env,timeout=5).decode().strip()
            p=sp.run([app,'--session',key,'--mode','rpc'],input=raw,env=env,cwd=cwd,capture_output=True,timeout=5)
            assert not p.returncode and not p.stderr,(key,p.stderr)
            tree,reply,entries,visible=map(json.loads,p.stdout.splitlines())
            assert tree['data']==dict(tree=want['tree'],leafId='tail'),key
            assert reply['data']==dict(cancelled=False),reply
            got=entries['data']['entries']
            assert entries['data']['leafId']==got[-1]['id']
            assert stable(got)==stable(want['rows']),(key,got,want['rows'])
            assert visible['data']['messages']==want['messages'],key
        print(f'{PI_SHA}: {len(paths)} trees, fork paths, labels, compaction cuts and projected messages matched')


if __name__=='__main__': main(*sys.argv[1:])
