"""Synthetic providers only. Compare committed operations and locally synchronized availability."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from pi_ai import PIN_AI

REFERENCE=PIN_AI+r'''
import {json} from 'node:stream/consumers';
globalThis.fetch=async()=>{throw Error('unexpected network')};
const {ModelRuntime,CredentialSynchronizationError}=await import('./packages/coding-agent/src/core/model-runtime.ts');
const {RuntimeCredentials}=await import('./packages/coding-agent/src/core/runtime-credentials.ts');
const {AuthStorage}=await import('./packages/coding-agent/src/core/auth-storage.ts');
const {ModelConfig}=await import('./packages/coding-agent/src/core/model-config.ts');
const {InMemoryCodingAgentModelsStore}=await import('./packages/coding-agent/src/core/models-store.ts');
const storage=AuthStorage.inMemory(),output=[];
let failed=false,network=0;
function provider(id){
 const model={provider:id,id:'synthetic',name:'Example',api:'openai-completions',baseUrl:'https://example.invalid',
   input:['text'],reasoning:false,cost:{input:0,output:0,cacheRead:0,cacheWrite:0},contextWindow:1000,maxTokens:50};
 const apiKey={name:'synthetic',login:async()=>({type:'api_key',key:'synthetic-only'}),
  check:async({credential})=>credential?{type:'api_key',source:'stored'}:undefined,
  resolve:async({credential})=>credential?{auth:{apiKey:credential.key},source:'stored'}:undefined};
 return {id,name:id,getModels:()=>[model],auth:{apiKey},refreshModels:async({allowNetwork})=>{
   if(allowNetwork)network++; if(failed)throw Error('synthetic local error');
 },stream(){throw Error('unexpected stream')},streamSimple(){throw Error('unexpected stream')}};
}
// Invoke the pinned constructor directly: don't register builtins or discover user data.
const runtime=new ModelRuntime(new RuntimeCredentials(storage),await ModelConfig.load(undefined),undefined,
    new InMemoryCodingAgentModelsStore(),['openai','google'].map(provider),false);
for(const {op,provider:id,fail_scan} of await json(process.stdin)){
 failed=fail_scan;
 let result='synchronized';
 try{
  if(op==='login')await runtime.login(id,'api_key',{prompt:async()=>{throw Error('unexpected prompt')},notify(){}});
  else await runtime.logout(id);
 }catch(e){
  if(!(e instanceof CredentialSynchronizationError)||e.operation!==op||e.providerId!==id)throw e;
  result='unsynchronized';
 }
 const stored=(await storage.read(id))?.type;
 if(Boolean(stored)!==(op==='login'))throw Error('unexpected stored state');
 if(result==='unsynchronized'){
   failed=false;
   await runtime.refresh({providers:[id],allowNetwork:false});
 }
 const configured=runtime.hasConfiguredAuth(id);
 const available_models=runtime.getAvailableSnapshot().filter(m=>m.provider===id).length;
 if(configured!==Boolean(stored)||available_models!==Number(configured))throw Error('unexpected availability');
 output.push({result,storage:'committed',view:{stored,configured,available_models}});
}
await runtime.dispose();if(network)throw Error('network refresh');
console.log(JSON.stringify(output));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src','packages/ai/src'],cwd=pi,check=True)
    cases=[dict(op=('login' if i%2==0 else 'logout'),provider=provider,fail_scan=i%4==j) for i in range(32) for j,provider in enumerate(('openai','google'))]
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                                       input=pack(cases).encode(),timeout=35))
        assert len(ref)==len(cases)==64 and sum(row['result']=='unsynchronized' for row in ref)==16
        ops=[]
        for row in cases:
            ops.append(row)
            if row['fail_scan']:ops.append(dict(op='refresh',provider=row['provider']))
        p=sp.run([app,home/'agent'],env=env,cwd=work,input=''.join(pack(row)+'\n' for row in ops).encode(),capture_output=True,timeout=15,check=True)
        assert not p.stderr and b'synthetic-only' not in p.stdout
        rows=iter(map(json.loads,p.stdout.splitlines()))
        for case,want in zip(cases,ref):
            got=next(rows)
            if case['fail_scan']:
                assert 'view' not in got
                got.update(next(rows))
            assert got==want,(case,got,want)
        assert next(rows,None) is None and json.loads((home/'agent/auth.json').read_bytes())=={}
    print(f'{PI_SHA}: 64 credential operations including 16 committed sync failures and local-only recovery matched')


if __name__=='__main__':main(*sys.argv[1:])
