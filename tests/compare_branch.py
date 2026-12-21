"""Verify the source suffix, resolved destination and editor text against fixed Pi."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

from context_cases import edit,message
from contract import PI_SHA,Server,isolated,pack,stream
from rpc_cases import Client


def path(bits):
    def ask(key,parent):return message(key,parent,'user','marker-'+key+'!')
    def reply(key,parent):return message(key,parent,'assistant',[dict(type='text',text='marker-'+key+'!')],stopReason='stop')
    rows=[ask('root',None),reply('shared','root'),ask('user','shared' if bits&1 else None),reply('dest','user'),
          ask('task','shared'),reply('progress','task'),
          dict(type='custom_message',id='custom',parentId='progress',content='marker-custom!',customType='note',display=False),
          ask('final','custom')]
    if bits&2:rows.append(edit('edit','final','task','marker-new!'))
    if bits&4:rows.append(edit('hide',rows[-1]['id'],'progress',None))
    return rows


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    keys=['root','shared','user','dest','task','progress','custom','final']
    bodies=[path(i) for i in range(8)]
    source='''import {collectEntriesForBranchSummary,prepareBranchEntries} from './packages/coding-agent/src/core/compaction/branch-summarization.ts';
    import {readFileSync} from 'node:fs';
    const {bodies,keys}=JSON.parse(readFileSync(0,'utf8'));
    function content(m){return typeof m.content==='string'?m.content:m.content.map(c=>c.text).join('')}
    console.log(JSON.stringify(bodies.map(rows=>{
        const byId=new Map(rows.map(r=>[r.id,r]));
        const view={getEntry:id=>byId.get(id),getBranch:id=>{const path=[];while(id){const r=byId.get(id);path.unshift(r);id=r.parentId}return path}};
        return keys.map(key=>{
            const r=byId.get(key);const draft=r.type==='custom_message'?content(r):r.message.role==='user'?content(r.message):null;
            const target=draft===null?r.id:r.parentId;
            const {entries}=collectEntriesForBranchSummary(view,rows.at(-1).id,target);
            return {target,draft,texts:prepareBranchEntries(entries).messages.map(content)};
        });
    })));'''
    expected_count=len(keys)*len(bodies)
    # Avoid the shared user-owned TMPDIR: unrelated sibling churn can invalidate the pinned Pi alias.
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp,Server([stream([dict(content='summary')])]*expected_count) as peer:
        home=Path(tmp).resolve();cwd=home/'work';cwd.mkdir(mode=0o700);env=isolated(home)
        references=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',source],input=pack(dict(bodies=bodies,keys=keys)).encode(),env=env,cwd=pi,timeout=30))
        cases=0
        assert len(bodies)==len(references)
        for rows,group in zip(bodies,references):
            assert len(keys)==len(group)
            for key,want in zip(keys,group):
                cases+=1;name='case-'+str(cases)
                header=dict(type='session',id=name,cwd=str(cwd),version=3)
                (cwd/'source').write_text('\n'.join(map(pack,[header,*rows]))+'\n')
                assert sp.check_output([app,'--import-session','source'],stdin=sp.DEVNULL,cwd=cwd,env=env,timeout=5)==(name+'\n').encode()
                old=len(peer.requests)
                with sp.Popen([app,'--session',name,'--model','m','--base-url',peer.url,'--mode','rpc'],env=env,cwd=cwd,
                              stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                    c=Client(proc)
                    try:
                        result=c.call('rho_navigate_tree',entryId=key,summarize=True)
                        c.finish();assert not proc.stderr.read()
                    except Exception:
                        if proc.poll() is not None:print(name,key,proc.returncode,proc.stderr.read(512),file=sys.stderr)
                        raise
                    finally:
                        if proc.poll() is None:proc.kill()
                assert result.get('editorText')==want['draft'] and not result['cancelled']
                if not want['texts']:
                    assert len(peer.requests)==old and 'summaryEntry' not in result
                    continue
                assert result['summaryEntry']['parentId']==want['target']
                assert result['summaryEntry']['fromId']==rows[-1]['id']
                request,=peer.requests[old:]
                text=request['messages'][-1]['content'][0]['text']
                assert [s.split('!')[0]+'!' for s in text.split('marker-')[1:]]==[s[7:] for s in want['texts']],(key,want,text)
        assert cases==expected_count
        print(f'{PI_SHA}: {cases} branch-summary source paths, parent IDs and restored drafts matched')


if __name__=='__main__': main(*sys.argv[1:])
