"""Compare scoped local catalog order, per-pattern levels and full forward cycles. No prompts."""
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
globalThis.fetch=async()=>{throw Error('unexpected network')};
const {resolveModelScopeFromModels}=await import('./packages/coding-agent/src/core/model-resolver.ts');
const {AgentSession}=await import('./packages/coding-agent/src/core/agent-session.ts');
const {ids,scopes}=await json(process.stdin);
const models=ids.map(id=>({id,name:id,provider:'local',api:'openai-completions',reasoning:true}));
const output=[];
for(const patterns of scopes){
 const {scopedModels,diagnostics}=resolveModelScopeFromModels(patterns,models);
 if(diagnostics.length||!scopedModels.length)throw Error('fixture did not select models: '+patterns);
 const initial=scopedModels[0];
 const host={_scopedModels:scopedModels,_modelRuntime:{getAvailableSnapshot:()=>models},
  agent:{state:{model:initial.model}},get model(){return this.agent.state.model},
  settingsManager:{getModelThinkingLevel:()=>undefined,getDefaultThinkingLevel:()=>'off'},
  _getThinkingLevelForModelSwitch:AgentSession.prototype._getThinkingLevelForModelSwitch,
  setThinkingLevel(value){this.thinkingLevel=value},sessionManager:{appendModelChange(){}},_emitModelSelect:async()=>{}};
 const steps=[];
 for(let i=0;i<scopedModels.length+1;i++){
  const step=await AgentSession.prototype._cycleScopedModel.call(host,'forward',{});
  steps.push(step?[step.model.id,step.thinkingLevel,step.isScoped]:null);
 }
 output.push({ids:scopedModels.map(x=>x.model.id),initial:[initial.model.id,initial.thinkingLevel??'off'],steps});
}
console.log(JSON.stringify(output));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src','packages/ai/src'],cwd=pi,check=True)
    ids=sorted(['a1','A2','a3','a4','alpha','beta','literal[1m]','literal1','literalm','team','team/agent',
                'team/chat-a','team/lab/chat-z','team/lab/next/chat-月','other/chat-b','other/beta','org/id:custom','月','.hidden'])
    patterns=['*','**','a[1-3]','a[!4]','local/*','local/team/**','team/*','team/**','**/chat-?',
              'literal[1m]','local/literal[1m]','**/beta','other/????','org/*:custom','?','TEAM/**/CHAT-*']
    scopes=[]
    for i,pattern in enumerate(patterns):
        scopes.extend([[pattern],[pattern+':high'],[pattern+':low','alpha:high','**:medium'],
                       ['local/beta:high',pattern+':xhigh',patterns[(i+5)%len(patterns)]+':off',pattern+':low']])
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'project';work.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                                       input=pack(dict(ids=ids,scopes=scopes)).encode(),timeout=40))
        assert len(ref)==len(scopes)==64
        state=home/'.rho/agent';state.mkdir(mode=0o700,parents=True)
        save(state/'models.json',dict(providers=dict(local=dict(models=[dict(id=m) for m in reversed(ids)]))))
        cycles=0
        for patterns,want in zip(scopes,ref):
            commands=['get_available_models','get_state']+['cycle_model']*len(want['steps'])
            data=''.join(pack(dict(type=op,id=str(i)))+'\n' for i,op in enumerate(commands)).encode()
            p=sp.run([app,'--mode','rpc','--base-url','http://127.0.0.1:1/v1','--no-session','--models',','.join(patterns)],
                     env=env,cwd=work,input=data,capture_output=True,timeout=5)
            assert not p.stderr and p.returncode==0,(patterns,p.stderr)
            rows=list(map(json.loads,p.stdout.splitlines()))
            assert len(rows)==len(commands) and all(row['success'] and row['id']==str(i) for i,row in enumerate(rows))
            choices,state,*steps=[row['data'] for row in rows]
            got=dict(ids=[m['id'] for m in choices['models']],initial=[state['model']['id'],state['thinkingLevel']],
                     steps=[[step['model']['id'],step['thinkingLevel'],step['isScoped']] if step else None for step in steps])
            assert got==want,(patterns,want['ids'],got['ids'])
            cycles+=len(steps)
        assert not list(work.iterdir())
    print(f'{PI_SHA}: {len(scopes)} exact/glob local scopes and {cycles} forward model cycles matched')


if __name__=='__main__':main(*sys.argv[1:])
