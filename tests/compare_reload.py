"""Reload the same synthetic directory layout in Pi and Rho without executable resources."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from instruction_cases import put
from resource_cases import skill
from rpc_cases import Client


REFERENCE=r'''
import {readFileSync,writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {DefaultResourceLoader} from './packages/coding-agent/src/core/resource-loader.ts';
import {SettingsManager} from './packages/coding-agent/src/core/settings-manager.ts';
import {expandPromptTemplate} from './packages/coding-agent/src/core/prompt-templates.ts';
const {cwd,agentDir,cases}=JSON.parse(readFileSync(0,'utf8'));
const settings=SettingsManager.create(cwd,agentDir);
settings.setProjectTrusted(true);
const loader=new DefaultResourceLoader({cwd,agentDir,settingsManager:settings,noExtensions:true,noContextFiles:true,noThemes:true});
const result=[];
for (const {user,project} of cases) {
    writeFileSync(join(agentDir,'settings.json'),JSON.stringify(user));
    writeFileSync(join(cwd,'.pi','settings.json'),JSON.stringify(project));
    await loader.reload();
    const {prompts}=loader.getPrompts();const {skills}=loader.getSkills();
    result.push({names:[...prompts.map(x=>x.name),...skills.map(x=>'skill:'+x.name)].sort(),
        expanded:expandPromptTemplate('/example "a b" c',prompts)});
}
console.log(JSON.stringify(result));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    cases=[]
    for i in range(16):
        cases.append(dict(user=dict(prompts=['-prompts/example.md'] if i&1 else [],skills=['-skills/global'] if i&2 else []),
                          project=dict(prompts=['-prompts/inside.md'] if i&4 else [],skills=['-skills/here'] if i&8 else [])))
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'repo/src';work.mkdir(mode=0o700,parents=True);env=isolated(home)
        agent=home/'.rho/agent';agent.mkdir(mode=0o700,parents=True);reference=home/'pi-fixture'
        for directory in [agent,reference]:
            put(directory/'prompts/example.md','values: $1 + $2');skill(directory/'skills/global','user')
        for directory in [work/'.rho',work/'.pi']:
            put(directory/'prompts/inside.md','inside');skill(directory/'skills/here','project')
        put(home/'repo/.git/HEAD','ref: refs/heads/main');skill(home/'repo/.agents/skills/ancestor','parent');skill(work/'.agents/skills/current','current')
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                            input=pack(dict(cwd=str(work),agentDir=str(reference),cases=cases)).encode(),timeout=35))
        assert len(expected)==len(cases)
        with sp.Popen([app,'--mode','rpc','--no-session','--approve'],cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc)
            try:
                for i,(case,want) in enumerate(zip(cases,expected)):
                    put(agent/'settings.json',pack(case['user']));put(work/'.rho/settings.json',pack(case['project']))
                    reload=c.call('rho_reload');names=sorted(x['name'] for x in c.call('get_commands')['commands'])
                    c.call('steer',message='/example "a b" c');value,=c.call('clear_queue')['steering']
                    assert names==want['names'] and value==want['expanded'],(i,want,names,value)
                    assert reload==dict(count=len(names),warnings='')
                c.finish();assert not proc.stderr.read()
            finally:
                if proc.poll() is None:proc.kill()
        assert not list(home.rglob('*.jsonl'))
    print(f'{PI_SHA}: {len(cases)} in-process resource reloads matched the Pi command sets and template result')


if __name__=='__main__':main(*sys.argv[1:])
