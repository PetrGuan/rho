"""Compare physical cut IDs and summary groups against the pinned Pi projection."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

from context_cases import compact,edit,message
from contract import PI_SHA,Server,isolated,pack,stream
from rpc_cases import Client


def cases():
    for keep in (1,4,12,18,31,50,96,200):
        for bits in range(16):
            rows=[message('first',None,'user','FIRST '+('🌙'*60)),
                  message('prior','first','assistant',[dict(type='text',text='PRIOR '+'a'*100)],stopReason='stop'),
                  message('input','prior','user','INPUT '+'b'*80)]
            if bits&1:
                cp=compact('cp','input','input','OLD SUMMARY');del cp['systemMessage'];rows.append(cp)
            if bits&2:
                call=dict(type='toolCall',id='q',name='read',arguments=dict(path='file'))
                rows.extend([message('call',rows[-1]['id'],'assistant',[call],stopReason='toolUse'),
                             message('r','call','toolResult',[dict(type='text',text='RESULT '+'x'*80)],toolName='read',toolCallId='q')])
            if bits&4:rows.append(edit('edit',rows[-1]['id'],'input','CHANGED '+'a'*36))
            rows.append(message('a',rows[-1]['id'],'assistant',[dict(type='text',text='LAST '+'c'*40)],stopReason='error' if bits&8 else 'stop'))
            if bits&8:rows.append(edit('hide','a','a',None))
            rows.append(dict(type='custom',id='meta',parentId=rows[-1]['id']))
            yield dict(rows=rows,keep=keep)


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    fixtures=list(cases());source='''
    import {prepareCompaction,DEFAULT_COMPACTION_SETTINGS} from './packages/coding-agent/src/core/compaction/compaction.ts';
    import {computeFileLists} from './packages/coding-agent/src/core/compaction/utils.ts';
    import {readFileSync} from 'node:fs';
    const names=messages=>messages.flatMap(m=>typeof m.content==='string'?[m.content]:m.content.map(b=>b.text??b.arguments.path));
    console.log(JSON.stringify(JSON.parse(readFileSync(0,'utf8')).map(({rows,keep})=>{
      const p=prepareCompaction(rows,{...DEFAULT_COMPACTION_SETTINGS,keepRecentTokens:keep});
      if(!p)return null;
      return {first:p.firstKeptEntryId,before:p.tokensBefore,history:names(p.messagesToSummarize),prefix:names(p.turnPrefixMessages),details:computeFileLists(p.fileOps)};
    })));'''
    with tempfile.TemporaryDirectory() as tmp,Server([stream([dict(content='summary')])]*(2*len(fixtures))) as peer:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        expected=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',source],input=pack(fixtures).encode(),cwd=pi,env=env,timeout=30))
        assert len(expected)==len(fixtures)
        # Rho rebuilds system state from the current launch instead of replaying the log.
        system=f'test\n\n<model>\nYou are powered by the model m (provider: local).\n</model>\n\n<cwd>\n{work}\n</cwd>'
        system_tokens=(len(system.encode('utf-16-le'))//2+3)//4
        last=None;skipped=0;split=0
        for i,(case,want) in enumerate(zip(fixtures,expected)):
            key=f'check-{i}'
            def run(*args):
                return sp.check_output([app,*args],cwd=work,env=env,stdin=sp.DEVNULL,timeout=5)
            if case['keep']!=last:
                last=case['keep'];run('--set-settings',pack(dict(compaction=dict(keepRecentTokens=last))))
            rows=[dict(type='session',id=key,version=3,cwd=str(work)),*case['rows']]
            (work/'source').write_text('\n'.join(map(pack,rows))+'\n')
            assert run('--import-session','source')==(key+'\n').encode()
            start=len(peer.requests)
            with sp.Popen([app,'--session',key,'--mode','rpc','--no-tools','--system-prompt','test','--model','m','--base-url',peer.url],
                          cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                c=Client(proc)
                try:
                    got=c.call('compact',ok=want is not None);c.finish();assert not proc.stderr.read()
                finally:
                    if proc.poll() is None:proc.kill()
            sent=peer.requests[start:]
            if want is None:
                skipped+=1;assert got=='NothingToCompact' and not sent,(i,got);continue
            assert got['firstKeptEntryId']==want['first'],(i,got,want)
            assert got['tokensBefore']==want['before']+system_tokens,(i,got,want,system_tokens)
            assert got['details']==want['details'],(i,got,want)
            groups=[v for v in (want['history'],want['prefix']) if v]
            split+=int(len(groups)==2)
            assert len(sent)==len(groups),(i,len(sent),groups)
            for j,(req,group) in enumerate(zip(sent,groups)):
                assert 'tools' not in req
                text=req['messages'][1]['content'][0]['text']
                assert ('earlier portion of the current turn' in text)==(bool(want['prefix']) and j==len(groups)-1)
                assert all(fragment in text for fragment in group),(i,group,text)
                assert all(fragment not in text for other in groups if other is not group for fragment in other),(i,groups,text)
    print(f'{PI_SHA}: {len(fixtures)} compaction plans matched: {skipped} no-call, {split} two-stage, {len(fixtures)-skipped-split} one-stage')


if __name__=='__main__': main(*sys.argv[1:])
