"""Compare the raw chronological cache scan with Pi; no price catalog is injected into Rho."""
import json
import math
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack
from rpc_cases import Client
from context_cases import compact
from compaction_cases import answer
from usage_cases import meter

REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {computeCacheWaste,collectCacheMisses} from './packages/coding-agent/src/core/cache-stats.ts';
const models={getModel:()=>undefined};
console.log(JSON.stringify((await json(process.stdin)).map(rows=>({
 ...computeCacheWaste(rows,models),lastMiss:[...collectCacheMisses(rows,models).values()].at(-1)
}))));
'''


def cases():
    for marker in ('ordinary','usage','warm','branch','compact'):
        for active in (False,True):
            for served in ('actual','changed'):
                for hit in (4096,3072,3071,100,0):
                    initial=meter(0,1,cacheWrite=4096) if active else meter(4096,1)
                    rows=[answer('a',None,'one',responseModel='actual',usage=initial)]
                    if marker=='branch':rows.append(dict(type='branch_summary',id='b',parentId='a',fromId='a',summary='other'))
                    elif marker=='compact':rows.append(compact('c','a','a','brief'))
                    elif marker!='ordinary':
                        rows.append(dict(type='usage',id='usage',parentId='a',timestamp='1970-01-01T00:00:01.000Z',
                                         kind='cache_warm' if marker=='warm' else 'other',provider='local',model='actual',usage=meter(0,0,cacheRead=4096)))
                    usage=meter(8192-hit,2,cacheRead=hit);usage['cost'].update(input=(8192-hit)*2e-6,cacheRead=hit*.25e-6)
                    end=answer('end',rows[-1]['id'],'two',responseModel=served,usage=usage);end['message']['timestamp']=12345
                    yield [*rows,end]


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve();batches=list(cases())
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src/core/cache-stats.ts'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,input=pack(batches).encode(),timeout=30))
        assert len(ref)==len(batches)==100
        path=work/'source'
        for i,rows in enumerate(batches):
            header=dict(type='session',version=3,id=f'case{i}',cwd=str(work));path.write_text('\n'.join(map(pack,[header,*rows]))+'\n')
            sp.run([app,'--import-session',path],env=env,cwd=work,stdin=sp.DEVNULL,capture_output=True,check=True,timeout=5)
        counted=unknown=0
        with sp.Popen([app,'--mode','rpc','--model','m'],cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            c=Client(p)
            try:
                for i,want in enumerate(ref):
                    c.call('switch_session',sessionPath=f'case{i}');got=c.call('get_session_stats').get('cacheWaste')
                    if not want['missCount']:
                        assert got is None,(i,got);continue
                    counted+=1
                    for k in ('missedTokens','missCount'):assert got[k]==want[k],(i,k,got,want)
                    for k in ('idleMs','missedTokens','modelChanged'):assert got['lastMiss'][k]==want['lastMiss'][k],(i,k,got,want)
                    if batches[i][-1]['message']['usage']['cacheRead']==0:
                        unknown+=1;assert got['missedCost'] is None and got['lastMiss']['missedCost'] is None
                    else:assert math.isclose(got['missedCost'],want['missedCost'],abs_tol=1e-10)
                c.finish();assert not p.stderr.read()
            finally:
                if p.poll() is None:p.kill()
        print(f'{PI_SHA}: {len(ref)} cache scans matched decisions and timing, {counted} counted; {unknown} missing rates explicitly unknown in Rho')


if __name__=='__main__':main(*sys.argv[1:])
