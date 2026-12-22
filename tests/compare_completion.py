"""Compare fixed Pi prefix replacement with actual Tab, movement, submission and cursor placement."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import unittest

from contract import CASES,PI_SHA,isolated,pack
from completion_cases import displayed,replay_completion
from instruction_cases import put
from paste_cases import sent
from terminal_cases import READY

REFERENCE=r'''
import {text} from 'node:stream/consumers';
import {CombinedAutocompleteProvider} from './packages/tui/src/autocomplete.ts';
const {root,cases,commands}=JSON.parse(await text(process.stdin));
const provider=new CombinedAutocompleteProvider(commands.map(name=>({name})),root);
const expected=[];
for (const {query,slash} of cases){
    const match=await provider.getSuggestions([query],0,query.length,{signal:new AbortController().signal,force:!slash});
    if (!match || match.items.length!==1) throw Error(query);
    const applied=provider.applyCompletion([query],0,query.length,match.items[0],match.prefix);
    const s=applied.lines[0];
    expected.push((slash?'ask ':'')+s.slice(0,applied.cursorCol)+'!'+s.slice(applied.cursorCol));
}
console.log(JSON.stringify(expected));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/tui/src'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp).resolve();case=unittest.TestCase();case.wd=root/'project';case.wd.mkdir(mode=0o700)
        case.app=case.replay_app=app;case.script=root/'responses';case.env=dict(isolated(root),RHO_TEST_SCRIPT=str(case.script))
        agent=root/'.rho'/'agent';agent.mkdir(parents=True,mode=0o700)
        commands=[f'tab-{i:02d}-prompt' for i in range(16)];cases=[]
        for name in commands:
            put(agent/'prompts'/(name+'.md'),'never expand')
            cases.append(dict(query='/'+name[:-3],slash=True,marker='/'+name+' '))
        for i in range(48):
            folder=f'd{i:02d}';name=('file.txt','file name.md','file，内容','file dir','file-directory','file月')[i%6]
            target=case.wd/folder/name;directory=i%6 in (3,4)
            if directory:target.mkdir(parents=True)
            else:put(target,'not a submitted body')
            prefix=('./' if i%2==0 else '')+folder+'/'
            value=prefix+name+('/' if directory else '')
            quoted=' ' in name or '，' in name
            if quoted:value='"'+value+'"'
            cases.append(dict(query='look '+prefix+'fi',slash=False,marker='look '+value))
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=case.env,
            input=pack(dict(root=str(case.wd),cases=cases,commands=commands)).encode(),timeout=15))
        with replay_completion(case,'--no-session','--no-tools',script=dict(responses=[CASES['read'][1]]*len(cases))) as t:
            t.until(READY)
            for sample in cases:
                t.send(sample['query'].encode()+b'\t')
                marker=sample['marker'].encode()
                if sample['slash']:
                    t.until(b'[1/1] '+marker.rstrip());t.send(b'\t')
                if marker.endswith(b'/"'):marker=marker[:-1]+b'\x1b7"\x1b8'
                displayed(t,marker)
                # Prefix the completed command so the model receives the literal edit, not a template expansion.
                t.send(b'!\x01ask \r' if sample['slash'] else b'!\r');t.until('done:月'.encode());t.until(READY)
            t.send(b'\x04')
        actual=sent(t);assert len(actual)==len(cases)==len(expected)
        for i,(got,want) in enumerate(zip(actual,expected)):assert got==want,(i,got,want)
        print(f'{PI_SHA}: {len(commands)} slash and {len(cases)-len(commands)} local path completion insertions matched Pi text and cursor')


if __name__=='__main__':main(*sys.argv[1:])
