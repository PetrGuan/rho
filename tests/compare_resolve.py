"""Compare reference resolution on typed, synthetic rows. No secret or service is involved."""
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
globalThis.fetch=async()=>{throw Error('unexpected request')};
const {resolveCliModel,resolveModelReference}=await import('./packages/coding-agent/src/core/model-resolver.ts');
const all=[];
for(const {provider,data:d} of await json(process.stdin)){
 const models=d.rows.map(m=>({...m,name:m.id,reasoning:false}));
 const modelRuntime={getModels:()=>models,hasConfiguredAuth:id=>{
   if(d.inline_key)throw Error('an inline key must not read stored configuration');
   return d.configured.includes(id);
 }};
 const result=resolveCliModel({modelRuntime,cliProvider:provider||undefined,cliModel:d.text,
   cliThinking:d.thinking,inlineApiKey:d.inline_key});
 const row=(m,custom=false)=>({provider:m.provider,id:m.id,thinking:d.thinking??result.thinkingLevel,custom,adapter:true});
 if(result.model){all.push([row(result.model,Boolean(result.warning))]);continue}
 if(result.error.includes('ambiguous')){
  const r=resolveModelReference({text:d.text,thinkingSuffix:'strict',fuzzy:true},models,
      d.inline_key?()=>false:modelRuntime.hasConfiguredAuth);
  if(r.status!=='ambiguous')throw Error('expected ambiguous');
  const sorted=r.candidates.sort((a,b)=>a.provider.localeCompare(b.provider));
  if(!result.error.includes(sorted.map(m=>m.provider+'/'+m.id).join(', ')))throw Error('unstable ordering');
  all.push(sorted.map(m=>({...row(m),thinking:d.thinking??r.thinkingLevel})));continue;
 }
 all.push({failure:result.error.includes('Unknown provider')?'UnsupportedProvider':'ModelNotFound'});
}
console.log(JSON.stringify(all));
'''


def main(pi,probe):
    pi=Path(pi).resolve();probe=Path(probe).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src','packages/ai/src'],cwd=pi,check=True)
    rows=[dict(provider=p,id=name) for p,ids in (
        ('openai',['shared','org/agent','other/cloud:tag','openai/self']),
        ('local',['shared','org/agent','openai/org/agent','bracket[1m]','literal:high','plain'])) for name in ids]
    cases=[]
    def sample(text,provider='',thinking=None,configured=(),inline=False):
        items=rows if len(cases)%2==0 else rows[::-1]
        data=dict(text=text,rows=items,configured=list(configured),inline_key=inline)
        if thinking is not None:data['thinking']=thinking
        cases.append(dict(op='resolve',provider=provider,data=data))
    for text in ('shared','shared:low','org/agent:high','openai/org/agent','openai/org/agent:max','local/shared'):
        for configured in ([],['openai'],['local'],['local','openai']):
            for inline in (False,True):sample(text,configured=configured,inline=inline)
    for suffix in ('off','minimal','low','medium','high','xhigh','max','bad'):
        for explicit in (None,'off','medium'):
            for text in ('plain','custom/xyz','local/custom/xyz'):
                sample(text+':'+suffix,'local',explicit)
    for text in ('bracket[1m]:high','literal:high','literal:high:low','plain:low:high','openai/self','other/cloud:tag','other/cloud:tag:max','unknown/org'):
        sample(text)
    sample('custom','unknown')
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'project';work.mkdir(mode=0o700);cfg=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=cfg,
                                      input=pack(cases).encode(),timeout=35))
        p=sp.run([probe,home/'state'],env=cfg,cwd=work,input=''.join(pack(c)+'\n' for c in cases).encode(),capture_output=True,timeout=15,check=True)
        got=list(map(json.loads,p.stdout.splitlines()));assert not p.stderr and not (home/'state').exists()
        assert len(ref)==len(got)==len(cases)
        for i,(a,b) in enumerate(zip(ref,got)):assert a==b,(i,cases[i]['data']['text'],a,b)
    print(f'{PI_SHA}: {len(cases)} reference, ambiguity and thinking decisions matched, including {sum(c["data"]["inline_key"] for c in cases)} inline-key decisions')


if __name__=='__main__':main(*sys.argv[1:])
