"""Compare measured fields with the pinned Pi accumulators, not model context estimates."""
import json
from pathlib import Path
import random
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,Server,isolated,pack
from compaction_cases import answer
from context_cases import compact,message
from fork_cases import ask
from rpc_cases import Client
from usage_cases import byok,meter,relay

REFERENCE=r'''
import {existsSync} from 'node:fs';
import {json} from 'node:stream/consumers';
import {registerHooks} from 'node:module';
import {combineUsage,getUsageCostBreakdown} from './packages/coding-agent/src/core/usage-totals.ts';
import {applyOpenRouterReportedCost} from './packages/ai/src/utils/openrouter-cost.ts';
// Resolve the pinned source instead of a stale installed compatibility API. The
// unconstructed AgentSession imports catalogs, but this accounting path never looks up a model.
const base=new URL('./packages/ai/src/',import.meta.url).href;
registerHooks({resolve(id,ctx,next){
 if(id==='@earendil-works/pi-ai/compat'||id==='@earendil-works/pi-ai')
   return {url:base+(id.endsWith('compat')?'compat':'index')+'.ts',shortCircuit:true};
 if(ctx.parentURL?.startsWith(base+'providers/') && id.startsWith('./data/') && id.endsWith('.json') && !existsSync(new URL(id,ctx.parentURL)))
   return {url:new URL('./node_modules/@earendil-works/pi-ai/dist/providers/'+id,import.meta.url).href,shortCircuit:true};
 return next(id,ctx);
}});
const {sessions,bills}=await json(process.stdin);
const {AgentSession}=await import('./packages/coding-agent/src/core/agent-session.ts');
const stats=sessions.map(entries=>{
 const host={sessionManager:{getEntries:()=>entries},getContextUsage:()=>undefined};
 const totals=AgentSession.prototype.getSessionStats.call(host);
 const combined=entries.map(e=>e.message?.usage??e.usage).filter(Boolean).reduce(combineUsage);
 return {totals,combined,groups:getUsageCostBreakdown(entries)};
});
const prices=bills.map(b=>{const u={cost:{total:0}};applyOpenRouterReportedCost(u,b);return u.cost.totalFromProvider?u.cost.total:null;});
console.log(JSON.stringify({stats,prices}));
'''


def samples(n):
    rng=random.Random(n)
    def use():
        split={}
        if rng.randrange(2):split['reasoning']=rng.randrange(4)
        if rng.randrange(2):split['imageOutput']=rng.randrange(4)
        if rng.randrange(2):split['cacheWrite1h']=rng.randrange(3)
        return meter(rng.randrange(64),rng.randrange(12)/8,not n%2 or bool(rng.randrange(2)),output=8,cacheRead=rng.randrange(12),cacheWrite=4,**split)
    call=dict(type='toolCall',id='id',name='read',arguments=dict(path='never'))
    actual={'responseModel':'physical'} if n%3 else {}
    return [message('u',None,'user','hi'),message('a','u','assistant',[call],stopReason='toolUse',provider='local',model='requested',usage=use(),**actual),
            message('r','a','toolResult','done',toolName='read',toolCallId='id',usage=use()),answer('old','r','old',usage=use()),
            answer('side','r','side',usage=use(),responseModel='physical'),message('new','old','user','next'),
            dict(compact('cp','new','new','summary'),usage=use()),dict(type='branch_summary',id='b',parentId='cp',fromId='side',summary='away',usage=use()),
            dict(type='usage',id='warm',parentId='b',kind='cache_warm',provider='local',model='physical',usage=use()),
            dict(type='usage',id='empty',parentId='warm',kind='other',provider='local',model='zero',usage=meter(0,0)),
            dict(type='custom_message',id='extra',parentId='empty',content='note',customType='fixture',display=True),
            message('custom','extra','custom','note')]


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src','packages/ai/src'],cwd=pi,check=True)
    sessions=[samples(n) for n in range(64)]
    bills=[dict(byok(),cost=charged,is_byok=use,cost_details=details) for charged in [0,.125,1,None,-1,'1'] for use in [True,False]
           for details in [None,byok()['cost_details'],dict(upstream_inference_cost=.5),dict(upstream_inference_cost=None,upstream_inference_prompt_cost=1)]]
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                      input=pack(dict(sessions=sessions,bills=bills)).encode(),timeout=35))
        assert len(ref['stats'])==len(sessions) and len(ref['prices'])==len(bills)
        for i,rows in enumerate(sessions):
            header=dict(type='session',version=3,id=f'case{i}',cwd=str(work));path=work/'source'
            path.write_text('\n'.join(map(pack,[header,*rows]))+'\n')
            sp.run([app,'--import-session',path],env=env,cwd=work,stdin=sp.DEVNULL,capture_output=True,check=True,timeout=5)
        with Server([relay(b,b) for b in bills]) as peer,sp.Popen([app,'--mode','rpc','--base-url',peer.url,'--model','m'],
                    cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            c=Client(p)
            try:
                for i,want in enumerate(ref['stats']):
                    c.call('switch_session',sessionPath=f'case{i}');s=c.call('get_session_stats');totals=want['totals']
                    assert s==c.call('get_session_stats') and s['sessionId']==f'case{i}'
                    assert all(s[k]==v for k,v in totals.items() if k!='tokens')
                    assert all(s['tokens'][k]==v for k,v in totals['tokens'].items())
                    assert all(s['tokens'].get(k)==want['combined'].get(k) for k in ('cacheWrite1h','imageOutput','reasoning'))
                    assert s['totalFromProvider']==want['combined']['cost']['totalFromProvider']
                    assert [{k:v[k] for k in ('key','cost','tokens')} for v in s['costBreakdown']]==want['groups']
                assert not peer.requests
                for i,want in enumerate(ref['prices']):
                    c.call('new_session');ask(c,'test');s=c.call('get_session_stats');assert s['cost']==want and s['totalFromProvider']==(want is not None),(bills[i],s)
                assert len(peer.requests)==len(bills);c.finish();assert not p.stderr.read()
            finally:
                if p.poll() is None:p.kill()
    print(f'{PI_SHA}: {len(sessions)} raw session totals, splits, provenance and groups; {len(bills)} relay prices matched')


if __name__=='__main__':main(*sys.argv[1:])
