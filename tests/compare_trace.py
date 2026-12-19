"""Feed the same synthetic stream boundaries to Pi's observer and Rho's replay decoder."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack,stream
from trace_cases import capture

REFERENCE=r'''
import {registerHooks} from 'node:module';
import {json} from 'node:stream/consumers';
import {pathToFileURL} from 'node:url';
const module=pathToFileURL(process.cwd()+'/packages/telemetry/src/index.ts').href;
registerHooks({resolve(s,c,next){return s==='@earendil-works/pi-telemetry'?{url:module,shortCircuit:true}:next(s,c)}});
const {InMemoryTelemetryContext}=await import(module);
const {observeModelRequest}=await import('./packages/ai/src/telemetry.ts');
const result=[];
for(const {events,answer} of await json(process.stdin)){
 const telemetry=new InMemoryTelemetryContext();
 const observer=observeModelRequest({id:'fake',provider:'local',api:'test'},{telemetry},false);
 for(const e of events)observer.onEvent(e);
 observer.onResult(answer);
 await new Promise(r=>setImmediate(r));
 const [row]=telemetry.getSpans(),metrics=telemetry.getMetrics();
 if(!row.settled||row.events.filter(e=>e.name==='pi.ai.first_chunk').length!==1||
    metrics.filter(m=>m.kind==='histogram').length!==2||metrics.length!==7)throw Error('observer lifecycle');
 const blocks=row.events.slice(1).map(({attributes:a})=>({kind:a.type,index:a.index,chars:a.chars}));
 const meter=Object.fromEntries(metrics.filter(m=>m.kind==='counter').map(m=>[m.attributes.kind??'cost',m.value]));
 result.push({status:row.attributes.stop,blocks,meter});
}
console.log(JSON.stringify(result));
'''


def cases():
    for text in ('abc','月','😺','e\u0301😺'):
        for count in (0,1,2,4):
            for cut in (1,4,8,13):
                deltas=[{},dict(reasoning_content=text),dict(content='Q'),dict(content=text)]
                events=[dict(type='start'),dict(type='thinking_end',contentIndex=0,content=text),dict(type='text_end',contentIndex=1,content='Q'+text)]
                args=[pack(dict(path='fixture-secret-'+text*(1+i))) for i in range(count)]
                for part in range(2):
                    for i in (range(count) if part==0 else reversed(range(count))):
                        piece=args[i][:cut] if part==0 else args[i][cut:]
                        item=dict(index=count-i-1,function=dict(arguments=piece))
                        if part==0:
                            item['id']=str(i);item['function']['name']='read'
                        deltas.append(dict(tool_calls=[item]))
                        events.append(dict(type='toolcall_delta',contentIndex=i+2,delta=piece))
                events.extend(dict(type='toolcall_end',contentIndex=i+2,toolCall=dict(name='read')) for i in range(count))
                raw=stream(deltas,'tool_calls' if count else 'stop')
                raw=raw.replace('"total_tokens":12','"total_tokens":12,"cached_tokens":2,"cache_write_tokens":1,"cost":0.125,"is_byok":false')
                responses=[raw]+([stream([dict(content='done')])] if count else [])
                usage=dict(input=5,output=4,cacheRead=2,cacheWrite=1,cost=dict(total=0.125))
                yield responses,dict(events=events,answer=dict(stopReason='toolUse' if count else 'stop',usage=usage))


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve();batches=list(cases())
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/telemetry/src','packages/ai/src/telemetry.ts','packages/ai/src/utils/text.ts'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();env=isolated(home);work=home/'work';work.mkdir(mode=0o700)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                                      input=pack([r for _,r in batches]).encode(),timeout=30))
        assert len(ref)==len(batches)==64
        for i,(responses,_) in enumerate(batches):
            result,snapshot=capture(app,work,env,responses,chunk=(1,31,257,4096)[i%4])
            assert result[0]==0 and snapshot['dropped']==0,(i,result)
            rows=[r for r in snapshot['spans'] if r['kind']=='request'];assert len(rows)==len(responses)
            row=rows[0];assert 0<=row['firstMs']<=row['durationMs']
            blocks=[dict(kind=b['kind'],index=b['index'],chars=b['chars']) for b in snapshot['blocks'] if b['span']==row['id']]
            m=row['meter'];assert m['total']==12
            meter=dict(input=m['input'],output=m['output'],cache_read=m['cacheRead'],cache_write=m['cacheWrite'],cost=m['cost'])
            got=dict(status=row['status'],blocks=blocks,meter=meter)
            assert got==ref[i],(i,got,ref[i])
    print(f'{PI_SHA}: 64 model observations matched first-event presence, UTF-16 blocks, token counters and costs')


if __name__=='__main__':main(*sys.argv[1:])
