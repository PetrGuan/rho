"""Compare active viewport rows, not styling or message selection, with pinned Pi."""
from pathlib import Path
import json
import shutil
import subprocess as sp
import sys
import tempfile
import unittest
from contract import PI_SHA,isolated,pack
from context_cases import message
from terminal_cases import terminal,READY
from transcript_cases import F6,Grid,PGUP,PGDN,MAIN

REFERENCE=r'''
import {text} from 'node:stream/consumers';
import {TuiAltScreen} from './packages/tui/src/tui-alt-screen.ts';
import {stripTerminalSequences} from './packages/tui/src/utils.ts';
const {lines,heights,keys}=JSON.parse(await text(process.stdin));
const result=[];
for(const rows of heights){
    let input;
    const term={columns:36,rows,start(f){input=f},stop(){},write(){},hideCursor(){},showCursor(){},setProgress(){}};
    const tui=new TuiAltScreen(term,false,undefined,{copyOnSelect:false});
    tui.addChild({render:()=>lines,invalidate(){}});tui.start();
    try {
        for(const key of keys){
            if(key==='top')tui.scrollToTop();else if(key==='end')tui.scrollToBottom();else if(key)input(key);
            tui.renderNow();result.push(tui.previousScreen.map(x=>stripTerminalSequences(x).trimEnd()));
        }
    } finally {tui.stop({preserveScreen:true});}
}
console.log(JSON.stringify(result));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/tui/src'],cwd=pi,check=True)
    heights=[4,7,12,23];lines=[f'row-{i:03d}' for i in range(256)]
    keys=['']+[PGUP.decode()]*8+[PGDN.decode()]*5+['top','end']
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp).resolve();case=unittest.TestCase();case.wd=root/'work';case.wd.mkdir(mode=0o700)
        case.app=app;case.env=isolated(root)
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],input=pack(dict(lines=lines,heights=heights,keys=keys)).encode(),cwd=pi,env=case.env,timeout=20))
        rows=[dict(type='session',version=3,cwd=str(case.wd),id='view')]
        rows.extend(message(str(i),None if i==0 else str(i-1),'user',line) for i,line in enumerate(lines))
        (case.wd/'source').write_text('\n'.join(map(pack,rows)))
        assert sp.check_output([app,'--import-session','source'],cwd=case.wd,env=case.env,timeout=8)==b'view\n'
        log,=(root/'.rho/agent/sessions').glob('*/view.jsonl');original=log.read_bytes();actual=[]
        for h in heights:
            with terminal(case,'--session','view') as t:
                t.until(READY);t.size(36,h+2);t.until(READY);grid=Grid(t)
                for key in keys:
                    data={'':F6,'top':b'\x1b[H','end':b'\x1b[F'}.get(key,key.encode())
                    screen=grid.frame(data);actual.append([line[3:] for line in screen[1:-1]])
                t.send(F6);t.until(MAIN);t.until(READY);t.send(b'\x04')
            assert log.read_bytes()==original
        assert len(actual)==len(expected)==len(keys)*len(heights)
        for i,(got,want) in enumerate(zip(actual,expected)):assert got==want,(i,got,want)
        print(f'{PI_SHA}: {len(actual)} alternate-screen PTY viewports matched across {len(heights)} heights; source journal unchanged')


if __name__=='__main__':main(*sys.argv[1:])
