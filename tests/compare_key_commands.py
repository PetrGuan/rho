"""Compare the two pinned CLI commands with a scripted terminal vs Rho's real PTY."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from inventory_cases import save
from key_commands import prompt,item,LOGIN,LOGOUT,KEY,OTHER,ENV,redacted
from pi_ai import PIN_AI

REFERENCE=PIN_AI+r'''
import {json} from 'node:stream/consumers';
globalThis.fetch=async()=>{throw Error('unexpected request')};
const {runAuthLogin}=await import('./packages/coding-agent/src/cli/auth-login.ts');
const {runAuthLogout}=await import('./packages/coding-agent/src/cli/auth-logout.ts');
const {envApiKeyAuth}=await import('./packages/ai/src/auth/helpers.ts');
const {AuthStorage}=await import('./packages/coding-agent/src/core/auth-storage.ts');
const {RuntimeCredentials}=await import('./packages/coding-agent/src/core/runtime-credentials.ts');
const {ModelRuntime}=await import('./packages/coding-agent/src/core/model-runtime.ts');
const {ModelConfig}=await import('./packages/coding-agent/src/core/model-config.ts');
const {InMemoryCodingAgentModelsStore}=await import('./packages/coding-agent/src/core/models-store.ts');
const unused=()=>{throw Error('unexpected action')};
const provider={id:'openai',name:'Synthetic',getModels:()=>[],stream:unused,streamSimple:unused,
 auth:{apiKey:envApiKeyAuth('Synthetic key',['OPENAI_API_KEY']),oauth:{login:unused}}};
const {steps,values}=await json(process.stdin);
const storage=AuthStorage.inMemory({google:{type:'api_key',key:values[2]}});
const runtime=new ModelRuntime(new RuntimeCredentials(storage),await ModelConfig.load(undefined),undefined,
     new InMemoryCodingAgentModelsStore(),[provider],false);
const rows=[];
for(const step of steps){
 const signal=new AbortController().signal;
 let prompts=0;
 const check=text=>{if(values.some(value=>text.includes(value)))throw Error('unexpected credential output')};
 const terminal={interactive:step!=='pipe',write:check,error:check,question:unused,openUrl:unused,
  secret:async()=>{prompts++;if(step==='cancel')throw Error('Login cancelled');return values[step]}};
 const ctx={modelRuntime:runtime,terminal,signal,agentDir:process.env.HOME,cwd:process.env.HOME,getDeviceId:unused};
 const status=step==='logout'?await runAuthLogout(['openai'],ctx):await runAuthLogin(['openai','--api-key'],ctx);
 if((await storage.read('google'))?.key!==values[2])throw Error('unrelated provider changed');
 const current=await storage.read('openai');
 rows.push({status,prompts,stored:current?values.indexOf(current.key):null});
}
await runtime.dispose();console.log(JSON.stringify(rows));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/ai/src','packages/coding-agent/src'],cwd=pi,check=True)
    steps=['logout',0,0,'cancel',1,'pipe','logout','logout']*4;values=[KEY,OTHER,ENV]
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'project';work.mkdir(mode=0o700);env=isolated(home)
        out=sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                            input=pack(dict(steps=steps,values=values)).encode(),timeout=30)
        redacted(out);ref=json.loads(out);assert len(ref)==len(steps)
        state=home/'.rho/agent';state.mkdir(mode=0o700,parents=True);file=save(state/'auth.json',dict(google=item(ENV)))
        for i,(step,expected) in enumerate(zip(steps,ref)):
            if step in ('logout','pipe'):
                p=sp.run([app,*(LOGIN if step=='pipe' else LOGOUT)],env=env,cwd=work,input=b'',capture_output=True,timeout=5)
                redacted(p.stdout,p.stderr);status=p.returncode;prompts=0
            else:
                with prompt(app,work,env,status=int(step=='cancel')) as s:
                    s.send(b'\x03' if step=='cancel' else values[step].encode()+b'\r')
                status=s.proc.returncode;prompts=s.data.count(b'hidden; Ctrl+C cancels')
            doc=json.loads(file.read_bytes());assert doc['google']==item(ENV)
            stored=values.index(doc['openai']['key']) if 'openai' in doc else None
            assert dict(status=status,prompts=prompts,stored=stored)==expected,i
    print(f'{PI_SHA}: {len(steps)} OpenAI API key login, replacement, cancellation, pipe refusal and logout results matched')


if __name__=='__main__':main(*sys.argv[1:])
