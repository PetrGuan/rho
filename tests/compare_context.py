"""Compare real get_messages/get_entries with Pi's pinned branch projection. No model."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

from context_cases import compact, edit, message
from contract import PI_SHA, isolated, pack


def cases(bits):
    def blocks(text): return [dict(type='text',text=text)]
    call=dict(type='toolCall',name='read',id='q',arguments=dict(path='sample.txt'))
    rows=[message('root',None,'user',blocks('root')),message('a','root','assistant',blocks('original'),stopReason='stop'),
          edit('left','a','root',blocks('left')),edit('right','a','root',blocks('right')),
          message('u','left' if bits&1 else 'right','user',blocks('input')),
          message('call','u','assistant',[call],stopReason='toolUse'),
          message('result','call','toolResult',blocks('output'),toolCallId='q',toolName='read',isError=False),
          edit('e1','result','result',None if bits&2 else 'new result'),
          edit('e2','e1','a',None if bits&4 else 'new assistant'),
          edit('e3','e2','u',None if bits&8 else blocks('edited input'))]
    for flag,key in [(16,'cp1'),(32,'cp2')]:
        if bits&flag:
            cp=compact(key,rows[-1]['id'],key if bits&64 else 'u',key+' summary')
            # Rho deliberately rebuilds its system and tool declaration from this launch.
            del cp['systemMessage']
            rows.append(cp)
    if bits&128: rows.append(edit('e4',rows[-1]['id'],'u',blocks('latest input')))
    rows.append(message('tail',rows[-1]['id'],'user',blocks('tail 月')))
    return rows


def main(pi,app):
    pi,app=Path(pi).resolve(),Path(app).resolve()
    node=shutil.which('node')
    assert node and sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    paths=list(map(cases,range(256)))
    source='''import {buildSessionProjection} from './packages/coding-agent/src/core/session-manager.ts';
      import {readFileSync} from 'node:fs';
      console.log(JSON.stringify(JSON.parse(readFileSync(0,'utf8')).map(rows=>buildSessionProjection(rows).messages)));'''
    with tempfile.TemporaryDirectory() as name:
        home=Path(name).resolve(); env=isolated(home); cwd=home/'work';cwd.mkdir(mode=0o700)
        expected=json.loads(sp.check_output([node,'--input-type=module','-e',source],cwd=pi,env=env,input=pack(paths).encode(),timeout=20))
        assert len(expected)==len(paths)
        for i,(rows,want) in enumerate(zip(paths,expected)):
            key='case-'+str(i)
            header=dict(type='session',id=key,version=3,cwd=str(cwd))
            (cwd/'source').write_text('\n'.join(map(pack,[header,*rows])))
            def run(*args,raw=b''):
                p=sp.run([app,*args],input=raw,cwd=cwd,env=env,capture_output=True,timeout=5)
                assert p.returncode==0 and not p.stderr,(i,p.stderr)
                return p.stdout
            assert run('--import-session','source')==(key+'\n').encode()
            raw=run('--session',key,'--mode','rpc',raw=b'{"type":"get_entries"}\n{"type":"get_messages"}\n')
            entries,visible=map(json.loads,raw.splitlines())
            assert entries['data']==dict(entries=rows,leafId='tail'),i
            got=visible['data']['messages']
            assert got==want,(i,got,want)
    print(f'{PI_SHA}: {len(paths)} branch projections identical; all raw entries and leaf IDs preserved')


if __name__=='__main__': main(*sys.argv[1:])
