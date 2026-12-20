"""Hydrate synthetic model shards in a disposable Pi package root and compare to Rho's single-file snapshot."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from check_catalog import OUTPUT,PROVIDERS,invoke,model,source
from contract import PI_SHA,isolated,pack


REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {mkdirSync,readFileSync,writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {hydrateModelCatalog} from './packages/ai/scripts/hydrate-model-catalog.ts';
import {validateGeneratedModelData} from './packages/ai/scripts/model-data.ts';
const {base,providers,cases}=await json(process.stdin);
const src=join(base,'src'),dir=join(src,'providers'),data=join(dir,'data');
mkdirSync(dir,{recursive:true});
writeFileSync(join(src,'models.generated.ts'),providers.map((id,i)=>
 `import { T${i}_CLASSIFIER_MODELS, T${i}_IMAGE_MODELS, T${i}_MODELS } from "./providers/${id}.models.ts";`).join('\n'));
for(const id of providers)writeFileSync(join(dir,id+'.models.ts'),'');
const path=join(base,'input.json');
for(const [i,models] of cases.entries()){
 writeFileSync(path,JSON.stringify(models));
 hydrateModelCatalog(base,path);
 validateGeneratedModelData(base);
 const files=['.manifest.json',...providers.map(id=>id+'.json')];
 writeFileSync(join(base,i+'.jsonl'),files.map(file=>readFileSync(join(data,file),'utf8')).join(''));
}
'''


def cases():
    for n in range(64):
        doc=source()
        for i in range(n%8):
            row=model(kind=('chat','image','classifier')[(n+i)%3],key=f'custom:𐀀-{i}',api=f'api-{(i+n)%4}')
            row['name']='模型 "月" \\🦎';row['cost']['input']=(n+i)/8 if (n+i)%8 else (n+i)//8
            if row['type']=='chat':row.update(compat=dict(supportsStore=False),thinkingLevelMap={'off':None})
            doc['alpha'].append(row)
        doc['beta'][0]['contextWindow']+=n
        if n%2:doc['alpha'].reverse()
        if n%4:doc=dict(reversed(list(doc.items())))
        yield doc


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve();batches=list(cases())
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/ai/scripts/model-data.ts','packages/ai/scripts/hydrate-model-catalog.ts'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'project';work.mkdir(mode=0o700);base=home/'reference'
        data=dict(base=str(base),providers=sorted(PROVIDERS),cases=batches)
        sp.run([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=isolated(home),
               input=pack(data).encode(),check=True,timeout=30)
        raw=work/'input.json'
        for i,doc in enumerate(batches):
            raw.write_text(pack(doc));invoke(app,work,'generate',raw)
            want,body=(base/f'{i}.jsonl').read_bytes().split(b'\n',1)
            header,got=(work/OUTPUT).read_bytes().split(b'\n',1)
            meta=json.loads(header);assert meta.pop('format')=='rho-catalog-v1'
            assert got==body and meta==json.loads(want),i
            invoke(app,work,'check',work/OUTPUT)
    print(f'{PI_SHA}: {len(batches)} manifests and {len(batches)*len(PROVIDERS)} typed API shards matched Pi hydration')


if __name__=='__main__':main(*sys.argv[1:])
