"""Compare literal history Find, including repeated occurrences and wrap, with pinned Pi."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import unittest
from contract import PI_SHA,isolated,pack
from find_cases import FIND,PREV,NEXT,messages,selected,settle
from graphics_cases import HOME
from paste_cases import paste
from terminal_cases import terminal,READY
from transcript_cases import F6,Grid,returned

REFERENCE=r'''
import {text} from 'node:stream/consumers';
import {findAltScreenSearchMatches} from './packages/tui/src/alt-screen-search.ts';
const {lines,queries}=JSON.parse(await text(process.stdin));
// Rho searches each message independently; never join text from two speakers.
const answers=queries.map(q=>lines.flatMap((line,i)=>findAltScreenSearchMatches(line.split('\n'),q).map(()=>i)));
console.log(JSON.stringify(answers));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/tui/src'],cwd=pi,check=True)
    terms=['needle','x.[.*]', '月🙂e\u0301','Σελ','résumé','русский','İ','a+b?']
    lines=[];queries=[]
    for i in range(32):
        tag=f'key{i:02d}';term=terms[i%len(terms)]
        lines.extend([f'{tag} {term} {tag}',f'{tag.upper()}\n   {term}',f'{tag} other'])
        queries.extend([tag.upper(),f' {tag}  '+(term if term=='İ' else term.upper())+' '])
    lines=[f'{i:03d}: {s}' for i,s in enumerate(lines)]
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp).resolve();case=unittest.TestCase();case.wd=root/'work';case.wd.mkdir(mode=0o700)
        case.app=app;case.env=isolated(root)
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],input=pack(dict(lines=lines,queries=queries)).encode(),cwd=pi,env=case.env,timeout=20))
        assert len(expected)==len(queries)==64 and all(expected)
        data=[dict(type='session',version=3,cwd=str(case.wd),id='search'),*messages(lines)]
        (case.wd/'source').write_text('\n'.join(map(pack,data)))
        assert sp.check_output([app,'--import-session','source'],cwd=case.wd,env=case.env,timeout=8)==b'search\n'
        log,=(root/'.rho/agent/sessions').glob('*/search.jsonl');before=log.read_bytes();steps=0
        with terminal(case,'--session','search') as t:
            t.until(READY);t.size(110,9);t.until(READY);g=Grid(t);g.frame(F6)
            for query,ordinals in zip(queries,expected):
                grid=settle(g,HOME+FIND+paste(query))
                for n in range(len(ordinals)+2):
                    if n:grid=g.frame(PREV if n>len(ordinals) else NEXT)
                    index=(n if n<=len(ordinals) else -1)%len(ordinals)
                    assert grid[0].startswith(f'{index+1}/{len(ordinals)} '),(query,grid[0])
                    row=selected(grid);assert row.startswith(f'>U {ordinals[index]:03d}: '),(query,index,row)
                    steps+=1
                g.frame(FIND)
            t.send(F6);returned(t);t.send(b'\x04')
        assert log.read_bytes()==before
        print(f'{PI_SHA}: {len(queries)} history searches, {sum(map(len,expected))} occurrences and {steps} PTY selections matched; journal unchanged')


if __name__=='__main__':main(*sys.argv[1:])
