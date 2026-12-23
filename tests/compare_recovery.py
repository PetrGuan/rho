"""Compare decision boundaries and request ceilings against pinned Pi, with synthetic logs."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
from context_cases import message
from contract import PI_SHA,Server,isolated,pack,temporary_home
from recovery_cases import completion


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/ai/src','packages/coding-agent/src'],cwd=pi,check=True)
    cases=[dict(used=p,output=n,reason=r,desired=d) for d in (0,8000) for p in (8,8999,9000,9001,9899,9900,10000,10001)
           for r,n in [('stop',0),('stop',1),('length',0),('length',901),('length',8000)]]
    source='''
    import {isContextOverflow,isRecoverableLength} from './packages/ai/src/utils/overflow.ts';
    import {clampMaxTokensToContext} from './packages/ai/src/api/simple-options.ts';
    import {shouldCompact} from './packages/coding-agent/src/core/compaction/compaction.ts';
    import {readFileSync} from 'node:fs';
    const contextWindow=10000;
    const context={messages:[{role:'assistant',timestamp:1,stopReason:'stop',usage:{totalTokens:5000}},
      {role:'user',timestamp:2,content:'recent'},{role:'user',timestamp:3,content:'Q'}]};
    console.log(JSON.stringify(JSON.parse(readFileSync(0,'utf8')).map(({used,output,reason,desired})=>{
      const limit=desired?clampMaxTokensToContext({contextWindow},context,desired):null;
      const m={role:'assistant',stopReason:reason,usage:{input:used-3,cacheRead:3,output,cacheWrite:0}};
      const overflow=isContextOverflow(m,contextWindow)||isRecoverableLength(m,desired);
      const threshold=shouldCompact(used+output,contextWindow,{enabled:true,reserveTokens:1000});
      return [limit,overflow?'overflow':threshold?'threshold':null,overflow&&reason!=='stop'];
    })));'''
    with temporary_home() as tmp,Server([]) as peer:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',source],input=pack(cases).encode(),cwd=pi,env=env,timeout=30))
        assert len(ref)==len(cases)
        def run(*args):
            result=sp.run([app,*args],cwd=work,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=6)
            if result.returncode:
                print('rho exit',result.returncode,'stdout bytes',len(result.stdout),'ResourceRootsChanged',b'ResourceRootsChanged' in result.stderr,file=sys.stderr)
                result.check_returncode()
            return result.stdout
        policy=dict(enabled=True,contextWindow=10000,reserveTokens=1000,keepRecentTokens=2)
        run('--set-settings',pack(dict(compaction=policy)))
        peer.script.append(completion('sample'))
        sample=run('--model','m','--base-url',peer.url,'--no-tools','--mode','json','-p','sample')
        anchor=[e['message']['usage'] for e in map(json.loads,sample.splitlines()) if e['type']=='message_end' and e['message']['role']=='assistant'][0]
        counts={'no-call':0,'compact':0,'retry':0}
        for i,(case,(limit,reason,retry)) in enumerate(zip(cases,ref)):
            if limit and 'maxTokens' not in policy:
                policy['maxTokens']=case['desired'];run('--set-settings',pack(dict(compaction=policy)))
            key=f'compare-{i}'
            rows=[dict(type='session',version=3,id=key,cwd=str(work)),message('o',None,'user','old text '*50),
                  message('a','o','assistant','prior',provider='local',model='m',stopReason='stop',usage=dict(totalTokens=5000,contextKey=anchor['contextKey'])),
                  message('t','a','user','recent')]
            (work/'source').write_text('\n'.join(map(pack,rows))+'\n');run('--import-session','source')
            first=len(peer.requests)
            peer.script.append(completion('A',case['used'],case['output'],case['reason'],3))
            if reason:peer.script.append(completion('memo'))
            if retry:peer.script.append(completion('ok'))
            events=list(map(json.loads,run('--session',key,'--mode','json','--model','m','--base-url',peer.url,'--no-tools','-p','Q').splitlines()))
            sent=peer.requests[first:]
            assert sent[0].get('max_tokens')==limit,(case,sent[0].get('max_tokens'),limit)
            ends=[(e['reason'],e['willRetry']) for e in events if e['type']=='compaction_end']
            assert ends==([(reason,retry)] if reason else []),(case,ends,reason,retry)
            assert len(sent)==1+int(bool(reason))+int(retry),(case,len(sent))
            assert [e['aborted'] for e in events if e['type']=='agent_settled']==[False]
            counts['retry' if retry else 'compact' if reason else 'no-call']+=1
    print(f'{PI_SHA}: {len(cases)} threshold, overflow, recovery and clamped request decisions matched: {counts}')


if __name__=='__main__':main(*sys.argv[1:])
