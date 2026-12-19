"""Use the pinned cache policy to predict whether RPC will arm a timer. Abort before it fires."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import time
from contract import PI_SHA,Server,isolated,pack
from fork_cases import ask
from rpc_cases import Client
from usage_cases import relay

REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {getCacheWarmingDelayMs,evaluateCacheWarming} from './packages/ai/src/cache-warming.ts';
console.log(JSON.stringify((await json(process.stdin)).map(({ttlMs,counts,...cost})=>({
 delay:getCacheWarmingDelayMs(ttlMs),
 armed:counts.map(tokens=>evaluateCacheWarming({cost},tokens,'idle').action==='warm')
}))));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/ai/src'],cwd=pi,check=True)
    counts=[0,1,5000,10000,100000,150000,200000,600000]
    cases=[dict(ttlMs=ttl,counts=counts,input=5,output=25,cacheRead=read,cacheWrite=write)
           for ttl in (60000,300000) for read,write in ((.5,6.25),(.1,0),(3,0),(0,0))]
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();env=isolated(home);work=home/'work';work.mkdir(mode=0o700)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,input=pack(cases).encode(),timeout=30))
        assert len(ref)==len(cases)
        scheduled=0
        for policy,want in zip(cases,ref):
            assert len(want['armed'])==len(policy.pop('counts'))
            streams=[relay(dict(prompt_tokens=n,completion_tokens=1,prompt_tokens_details=dict(cached_tokens=n//3,cache_write_tokens=n//4))) for n in counts]
            with Server(streams) as peer,sp.Popen([app,'--mode','rpc','--model','m','--base-url',peer.url,'--no-session','--cache-warming',pack(policy)],
                    cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                c=Client(p)
                try:
                    for i,armed in enumerate(want['armed']):
                        before=time.monotonic();ask(c,'go');status=c.call('get_state')['cacheWarming'];ms=(time.monotonic()-before)*1000
                        assert (status['state']=='scheduled')==armed,(policy,counts[i],status)
                        if armed:
                            assert 0<=want['delay']-status['nextInMs']<=ms+2
                            scheduled+=1
                        c.call('abort');assert c.call('get_state')['cacheWarming']['state']=='inactive'
                    assert len(peer.requests)==len(counts);c.finish();assert not p.stderr.read()
                finally:
                    if p.poll() is None:p.kill()
        assert scheduled and not list(home.rglob('*.jsonl'))
        print(f'{PI_SHA}: {len(counts)*len(cases)} idle decisions matched, {scheduled} timers matched delay bounds and were cancelled before dispatch')


if __name__=='__main__':main(*sys.argv[1:])
