"""Pinned sign-in paths with stubbed provider implementations, loopback and logical clocks."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

from check_login import attempt,closed
from contract import PI_SHA,isolated,pack

REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {registerHooks} from 'node:module';
import {get} from 'node:http';
const scripts=await json(process.stdin);
globalThis.fetch=async()=>{throw Error('unexpected network')};
let count=0;
registerHooks({load(url,ctx,next){
 if(!url.endsWith('/packages/ai/src/auth/oauth/openrouter.ts'))return next(url,ctx);
 ++count;
 return {shortCircuit:true,format:'module',source:'export const openRouterOAuth={login:async()=>1}'};
}});
const {lazyOAuth}=await import('./packages/ai/src/auth/helpers.ts');
const {loadOpenRouterOAuth:load,registerBundledOAuthFlowLoaders:register}=await import('./packages/ai/src/auth/oauth/load.ts');
const loaders=[];
for(const bundled of [false,true]){
 count=0;
 if(bundled)register({openrouter(){++count;return {login:async()=>2}}});
 const auth=lazyOAuth({name:'synthetic',load});
 if(count)throw Error('premature load');
 for(let i=0;i<2;++i)if(await auth.login({})!==(bundled?2:1))throw Error('wrong source');
 loaders.push(count);
}
const {startOAuthCallbackServer,waitForCallbackOrManualInput}=await import('./packages/ai/src/auth/oauth/callback-server.ts');
const winners=[];
for(let i=0;i<8;++i){
 let calls=0,prompt;
 const server=await startOAuthCallbackServer({providerName:'Test',host:'127.0.0.1',port:0,path:'/callback',state:'expected',timeoutMs:3000,
  complete:async()=>{++calls;return true}});
 try{
  const waiting=waitForCallbackOrManualInput({signal:new AbortController().signal,prompt:({signal})=>{
   prompt=signal;
   return i%2 ? Promise.resolve('synthetic') : new Promise((_,reject)=>signal.addEventListener('abort',()=>reject(Error('aborted'))));
  }},server,{});
  if(i%2===0)await new Promise((resolve,reject)=>get(server.redirectUri+'?state=expected&code=synthetic',{agent:false},res=>{
   if(res.statusCode!==200)reject(Error('callback failed'));res.resume();res.on('end',resolve);
  }).on('error',reject));
  const result=await waiting;
  if(!prompt.aborted || calls!==1-i%2)throw Error('wrong claim');
  winners.push(result.type==='callback'?'browser':'manual');
 }finally{server.close()}
}
const {pollOAuthDeviceCodeFlow}=await import('./packages/ai/src/auth/oauth/device-code.ts');
let now=0;const rows=[];
Date.now=()=>now;globalThis.setTimeout=(cb,ms)=>{now+=ms;queueMicrotask(cb);return 1};
for(const s of scripts){
 now=0;const polls=[];let result='ok';
 try{
  await pollOAuthDeviceCodeFlow({signal:new AbortController().signal,waitBeforeFirstPoll:s.wait_first,
   intervalSeconds:s.interval_ms===null?undefined:s.interval_ms/1000,expiresInSeconds:s.expires_ms/1000,
   poll:async()=>{
    const action=s.actions[polls.length];polls.push(now);
    if(action==='given')return {status:'slow_down',intervalSeconds:s.given_ms/1000};
    if(action==='failed')return {status:action,message:'denied'};
    if(action==='complete')return {status:action,value:true};
    if(action!=='pending'&&action!=='slow_down')throw Error('unexpected poll');
    return {status:action};
   }});
 }catch(e){
  if(e.message.startsWith('Device flow timed out'))result='LoginTimeout';
  else if(e.message==='denied')result='AuthorizationDenied';else throw e;
 }
 rows.push({result,polls});
}
console.log(JSON.stringify({loaders,winners,rows}));
'''


def main(pi,probe):
    pi=Path(pi).resolve();probe=Path(probe).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/ai/src'],cwd=pi,check=True)
    scripts=[]
    for i in range(64):
        steps=[['pending'],['slow_down'],['given'],['pending','slow_down','given']][i%4]
        scripts.append(dict(mode='device',wait_first=bool(i&4),lazy=bool(i&8),interval_ms=[None,0,2000,4000][i//16],
                            given_ms=15000,expires_ms=6500 if i&8 else 60000,
                            actions=steps+['failed' if i%5==0 else 'complete']))
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                                       input=pack(scripts).encode(),timeout=25))
        assert ref['loaders']==[1,1] and len(ref['rows'])==len(scripts) and len(ref['winners'])==8
        for i,winner in enumerate(ref['winners']):
            with attempt(probe,work,env,'either',tty=True,lazy=bool(i&2)) as p:
                p.ready(True)
                if i%2:p.submit(p.manual())
                else:assert p.get()==200
                p.finish(writes=1,exchanges=1,received=winner);closed(p.port)
        for script,want in zip(scripts,ref['rows']):
            with attempt(probe,work,env,**script) as p:
                p.finish(want['result'],writes=int(want['result']=='ok'),loads=int(script['lazy']),polls=want['polls'])
    print(f'{PI_SHA}: two upstream loader paths checked; 8 callback/manual winners and 64 device poll timelines matched')


if __name__=='__main__':main(*sys.argv[1:])
