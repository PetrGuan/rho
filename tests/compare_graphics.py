"""Match real PTY image placements with the pinned Pi Image renderer and crop logic."""
from pathlib import Path
import json
import shutil
import subprocess as sp
import sys
import tempfile
import unittest
from contract import PI_SHA,isolated,pack
from context_cases import message
from graphics_cases import GraphicsGrid,HOME,END,png
from terminal_cases import terminal,READY
from transcript_cases import F6,DOWN,returned

REFERENCE=r'''
import {text} from 'node:stream/consumers';
import {Image} from './packages/tui/src/components/image.ts';
import {setCapabilities,cropKittyImageLine} from './packages/tui/src/terminal-image.ts';
const {images,widths,page}=JSON.parse(await text(process.stdin));
setCapabilities({images:'kitty',trueColor:false,hyperlinks:false});
const cases=[];
for(const width of widths){
    for(const image of images){
        const widget=new Image(image.data,image.mimeType,{fallbackColor:value=>value});
        const lines=widget.render(width);
        const item={rows:lines.length,boxes:[]};
        for(const hidden of lines.length>page?[0,lines.length-page]:[0]){
            const line=cropKittyImageLine(lines[0],hidden,page);
            const controls=Object.fromEntries(line.match(/\x1b_G([^;]+);/)[1].split(',').map(s=>s.split('=')));
            if(controls.a!=='T'||controls.C!=='1'||controls.f!=='100')throw Error('unexpected reference image');
            item.boxes.push([2,Number(controls.c),Number(controls.r),Number(controls.y??0),controls.h?Number(controls.h):null]);
        }
        cases.push(item);
    }
}
console.log(JSON.stringify(cases));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/tui/src'],cwd=pi,check=True)
    widths=[8,15,34,80];page=5
    dims=[(1,1),(10,1),(2,25),(3,4),(4,3),(6,7),(7,6),(11,5),(17,23),(16,9),(101,99),(99,101),(19,43),(89,50),(127,48),(89,89)]
    images=[png(w,h,i) for i,(w,h) in enumerate(dims)]
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp).resolve();case=unittest.TestCase();case.wd=root/'work';case.wd.mkdir(mode=0o700)
        case.app=app;case.env=isolated(root)
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],input=pack(dict(images=images,widths=widths,page=page)).encode(),cwd=pi,env=case.env,timeout=15))
        assert len(expected)==len(images)*len(widths)
        rows=[dict(type='session',version=3,cwd=str(case.wd),id='images')]
        rows.extend(message(str(i),str(i-1) if i else None,'user',[image]) for i,image in enumerate(images))
        (case.wd/'source').write_text('\n'.join(map(pack,rows)))
        assert sp.check_output([app,'--import-session','source'],cwd=case.wd,env=case.env,timeout=10)==b'images\n'
        log,=(root/'.rho/agent/sessions').glob('*/images.jsonl');original=log.read_bytes();count=0
        case.env.update(TERM_PROGRAM='kitty',RHO_TERMINAL_IMAGES='kitty')
        for w,width in enumerate(widths):
            with terminal(case,'--session','images') as t:
                t.until(READY);t.size(width,page+2);t.until(READY);g=GraphicsGrid(t);g.frame(F6);g.frame(HOME)
                for i,image in enumerate(images):
                    if i:g.frame(DOWN)
                    item=expected[w*len(images)+i];g.frame(b'\r');ident,=g.images
                    assert g.images[ident]==image['data'].encode()
                    for step,box in enumerate(item['boxes']):
                        if step:
                            g.frame(END);assert not g.uploads and g.moves==[ident]
                        assert list(g.placed[ident])==box,(width,dims[i],box,g.placed[ident]);count+=1
                    g.frame(b'\r');assert not g.images and g.deleted==[(ident,'I')]
                t.send(F6);returned(t);t.send(b'\x04')
            assert log.read_bytes()==original
        print(f'{PI_SHA}: {len(images)} PNGs at {len(widths)} widths, {count} Kitty placements/crops matched; all payloads and releases checked')


if __name__=='__main__':main(*sys.argv[1:])
