"""Compare automatic selection and the rendered fixed-theme accent against pinned Pi."""
import json
from pathlib import Path
import random
import re
import shutil
import subprocess as sp
import sys
import tempfile
import unittest
from contract import PI_SHA,isolated,pack
from terminal_cases import terminal
from theme_cases import DARK,LIGHT,DA,PROMPT,QUERY

REFERENCE=r'''
import {registerHooks} from 'node:module';
import {text} from 'node:stream/consumers';
import {parseOscColorResponse,parseTerminalColorSchemeReport} from './packages/tui/src/terminal-colors.ts';
registerHooks({resolve(s,c,next){return s==='@earendil-works/pi-tui' ?
    {shortCircuit:true,url:new URL('./packages/tui/src/index.ts',import.meta.url).href} : next(s,c)}});
const {setCapabilityOverrides}=await import('@earendil-works/pi-tui');
const {theme,stopThemeWatcher,setTerminalColors,setTerminalColorScheme}=await import('./packages/coding-agent/src/modes/interactive/theme/theme.ts');
const {InteractiveThemeController}=await import('./packages/coding-agent/src/modes/interactive/theme/theme-controller.ts');
const samples=JSON.parse(await text(process.stdin));
const result=[];
for (const trueColor of [false,true]) {
    setCapabilityOverrides({trueColor});setTerminalColors({});setTerminalColorScheme(undefined);
    let notify,reported={};const output=[];
    const ui={invalidate(){},requestRender(){},setTerminalColorSchemeNotifications(){},
        onTerminalColorSchemeChange(cb){notify=cb;return ()=>{notify=undefined}},
        async queryTerminalColors(){return reported}};
    const controller=new InteractiveThemeController(ui,{getSettingsManager:()=>({getThemeSetting:()=> 'light / dark'}),
        showError(msg){throw Error(msg)},onChanged(){}});
    for(const {scheme,replies} of samples){
        reported={};
        for (const raw of replies) {
            const {target,rgb}=parseOscColorResponse(raw);
            if(!rgb)throw Error('invalid reference color');reported[target]=rgb;
        }
        if(scheme)notify(parseTerminalColorSchemeReport(scheme));else controller.applyFromSettings();
        await controller.waitForTerminalColors();
        output.push({name:theme.name,accent:theme.getFgAnsi('accent')});
    }
    controller.dispose();stopThemeWatcher();result.push(output);
}
console.log(JSON.stringify(result));
'''


def samples():
    rng=random.Random(103)
    for i in range(64):
        scheme='' if not i else (LIGHT if i%2 else DARK).decode()
        replies=[]
        if i>=4:
            for target in (10,11):
                triple=[rng.randrange(256) for _ in range(3)]
                if i<20:triple=[(255 if i%2 else 0) if target==10 else 113+(i-4)//2]*3
                n=i%4+1;channels=[f'{v*((16**n-1)//255):0{n}x}' if n%2==0 else f'{round(v*(16**n-1)/255):0{n}x}' for v in triple]
                value='#'+''.join(channels) if n%2==0 and i%8<4 else 'rgb:'+'/'.join(channels)
                replies.append(f'\x1b]{target};'+value+('\x07' if i%2 else '\x1b\\'))
        yield dict(scheme=scheme,replies=replies)


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve();cases=list(samples())
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/tui/src','packages/coding-agent/src/modes/interactive/theme'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp).resolve();case=unittest.TestCase();case.app=app;case.wd=root/'project';case.wd.mkdir(mode=0o700)
        env=isolated(root);del env['NO_COLOR']
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],input=pack(cases).encode(),cwd=pi,env=env,timeout=15))
        assert len(expected)==2
        for rgb,rows in enumerate(expected):
            assert len(rows)==len(cases) and {r['name'] for r in rows}=={'dark','light'}
            case.env=dict(env,COLORTERM='truecolor' if rgb else '')
            with terminal(case,'--no-session','--use-theme','light / dark') as t:
                t.until(QUERY);t.until(PROMPT)
                for i,(sample,reference) in enumerate(zip(cases,rows)):
                    if i:
                        t.send(sample['scheme'].encode());t.until(QUERY)
                    tag=f'case-{i:03d}'.encode()
                    t.send(''.join(sample['replies']).encode()+DA+b'\x15'+tag);t.until(PROMPT+tag)
                    actual=re.search(rb'\x1b\[1;(38;[\d;]+m)'+re.escape(PROMPT+tag)+b'$',t.data[:t.mark])
                    assert actual and b'\x1b['+actual[1]==reference['accent'].encode(),(rgb,i,reference,t.data[t.mark-64:t.mark])
                t.send(b'\x03\x04')
            assert t.data.count(QUERY)==len(cases)
        print(f'{PI_SHA}: {len(cases)} automatic selections x 2 color modes, {sum(len(c["replies"]) for c in cases)} OSC samples matched Pi controller accents')


if __name__=='__main__':main(*sys.argv[1:])
