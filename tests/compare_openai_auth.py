"""Compare only offline literal selection and check status; no credential output from either side."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from inventory_cases import save
from pi_ai import PIN_AI

REFERENCE=PIN_AI+r'''
import {json} from 'node:stream/consumers';
globalThis.fetch=async()=>{throw Error('unexpected request')};
const {AuthStorage}=await import('./packages/coding-agent/src/core/auth-storage.ts');
const {checkProviderAuth}=await import('./packages/coding-agent/src/cli/auth-check.ts');
const {resolveProviderAuth}=await import('./packages/ai/src/auth/resolve.ts');
const {envApiKeyAuth}=await import('./packages/ai/src/auth/helpers.ts');
const id='openai',provider={id,auth:{apiKey:envApiKeyAuth('Key',['OPENAI_API_KEY'])}};
const args={provider:id,unknownFlags:new Map(),messages:[],fileArgs:[]};
const rows=[];
for(const item of await json(process.stdin)){
 const credentials=AuthStorage.inMemory(item.doc);
 const ctx={env:async name=>name==='OPENAI_API_KEY'?item.env:undefined,fileExists:()=>false};
 const picked=await resolveProviderAuth(provider,credentials,ctx);
 if(picked?.auth.apiKey!==(item.doc.openai?.key??item.env))throw Error('wrong source');
 const runtime={getError:()=>undefined,getProvider:()=>provider,checkAuth:async()=>picked?{type:'api_key'}:undefined};
 const status=await checkProviderAuth(args,runtime);
 if(picked)status.source=picked.source==='stored credential'?'stored':'environment';
 rows.push(status);
}
console.log(JSON.stringify(rows));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/ai/src','packages/coding-agent/src'],cwd=pi,check=True)
    cases=[]
    for i in range(64):
        doc={}
        if i&1:doc['openai']=dict(type='api_key',key=f'synthetic-stored-{i}')
        if i&2:doc['google']=dict(type='api_key',key=f'synthetic-unrelated-{i}')
        case=dict(doc=doc)
        if i&4:case['env']=f'synthetic-env-{i}'
        cases.append(case)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();env=isolated(home);wd=home/'work';wd.mkdir(mode=0o700)
        out=sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],env=env,cwd=pi,input=pack(cases).encode(),timeout=30)
        assert b'synthetic-' not in out
        expected=json.loads(out);assert len(expected)==len(cases)
        for i,(case,reference) in enumerate(zip(cases,expected)):
            root=home/f'state-{i}';root.mkdir(mode=0o700);source=root/'auth.json'
            if case['doc'] or i&8:save(source,case['doc'])
            if source.exists() and i&16:source.write_bytes(b'\xef\xbb\xbf'+source.read_bytes())
            args=['auth','check','--json','--provider','openai'];cfg=dict(env)
            if i&32:args.extend(['--agent-dir',root,'--no-refresh'])
            else:cfg['RHO_CODING_AGENT_DIR']=str(root)
            if 'env' in case:cfg['OPENAI_API_KEY']=case['env']
            p=sp.run([app,*args],cwd=wd,env=cfg,capture_output=True,stdin=sp.DEVNULL,timeout=4)
            assert b'synthetic-' not in p.stdout+p.stderr and not p.stderr
            assert json.loads(p.stdout)==reference and p.returncode==int(reference['status']!='ready'),i
            assert all(child==source for child in root.iterdir())
    print(f'{PI_SHA}: 64 offline OpenAI selections and readiness checks matched for stored, environment and missing keys')


if __name__=='__main__':main(*sys.argv[1:])
