"""Drive pinned virtual selection and physical routing without a service or an extension runtime."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,CASES,isolated,pack
from fork_cases import ask
from pi_ai import PIN_AI
from rpc_cases import Client
from virtual_cases import choice,completion,script,states

REFERENCE=PIN_AI+r'''
import {json} from 'node:stream/consumers';
globalThis.fetch=async()=>{throw Error('unexpected network')};
const {AgentSession}=await import('./packages/coding-agent/src/core/agent-session.ts');
const {ModelRuntime}=await import('./packages/coding-agent/src/core/model-runtime.ts');
const {getBranchSelection,createVirtualModel}=await import('./packages/coding-agent/src/core/virtual-models.ts');
const selected=createVirtualModel({provider:'local',id:'auto',name:'Auto',thinkingLevels:['high']});
const models=[selected,...['small','large'].map(id=>({id,name:id,provider:'local',api:'openai-completions',reasoning:id==='large',contextWindow:id==='large'?50000:1024}))];
const lookup=(provider,id)=>models.find(m=>m.provider===provider&&m.id===id);
const output=[];
for(const decisions of await json(process.stdin)){
 const calls=[],dispatched=[],messages=[],branch=[{type:'model_change',provider:'local',modelId:'auto'}];
 const route=q=>{
  const next=decisions[calls.length];
  calls.push({reason:q.reason,previous:q.previous?.model.id,failed:q.failed?.model.id,state:q.state});
  return {model:lookup('local',next.id),thinkingLevel:'high',state:next.state??q.state};
 };
 const runtime={models:{getModel:lookup},getPhysicalModel:ModelRuntime.prototype.getPhysicalModel,
  hasConfiguredAuth:()=>true,resolveModel:ModelRuntime.prototype.resolveModel,getAuth:async()=>undefined,
  virtualModels:new Map([['local',new Map([['auto',{route}]])]])};
 const manager={buildSessionProjection:()=>({messages}),getBranch:()=>branch,
  appendCustomEntry(customType,data){return branch.push({type:'custom',customType,data})-1},getEntry:i=>branch[i]};
 const host={_modelRuntime:runtime,agent:{state:{tools:[],model:selected,thinkingLevel:'high'}},sessionManager:manager,
  _exceedsCompactionThreshold:()=>false,_emit(){},messages,thinkingLevel:'high'};
 AgentSession.prototype._installAgentRequestProjection.call(host);
 const signal=new AbortController().signal;
 for(let i=0;i<4;i++){
  if(i<=1)messages.push({role:'user',content:'question',timestamp:i});
  const {model,thinkingLevel}=await host.agent.prepareRequest({context:{}},signal);
  dispatched.push([model.id,thinkingLevel]);
  const response={role:'assistant',model:model.id,provider:model.provider,api:model.api,thinkingLevel,content:[],stopReason:['stop','error','toolUse','stop'][i]};
  if(i===1){host._failedResponse=response;continue}
  messages.push(response);branch.push({type:'message',message:response});
  if(i===2)messages.push({role:'toolResult',toolCallId:'read-id',toolName:'read',content:[],isError:false,timestamp:5});
 }
 const summary=await AgentSession.prototype._getSummarizationRequestAuth.call(host,selected,signal);
 dispatched.push([summary.model.id,summary.thinkingLevel]);
 output.push({calls,dispatched,selection:getBranchSelection(branch,lookup).modelId,
  states:branch.filter(r=>r.type==='custom').map(r=>r.data.state),window:lookup('local',messages.at(-1).model).contextWindow});
}
console.log(JSON.stringify(output));
'''


def main(pi,probe):
    pi=Path(pi).resolve();probe=Path(probe).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src','packages/ai/src'],cwd=pi,check=True)
    cases=[]
    for i in range(32):
        m=['large' if i&(1<<bit) else 'small' for bit in range(5)]
        cases.append([choice(m[0],i*2),choice(m[1],i*2+1),dict(id=m[2]),dict(id=m[3]),choice(m[4],999)])
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        (work/'example.txt').write_text('sample')
        state=home/'.rho/agent';state.mkdir(mode=0o700,parents=True)
        settings=state/'settings.json';settings.write_text(pack(dict(retry=dict(enabled=True,baseDelayMs=1),compaction=dict(keepRecentTokens=1))));settings.chmod(0o600)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,input=pack(cases).encode(),timeout=35))
        assert len(ref)==len(cases)
        path=home/'replay.json'
        for i,(decisions,want) in enumerate(zip(cases,ref)):
            responses=[completion('answer'),'',CASES['read'][0].replace('"mock"',pack(decisions[2]['id'])),completion('done'),completion('history'),completion('prefix')]
            path.write_text(pack(script(decisions,responses,refused_at=2)))
            flags=['--session-id',f'case{i}'] if i%2 else ['--no-session']
            with tempfile.TemporaryFile() as trace,sp.Popen([probe,'--mode','rpc',*flags,'--model','auto','--thinking','high'],
                    cwd=work,env=dict(env,RHO_TEST_SCRIPT=str(path),RHO_TEST_TRACE_FD=str(trace.fileno())),pass_fds=(trace.fileno(),),
                    stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                c=Client(proc)
                try:
                    ask(c,'first');ask(c,'second');window=c.call('get_session_stats')['contextUsage']['contextWindow']
                    c.call('compact');selection=c.call('get_state')['model']['id']
                    stored=[r['data']['state'] for r in states(c.call('get_entries')['entries'])]
                    c.finish();assert not proc.stderr.read();trace.seek(0);rows=list(map(json.loads,trace))
                finally:
                    if proc.poll() is None:proc.kill()
                    c.reader.join(4)
            calls=[{key:row[key] for key in ('reason','previous','failed','state') if key in row} for row in rows if row['type']=='route']
            sent=[(r['body']['model'],r['body'].get('reasoning_effort','off')) for r in rows if r['type']=='request']
            assert len(sent)==6 and sent[-1]==sent[-2]
            got=dict(calls=calls,dispatched=[list(step) for step in sent[:-1]],selection=selection,states=stored,window=window)
            assert got==want,(i,want,got)
    print(f'{PI_SHA}: {len(cases)} virtual selections, 160 route decisions and 64 state entries matched; 192 physical requests including split summaries')


if __name__=='__main__':main(*sys.argv[1:])
