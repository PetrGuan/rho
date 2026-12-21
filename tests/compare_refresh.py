"""Compare typed mirror refreshes with pinned Pi. Stub Pi's fetch, run Rho against a loopback peer."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from catalog_refresh_cases import item,mirror,reply,PATH,DATE
from contract import isolated,pack,PI_SHA


REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {withRemoteCatalog} from './packages/coding-agent/src/core/remote-catalog-provider.ts';
const cases=await json(process.stdin),out=[];
let stored,request;
const provider=withRemoteCatalog({id:'local',getModels:()=>[]},'http://127.0.0.1:1');
for(const test of cases){
 request=undefined;
 globalThis.fetch=async (url,init)=>{
    const parsed=new URL(String(url));
    if(request||parsed.origin!=='http://127.0.0.1:1'||parsed.pathname!=='/api/models/providers/local')throw Error('unexpected request');
    const headers=new Headers(init.headers);
    if(headers.has('authorization'))throw Error('unexpected auth');
    request={types:parsed.search,conditional:headers.get('if-none-match')};
    const responseHeaders=new Headers();
    if(test.tag)responseHeaders.set('etag',test.tag);
    if(test.date)responseHeaders.set('last-modified',test.date);
    return new Response(test.status===304?null:JSON.stringify(test.rows),{status:test.status,headers:responseHeaders});
 };
 await provider.refreshModels({stored,force:true,allowNetwork:true,signal:new AbortController().signal,
     publish:async ev=>{if(ev.persist)stored=ev.persist;ev.update?.();return true}});
 const {checkedAt,...catalog}=stored;
 out.push({request,catalog});
}
console.log(JSON.stringify(out));
'''


def cases(source):
    for n in range(16):
        entries=[dict(item(f'example-{n}',kind),provider='local',baseUrl=source) for kind in ('chat','image','classifier')]
        yield dict(status=200,rows=entries,tag=f'W/"v{n}"',date=DATE)
        yield dict(status=304)
        yield dict(status=200,rows=dict(models=[]),tag='"empty"',date=DATE)
        yield dict(status=200,rows=dict(models=entries[:1]),date=DATE)


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src/core/remote-catalog-provider.ts','packages/coding-agent/src/utils/management-http.ts'],cwd=pi,check=True)
    observed=[]
    def serve(peer,i):
        observed.append(dict(types='?'+peer.path.split('?')[1],conditional=peer.headers.get('If-None-Match')))
        reply(peer,**inputs[i])
    with tempfile.TemporaryDirectory() as tmp,mirror(serve) as server:
        home=Path(tmp).resolve();wd=home/'work';wd.mkdir(mode=0o700);env=isolated(home)
        inputs=list(cases(server.url))
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,input=pack(inputs).encode(),timeout=35))
        assert len(ref)==len(inputs)==64
        cache=home/'.rho/agent/models-store.json'
        for i,expected in enumerate(ref):
            p=sp.run([app,'--refresh-models','--base-url',server.url],cwd=wd,env=env,capture_output=True,stdin=sp.DEVNULL,timeout=7)
            assert (p.returncode,p.stdout,p.stderr)==(0,b'',b''),(i,p.stderr)
            data=json.loads(cache.read_text())['local']
            assert data.pop('source')==server.url and data.pop('checkedAt')>0
            assert data==expected['catalog'] and observed[i]==expected['request'],(i,data,expected,observed[i])
        assert server.requests==[PATH]*64 and server.auth==[[]]*64
    print(f'{PI_SHA}: 64 forced refreshes matched type negotiation, validators and stored data, including 16 not-modified replies')


if __name__=='__main__':main(*sys.argv[1:])
