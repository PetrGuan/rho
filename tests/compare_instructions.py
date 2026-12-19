"""Compare actual Rho system sections with the pinned Pi resource loader and renderer."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,Server,isolated,pack,stream
from instruction_cases import link,put


REFERENCE='''
import {loadProjectContextFiles} from './packages/coding-agent/src/core/resource-loader.ts';
import {buildSystemPromptSections} from './packages/coding-agent/src/core/system-prompt.ts';
import {readFileSync} from 'node:fs';
const {paths,agentDir,root}=JSON.parse(readFileSync(0,'utf8'));
const sections=paths.map(cwd=>{
    const contextFiles=loadProjectContextFiles({cwd,agentDir}).filter(f=>f.path.startsWith(root+'/'));
    return buildSystemPromptSections({cwd,customPrompt:'base',contextFiles}).project_context??'';
});
console.log(JSON.stringify(sections));
'''


def cases(root):
    for kind in ('nested','relative','bare','sibling','ordinary','submodule','broken','linked'):
        for n in range(8):
            base=root/(kind+str(n));main=base/'repo';tree=main/'worktrees'/'topic';cwd=tree/'src';cwd.mkdir(parents=True)
            if kind=='broken':put(tree/'.git','gitdir: .missing\n')
            elif kind=='ordinary':put(tree/'.git'/'HEAD','ref: refs/heads/main')
            else:link(base/'other' if kind=='sibling' else main,tree,kind)
            put(base/'AGENTS.md','outer-'+kind)
            original=put(main/('CLAUDE.md' if n&1 else 'AGENTS.md'),'main')
            if n&2:
                if kind=='linked':(tree/'AGENTS.md').symlink_to(original)
                else:put(tree/'AGENTS.md','worktree')
            if n&4:
                put(cwd/'CLAUDE.MD','fallback');put(cwd/'AGENTS.override.md','\ufeffleaf 月\n')
            yield str(cwd)


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        sp.run([app,'--trust-project','yes'],cwd=work,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=5,check=True)
        agent=home/'.rho/agent';put(agent/'AGENTS.md','global');paths=list(cases(work))
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                       input=pack(dict(paths=paths,agentDir=str(agent),root=str(home))).encode(),timeout=35))
        assert len(ref)==len(paths)
        with Server([stream([dict(content='ok')])]*len(paths)) as peer:
            for cwd,expected in zip(paths,ref):
                r=sp.run([app,'--no-session','--model','m','--base-url',peer.url,'--no-tools','--system-prompt','base','-p','inspect'],
                         cwd=cwd,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=5)
                assert (r.returncode,r.stdout,r.stderr)==(0,b'ok\n',b''),r.stderr
                actual=peer.requests[-1]['messages'][0]['content'].split('\n\n<model>')[0]
                assert actual=='base\n\n'+expected,(cwd,actual,expected)
            assert len(peer.requests)==len(paths) and not list(home.rglob('*.jsonl'))
        print(f'{PI_SHA}: {len(paths)} instruction sections matched, including linked, nested, sibling, bare and submodule cases')


if __name__=='__main__':main(*sys.argv[1:])
