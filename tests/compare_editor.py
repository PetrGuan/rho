"""Compare the submitted position of a sentinel after actual PTY cursor movements with Pi."""
import json
from pathlib import Path
import random
import shutil
import subprocess as sp
import sys
import tempfile
import unittest

from contract import CASES,PI_SHA,isolated,pack
from terminal_cases import READY,terminal
from paste_cases import paste

REFERENCE=r'''
import {text as read} from 'node:stream/consumers';
import {Editor} from './packages/tui/src/components/editor.ts';
import {defaultEditorTheme} from './packages/tui/test/test-themes.ts';
const tui={terminal:{rows:24},requestRender(){}};
console.log(JSON.stringify(JSON.parse(await read(process.stdin)).map(({text,cols,keys})=>{
    const e=new Editor(tui,defaultEditorTheme);
    e.setText(text);e.render(cols+1);
    for (const key of keys) e.handleInput(key);
    e.handleInput('!');return e.getExpandedText();
})));
'''


def cases():
    rng=random.Random(100)
    for i in range(96):
        width=rng.randint(4,30)
        rows=[]
        for n in range(5):
            if n==2 and i%3==0:rows.append('');continue
            words=['x'*rng.randint(1,width+6) for _ in range(rng.randint(1,4))]
            rows.append(' '.join(words))
        steps='D'*rng.randint(0,min(4,len(rows[-1])))+'AA'+rng.choice(['AA','BB','DAB','CAB','ABA'])
        yield dict(text='\n'.join(rows),cols=width,keys=['\x1b['+k for k in steps])
    for i in range(32):
        width=rng.randint(4,19)
        text=' '.join('x'*rng.randint(1,20) for _ in range(46))
        keys=['\x1b[A','\x1b[A']
        for _ in range(10):
            keys.extend([rng.choice([' ','z','\x7f']),rng.choice(['\x1b[A','\x1b[B'])])
        yield dict(text=text,cols=width,keys=keys)


def block_cases():
    left,right,delete,back,undo='\x1b[D','\x1b[C','\x1b[3~','\x7f','\x1b[45;5u'
    for i in range(8):
        first=paste(('x'*(1001+i) if i%2 else '😀'*(501+i))).decode()
        second=paste('\r\n'.join(f'row{n} $1 $$ $&' for n in range(11+i))).decode()
        for keys in ([first,left],[second,left,right],[first,back],[second,left,delete],
                     [first,back,undo],[first,second,left,back,undo],[second,left,first,right,back],
                     [second,left,first,left,delete,undo]):
            yield dict(text='prefix',cols=77,keys=keys)


def main(pi,probe):
    pi=Path(pi).resolve();probe=Path(probe).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/tui/src','packages/tui/test/test-themes.ts'],cwd=pi,check=True)
    navigation=list(cases());blocks=list(block_cases());samples=navigation+blocks
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp).resolve();case=unittest.TestCase();case.wd=root/'work';case.wd.mkdir(mode=0o700)
        case.script=root/'script.json';case.replay_app=probe;case.app=probe
        case.env=dict(isolated(root),RHO_TEST_SCRIPT=str(case.script))
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,
            input=pack(samples).encode(),env=case.env,timeout=20))
        with terminal(case,'--no-tools','--no-session',script=dict(responses=[CASES['read'][1]]*len(samples))) as t:
            t.until(READY)
            for item in samples:
                t.size(item['cols']+3);t.until(READY)
                t.send(b'\x1b[200~'+item['text'].encode()+b'\x1b[201~'+''.join(item['keys']).encode()+b'!\r')
                t.until('done:月'.encode());t.until(READY)
            t.send(b'\x04')
        actual=[e['body']['messages'][-1]['content'][0]['text'] for e in t.trace if e['type']=='request']
        assert len(expected)==len(actual)==len(samples)
        for i,(got,want) in enumerate(zip(actual,expected)):
            assert got==want,(i,samples[i],got.index('!'),want.index('!'))
    print(f'{PI_SHA}: {len(navigation)} editor PTY navigation cases and {len(blocks)} folded paste edits matched submitted text')


if __name__=='__main__':main(*sys.argv[1:])
