"""Exercise the standalone catalog developer tool without an account, project config or network."""
import hashlib
import json
import os
from pathlib import Path
import resource
import signal
import socket
import subprocess as sp
import sys
import tempfile
from contract import isolated,pack


OUTPUT='models.rho.jsonl'
PROVIDERS=('beta','alpha-z','alpha')


def model(provider='alpha',kind='chat',key='model-a',api=None):
    row=dict(type=kind,id=key,name='Model '+key,api=api or kind+'-api',provider=provider,
             baseUrl='https://example.invalid/v1',input=['text'],cost=dict(input=1,output=2,cacheRead=0,cacheWrite=0))
    if kind=='image':row['output']=['image']
    else:row['contextWindow']=1000
    if kind=='chat':row.update(maxTokens=100,reasoning=False)
    return row


def source():
    return {'beta':[model('beta')],'alpha-z':[model('alpha-z')],
            'alpha':[model(kind='image'),model(),model(kind='classifier'),
                     model(key='more:b',api='alternate'),model(key='🦎'),model(key='\ue000')],
            'unused':[model('unused')]}


def short_write(limit=64):
    signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE,(limit,limit))


def invoke(app,work,mode,path,names=PROVIDERS,*,expect=None,prefix=(),env=None,**opts):
    p=sp.run([*prefix,app,mode,path,*names],env=env or isolated(work.parent),cwd=work,stdin=sp.DEVNULL,
             capture_output=True,timeout=8,**opts)
    assert p.stdout==b'' and p.returncode==int(expect is not None),(mode,names,p.returncode,p.stderr[:500])
    if expect is None:assert p.stderr==b'',p.stderr
    else:assert p.stderr==('rho-catalog: '+expect+'\n').encode(),(mode,p.stderr,expect)


def stamp(path):
    st=path.stat()
    return (st.st_ino,st.st_mtime_ns,st.st_ctime_ns,path.read_bytes())


def interrupt(probe,work,raw,out):
    prior=stamp(out)
    for mode in ('validate-only','generate','check'):
        for sig,code in ((signal.SIGTERM,143),(signal.SIGHUP,129)):
            parent,child=socket.socketpair()
            env=dict(isolated(work.parent),RHO_TEST_CATALOG_FD=str(child.fileno()))
            with parent,child,sp.Popen([probe,mode,out if mode=='check' else raw,*PROVIDERS],cwd=work,env=env,
                                       pass_fds=(child.fileno(),),stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                child.close();parent.settimeout(3)
                try:
                    assert parent.recv(1)==b'!'
                    p.send_signal(sig)
                    parent.close() # Release even when the signal arrived before poll.
                    stdout,stderr=p.communicate(timeout=7)
                    assert (p.returncode,stdout,stderr)==(code,b'',b'rho-catalog: Aborted\n'),(mode,p.returncode,stderr)
                finally:
                    if p.poll() is None:p.kill()
            assert stamp(out)==prior and set(work.iterdir())=={raw,out}
    print('Catalog signals: TERM/HUP after input close, 6 interrupted operations retained the prior snapshot')


def protect_during_sync(probe,work,raw,out):
    prior=stamp(out);parent,child=socket.socketpair()
    env=dict(isolated(work.parent),RHO_TEST_STORE_SYNC_FD=str(child.fileno()))
    pi=work.parent/'pi-alias';pi.symlink_to(work.parent/'absent');env['PI_CODING_AGENT_DIR']=str(pi)
    with parent,child,sp.Popen([probe,'generate',raw,*PROVIDERS],cwd=work,env=env,pass_fds=(child.fileno(),),
                               stdin=sp.DEVNULL,stdout=sp.PIPE,stderr=sp.PIPE) as p:
        child.close();parent.settimeout(4)
        try:
            assert parent.recv(1)==b'!' and list(work.glob('.rho-*/data'))
            pi.unlink();pi.symlink_to(work);parent.close()
            stdout,stderr=p.communicate(timeout=5)
            assert (p.returncode,stdout,stderr)==(1,b'',b'rho-catalog: PiStateIsReadOnly\n'),(p.returncode,stderr,stamp(out)==prior)
        finally:
            if p.poll() is None:p.kill()
    assert stamp(out)==prior and set(work.iterdir())=={raw,out}


def main(app,probe=None):
    app=Path(app).resolve()
    assert b'RHO_TEST_CATALOG_FD' not in app.read_bytes() and b'RHO_TEST_STORE_SYNC_FD' not in app.read_bytes()
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700)
        raw=work/'models.all.json';out=work/OUTPUT;bad=work/'bad.jsonl'
        raw.write_text(pack(source()));original=stamp(raw)
        invoke(app,work,'validate-only',raw)
        assert list(work.iterdir())==[raw]
        nohome=isolated(home);del nohome['HOME'],nohome['PI_CODING_AGENT_DIR']
        invoke(app,work,'generate',raw,expect='NoHome',env=nohome)
        assert not out.exists()
        invoke(app,work,'generate',raw)
        assert out.stat().st_mode&0o777==0o600
        locked=stamp(out);data=out.read_bytes();assert data.endswith(b'\n')
        invoke(app,work,'generate',raw,reversed(PROVIDERS));assert stamp(out)==locked
        invoke(app,work,'check',out);assert stamp(raw)==original and stamp(out)==locked
        header,*shards=data.splitlines(keepends=True);meta=json.loads(header)
        assert len(shards)==3 and meta['generatedAt']=='1970-01-01T00:00:00.000Z'
        for name,line in zip(sorted(PROVIDERS),shards):
            assert meta['files'][name+'.json']==hashlib.sha256(line).hexdigest()
        groups=json.loads(shards[0]);assert list(groups)==sorted(groups)
        for kind in ('chat','classifier','image'):
            assert groups[kind+'-api'][kind+':model-a']['type']==kind
        assert 'unused' not in data.decode()
        for names,err in [(('alpha',),'ProviderSetMismatch'),(('alpha','alpha'),'DuplicateProvider'),(('../bad',),'InvalidProvider')]:
            invoke(app,work,'check',out,names,expect=err)
        for modified,err in [
            (data[:-1],'IncompleteSnapshot'),(header+b''.join(shards[:-1]),'MissingShard'),(data+shards[-1],'ExtraShard'),
            (data.replace(b'Model model-a',b'Other model-a',1),'ShardHashMismatch'),
            (data.replace(meta['structureHash'].encode(),b'0'*64),'StructureHashMismatch'),
            (data.replace(b'1970-',b'2026-'),'InvalidCatalogTimestamp'),
            (data.replace(b'"schemaVersion":6',b'"schemaVersion":5'),'InvalidManifest'),
            (data.replace(b'"image-api":{',b'"wrong":{',1),'WrongApiGroup'),
            (data.replace(b'"chat:model-a":',b'"chat:other":',1),'WrongModelKey'),
            (header+shards[2]+shards[1]+shards[0],'WrongProvider'),
        ]:
            bad.write_bytes(modified);invoke(app,work,'check',bad,expect=err)
        bad.unlink()
        for patch,err in [
            (dict(type='future'),'InvalidModelType'),(dict(id=''),'InvalidModelId'),(dict(name=''),'InvalidModelName'),
            (dict(provider='other'),'WrongProvider'),(dict(api=''),'InvalidApi'),(dict(input=[]),'InvalidModalities'),
            (dict(output=['image']),'InvalidModalities'),(dict(reasoning=1),'InvalidReasoning'),
            (dict(maxTokens=0),'InvalidModelLimit'),(dict(contextWindow=0),'InvalidModelLimit'),
            (dict(cost={}), 'InvalidModelCost'),(dict(cost=dict(input=1,output=-1,cacheRead=0,cacheWrite=0)),'InvalidModelCost'),
            (dict(headers={'Authorization':'fixture-do-not-print'}),'CatalogCredentialsUnsupported'),
        ]:
            doc=source();doc['alpha'][1].update(patch);raw.write_text(pack(doc))
            invoke(app,work,'generate',raw,expect=err);assert stamp(out)==locked
        for rows,err in [([], 'EmptyShard'),([model(),model()],'DuplicateModel'),
                         ([model(),model(api='other')],'DuplicateModel'),([dict(model(kind='image'),output=['text'])],'InvalidModalities')]:
            doc=source();doc['alpha']=rows;raw.write_text(pack(doc));invoke(app,work,'validate-only',raw,expect=err)
        for body,err in [(b'{}','MissingProvider'),(b'{"alpha":[],"\\u0061lpha":[]}','DuplicateProvider'),
                         (b'{"alpha":[{"id":"x","id":"y"}]}','DuplicateField'),
                         (b'{"alpha":['+b'['*128+b']'*128+b']}','LimitExceeded'),(b'\xff','InvalidUtf8')]:
            raw.write_bytes(body);invoke(app,work,'generate',raw,expect=err);assert stamp(out)==locked
        doc=source();doc['alpha'][1]['name']='Updated';doc['unused']=[0]*140000
        raw.write_text(pack(doc));invoke(app,work,'validate-only',raw);assert stamp(out)==locked
        if probe:
            interrupt(Path(probe).resolve(),work,raw,out)
            protect_during_sync(Path(probe).resolve(),work,raw,out)
        invoke(app,work,'generate',raw,expect='WriteFailed',preexec_fn=short_write)
        assert stamp(out)==locked and set(work.iterdir())=={raw,out}
        # Allow every staging step but deny displacement of this one synthetic file at rename.
        deny=['/usr/bin/sandbox-exec','-D','DEST='+str(out),'-p',
              '(version 1)(allow default)(deny file-write-unlink (literal (param "DEST")))']
        invoke(app,work,'generate',raw,expect='AtomicReplaceFailed',prefix=deny)
        assert stamp(out)==locked and set(work.iterdir())=={raw,out}
        with out.open('rb') as old:
            invoke(app,work,'generate',raw)
            assert old.read()==data and b'Updated' in out.read_bytes()
        invoke(app,work,'check',out)
        deny_cleanup=['/usr/bin/sandbox-exec','-p',
                      '(version 1)(allow default)(deny file-write-unlink (regex #"/[.]rho-[a-f0-9]+$"))']
        invoke(app,work,'generate',raw,['alpha'],prefix=deny_cleanup,
               expect='models.rho.jsonl published; cleanup failed, inspect sibling .rho-* directory')
        leftover,=work.glob('.rho-*');leftover.rmdir()
        invoke(app,work,'check',out,['alpha'])
        assert b'beta.json' not in out.read_bytes()
        out.write_bytes(b'not a catalog');invoke(app,work,'generate',raw,expect='IncompleteSnapshot')
        assert out.read_bytes()==b'not a catalog';out.unlink()
        out.symlink_to(raw);invoke(app,work,'generate',raw,expect='NotRegularFile');assert out.is_symlink();out.unlink()
        os.link(raw,out);invoke(app,work,'generate',raw,expect='MultipleHardLinks');out.unlink()
        os.mkfifo(out);invoke(app,work,'generate',raw,expect='NotRegularFile');out.unlink()
        private=work/'.pi';private.mkdir(mode=0o700);invoke(app,private,'generate',raw,expect='PiStateIsReadOnly')
        assert not list(private.iterdir()) and not (home/'.rho').exists()
        alias=Path('/System/Volumes/Data'+str(work))
        assert alias.samefile(work)
        nested=work/'nested';nested.mkdir(mode=0o700)
        for key,err in [('RHO_CODING_AGENT_DIR','AgentDirInProject'),('PI_CODING_AGENT_DIR','PiStateIsReadOnly')]:
            for dest in (work,nested):
                for root in (alias,Path('/System/Volumes/Data'+str(dest))/OUTPUT/'future'):
                    invoke(app,dest,'generate',raw,env=dict(isolated(home),**{key:str(root)}),expect=err)
                    assert not (dest/OUTPUT).exists()
            state=work/'.state'
            for existing in (False,True):
                if existing:state.mkdir(mode=0o700)
                invoke(app,work,'generate',raw,env=dict(isolated(home),**{key:str(state)}))
                assert state.exists()==existing
                out.unlink()
            state.rmdir()
    print('Offline catalog: deterministic shards, validation, independent hashes, short writes, swap, cleanup and Data aliases passed')


if __name__=='__main__':main(*sys.argv[1:])
