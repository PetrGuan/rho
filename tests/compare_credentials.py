"""Compare metadata only. Both programs operate on private synthetic files in a temporary home."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from credential_cases import MARKER
from check_catalog import stamp
from inventory_cases import save

REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {AuthStorage} from './packages/coding-agent/src/core/auth-storage.ts';
const result=[];
for(const name of await json(process.stdin)){
 const storage=AuthStorage.create(name);
 result.push(await storage.list());
}
console.log(JSON.stringify(result));
'''


def record(i,j):
    if (i+j)%4==0:return dict(type='oauth',access=MARKER,refresh=MARKER+'-refresh',expires=i)
    return dict(type='api_key',key=[MARKER,'!touch should-not-run','$IGNORED_FIXTURE_ENV'][(i+j)%3])


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src/core/auth-storage.ts',
            'packages/coding-agent/src/utils/paths.ts'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();wd=home/'work';wd.mkdir(mode=0o700);env=isolated(home)
        paths=[];names=['openai','anthropic','google','github-copilot','openrouter']
        for i in range(64):
            state=home/f'case-{i}';state.mkdir(mode=0o700)
            doc={k:record(i,j) for j,k in enumerate(names) if (i>>j)&1}
            if i>=32:doc=dict(reversed(list(doc.items())))
            paths.append(save(state/'auth.json',doc))
        # A dynamic source must remain inert even for the reference. Use an absolute temporary marker.
        marker=home/'should-not-run'
        for path in paths:
            path.write_text(path.read_text().replace('!touch should-not-run','!touch '+str(marker)))
        expected=sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                                 input=pack(list(map(str,paths))).encode(),timeout=35)
        assert MARKER.encode() not in expected and not marker.exists()
        ref=json.loads(expected);assert len(ref)==len(paths)==64
        for path,want in zip(paths,ref):
            before=stamp(path)
            p=sp.run([app,'auth','list','--agent-dir',path.parent],env=env,cwd=wd,stdin=sp.DEVNULL,capture_output=True,timeout=6)
            assert p.returncode==0 and not p.stderr and MARKER.encode() not in p.stdout and not marker.exists()
            actual=json.loads(p.stdout)
            assert all(set(row)=={'providerId','type'} for row in actual)
            assert actual==want and before==stamp(path)
    print(f'{PI_SHA}: 64 credential metadata lists matched; no command evaluation or key output')


if __name__=='__main__':main(*sys.argv[1:])
