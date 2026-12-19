"""Compare failed turns, crash kinds and secret exclusion, not Pi's wider disclosure policy."""
import collections
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,isolated,pack


REFERENCE=r'''
import {readFileSync} from 'node:fs';
import {collectBugReportDiagnostics,redactJsonValue} from './packages/coding-agent/src/core/bug-report.ts';
const batches=JSON.parse(readFileSync(0,'utf8'));
console.log(JSON.stringify(batches.map(({settings,entries,crashes})=>{
  const d=collectBugReportDiagnostics({getEntries:()=>entries,getSessionId:()=>'synthetic'},crashes);
  return {safe:redactJsonValue(settings),assistant:d.assistantMessageCount,failed:d.assistant.length,
          crashes:d.crashes.map(c=>c.kind)};
})));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    cases=[]
    for i in range(64):
        secret=f'private-sentinel-{i}'
        url=('git:' if i%2 else '')+f'https://{secret}:{secret}@example.test/x?api-key={secret}&model=m'
        settings=dict(providers=[dict(apiKey=secret,headers={'Authorization':'Bearer '+secret},baseUrl=url)])
        entries=[]
        for k in range(i%12):
            entries.append(dict(type='message',id=str(k),message=dict(role='user',content=secret)))
            stop=['stop','error','aborted'][(i+k)%3]
            message=dict(role='assistant',content=secret,stopReason=stop)
            if stop!='stop':message['errorMessage']=secret
            entries.append(dict(type='message',id='a'+str(k),message=message))
        crashes=[dict(kind=['terminal_lost','fatal_error','uncaught_exception'][k%3],message=secret,notified=True,stack=secret) for k in range(i%6)]
        cases.append(dict(settings=settings,entries=entries,crashes=crashes))
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],input=pack(cases).encode(),cwd=pi,env=env,timeout=30))
        assert len(ref)==len(cases)
        for case,want in zip(cases,ref):
            assert 'private-sentinel' not in pack(want['safe'])
            raw='\n'.join(map(pack,[case['settings'],*case['entries'],*case['crashes']])).encode()
            p=sp.run([app,'--bug-report'],cwd=home,env=env,input=raw,capture_output=True,check=True,timeout=5)
            assert not p.stderr and b'private-sentinel' not in p.stdout
            result=json.loads(p.stdout);groups=result['diagnostics']
            assert result['messages']['assistant']==want['assistant']
            assert sum(d['count'] for d in groups if d['source']=='assistant')==want['failed']
            assert {d['code']:d['count'] for d in groups if d['source']=='crash'}==collections.Counter(want['crashes'])
        assert not list(home.rglob('*.jsonl'))
    print(f'{PI_SHA}: {len(ref)} reports matched assistant/failure counts, crash kinds and nested secret exclusion')


if __name__=='__main__':main(*sys.argv[1:])
