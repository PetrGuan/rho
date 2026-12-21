"""Compare public model metadata and offline overlays, not account access or protocol availability."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from check_catalog import model
from contract import PI_SHA,isolated,pack
from inventory_cases import STAMP,save

ROOT=Path(__file__).resolve().parents[1]
REFERENCE=r'''
import {registerHooks} from 'node:module';
import {existsSync} from 'node:fs';
import {json} from 'node:stream/consumers';
const root=new URL('./packages/ai/src/',import.meta.url).href;
// Force the pinned API implementation; only its generated JSON comes from the release package.
registerHooks({resolve(s,c,next){
 if(s==='@earendil-works/pi-ai/compat'||s==='@earendil-works/pi-ai')return {url:root+(s.endsWith('compat')?'compat':'index')+'.ts',shortCircuit:true};
 if(s==='@earendil-works/pi-ai/utils/model-operations')return {url:root+'utils/model-operations.ts',shortCircuit:true};
 if(c.parentURL?.startsWith(root+'providers/')&&s.startsWith('./data/')&&s.endsWith('.json')&&!existsSync(new URL(s,c.parentURL)))
  return {url:new URL('./node_modules/@earendil-works/pi-ai/dist/providers/'+s,import.meta.url).href,shortCircuit:true};
 return next(s,c);
}});
globalThis.fetch=()=>{throw Error('offline only')};
const {composeModelProvider}=await import('./packages/coding-agent/src/core/provider-composer.ts');
const {withRemoteCatalog}=await import('./packages/coding-agent/src/core/remote-catalog-provider.ts');
const {openaiProvider}=await import('./packages/ai/src/providers/openai.ts');
const {getBuiltinModelDataGeneratedAt}=await import('./packages/ai/src/providers/model-data-generated-at.ts');
const stamp=getBuiltinModelDataGeneratedAt(),results=[];
for(const {stored,config} of await json(process.stdin)){
 const provider=withRemoteCatalog(openaiProvider(),'http://127.0.0.1:1',stamp);
 await provider.refreshModels({stored,allowNetwork:false,signal:new AbortController().signal,publish:async ev=>{ev.update?.();return true}});
 const all=composeModelProvider('openai',provider,{getProvider:()=>config}).getAllModels();
 results.push(all.map(m=>{
  const {provider,type,id,name,api,input,output,contextWindow,maxTokens,reasoning,cost,compat}=m;
  return {provider,type:type??'chat',id,name,api,input,output,contextWindow,maxTokens,reasoning,cost:{input:cost.input,output:cost.output,cacheRead:cost.cacheRead,cacheWrite:cost.cacheWrite},compat:compat??{}};
 }));
}
console.log(JSON.stringify({stamp,results}));
'''


def cases():
    yield {}
    for n in range(64):
        alt=model('openai',key='gpt-4.1',api='openai-completions')
        alt.update(name='dynamic',compat=dict(supportsStore=True,supportsStrictMode=False))
        extra=model('openai',key=f'custom/{n}:low',api='openai-completions')
        pic=model('openai','image','gpt-6-luna','openrouter-images')
        stored=dict(models=[] if n%9==0 else [alt,extra,pic],checkedAt=0)
        if n%4:stored['lastModified']=STAMP+(n%4)-2
        config=dict(compat=dict(supportsStrictMode=bool(n%2)),
                    modelOverrides={'gpt-4.1':dict(name=f'模型 {n}',maxTokens=1024+n,compat=dict(supportsStore=False),cost=dict(output=.25)),
                                    'gpt-6-luna':dict(reasoning=True)},
                    classifierModelOverrides={'gpt-6-luna':dict(contextWindow=3000+n)},
                    imageModelOverrides={'gpt-6-luna':dict(name='picture',output=['image','text'])})
        if n%5==0:
            config['models']=[dict(id='gpt-4.1',api='openai-completions',name='replaced',cost=dict(input=3,output=2,cacheRead=0,cacheWrite=0),reasoning=True)]
        yield dict(stored=stored,config=config)


def main(pi,app,tool):
    pi=Path(pi).resolve();app=Path(app).resolve();tool=Path(tool).resolve();batches=list(cases())
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src/core','packages/ai/src'],cwd=pi,check=True)
    package=pi/'node_modules/@earendil-works/pi-ai'
    generator=[sys.executable,'-I','-S','-B',ROOT/'scripts/model_snapshot.py']
    generated=sp.check_output([*generator,package,tool],timeout=30)
    assert generated==(ROOT/'src/models/openai.generated.zon').read_bytes()
    with tempfile.TemporaryDirectory() as tmp:
        data=Path(tmp)/'dist/providers/data';data.mkdir(parents=True)
        for filename,limit in [('.manifest.json',65536),('openai.json',30795)]:
            with (data/filename).open('wb') as f:f.truncate(limit+1)
            result=sp.run([*generator,tmp,tool],capture_output=True,timeout=5)
            assert result.returncode==1 and not result.stdout and b'exceeds size limit' in result.stderr
            shutil.copyfile(package/'dist/providers/data'/filename,data/filename)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'project';work.mkdir(mode=0o700);state=home/'agent';state.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,input=pack(batches).encode(),timeout=35))
        assert ref['stamp']==STAMP and len(ref['results'])==len(batches)==65
        for i,case in enumerate(batches):
            if case:
                save(state/'models-store.json',dict(openai=case['stored']))
                save(state/'models.json',dict(providers=dict(openai=case['config'])))
            got=json.loads(sp.check_output([app,'--agent-dir',state,'--mode','json','--list-models','--provider','openai'],env=env,cwd=work,stdin=sp.DEVNULL,timeout=6))
            expected={(m['type'],m['id']):m for m in ref['results'][i]}
            assert len(expected)==len(got['models']),i
            for row in got['models']:
                assert row.pop('adapter')==(row['type']=='chat' and row['api']=='openai-completions')
                row.pop('overridden');row.pop('origin')
                original=expected.pop((row['type'],row['id']))
                assert row==original,(i,row,original)
            assert not expected
    print(f'{PI_SHA}: pinned snapshot regenerated; 43 builtin rows and 64 offline cache/config compositions matched')


if __name__=='__main__':main(*sys.argv[1:])
