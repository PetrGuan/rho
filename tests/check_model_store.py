"""Two isolated model cache peers and an optional pinned FileModelsStore comparison."""
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import socket
import subprocess as sp
import sys
import tempfile
from check_catalog import model,short_write,stamp
from contract import PI_SHA,isolated,pack


REFERENCE=r'''
import {json} from 'node:stream/consumers';
import {FileModelsStore} from './packages/coding-agent/src/core/models-store.ts';
const store=new FileModelsStore(process.env.HOME+'/reference.json'),out=[];
for(const {op,provider,data} of await json(process.stdin)){
 if(op==='read') out.push(await store.read(provider));
 else if(op==='update')await store.write(provider,data);
 else await store.delete(provider);
}
console.log(JSON.stringify(out));
'''


def command(key,data=None):
    return dict(op='read',provider=key) if data is None else dict(op='update',provider=key,data=data)


def entry(key,i):
    return dict(models=[model(key,'chat',f'id-{i}'),model(key,'image',f'id-{i}')],
                etag=f'"tag-{i}"',source='https://example.invalid',lastModified=i,checkedAt=i+10)


def compare(pi,run,home):
    pi=Path(pi).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src/core/models-store.ts',
            'packages/coding-agent/src/core/auth-storage.ts','packages/coding-agent/src/utils/paths.ts'],cwd=pi,check=True)
    ops=[]
    for i in range(64):
        key=f'p{i%7}';other=f'p{(i+3)%7}'
        value=entry(key,i)
        if i%5==0:value['models']=[]
        ops.extend([command(key,value),command(key),command(other)])
        if i%4==0:ops.append(dict(op='delete',provider=other))
        ops.append(command(other))
    ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=isolated(home),input=pack(ops).encode(),timeout=40))
    rows=run(ops)
    assert len(rows)==len(ops) and all('failure' not in row for row in rows)
    actual=[row.get('value') for cmd,row in zip(ops,rows) if cmd['op']=='read']
    assert len(ref)==192 and actual==ref
    print(f'{PI_SHA}: 64 cache updates, 16 deletions and 192 independent provider reads matched FileModelsStore')


def no_home(app,work,state):
    env=isolated(work.parent);del env['HOME'],env['PI_CODING_AGENT_DIR']
    ops=[command('a'),command('a',entry('a',88)),dict(op='delete',provider='a')]
    path=state/'models-store.json';before=stamp(path) if path.exists() else None
    p=sp.run([app,state],cwd=work,env=env,input=''.join(pack(o)+'\n' for o in ops).encode(),capture_output=True,timeout=6,check=True)
    assert [json.loads(line) for line in p.stdout.splitlines()]==[dict(failure='NoHome')]*3,p.stdout[:128]
    if before:assert stamp(path)==before
    else:assert not state.exists()


def revalidate(app,home,work,state):
    path=state/'models-store.json';prior=stamp(path)
    original=home/'original';original.mkdir(mode=0o700);pi=home/'pi';pi.symlink_to(original)
    default=home/'.pi'/'agent';default.parent.mkdir(mode=0o700);default.symlink_to(original)
    for phase,mode in [('SYNC','update'),('SYNC','delete')]+[('WAIT',op) for op in ('read','update','delete')]:
        for changed in ('pi','permission','default','empty','both'):
            parent,child=socket.socketpair()
            env=dict(isolated(home),PI_CODING_AGENT_DIR=str(pi))
            if changed=='default':del env['PI_CODING_AGENT_DIR']
            if changed=='empty':env['PI_CODING_AGENT_DIR']=''
            env[f'RHO_TEST_STORE_{phase}_FD']=str(child.fileno())
            command=dict(op=mode,provider='a')
            if mode=='update':command['data']=entry('a',99)
            lock=os.open(state,os.O_RDONLY)
            try:
                if phase=='WAIT':fcntl.flock(lock,fcntl.LOCK_EX)
                with parent,child,sp.Popen([app,state],cwd=work,env=env,pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                    child.close();parent.settimeout(4)
                    try:
                        p.stdin.write((pack(command)+'\n').encode());p.stdin.flush()
                        assert parent.recv(1)==b'!'
                        assert bool(list(state.glob('.rho-*/data')))==(phase=='SYNC')
                        if changed=='pi':pi.unlink();pi.symlink_to(state)
                        elif changed=='permission':state.chmod(0o755)
                        else:
                            default.unlink();default.symlink_to('/System/Volumes/Data'+str(state) if changed=='both' else state)
                        fcntl.flock(lock,fcntl.LOCK_UN);parent.close()
                        out,err=p.communicate(timeout=5)
                        want='UnsafeStateDirectory' if changed=='permission' else 'PiStateIsReadOnly'
                        assert p.returncode==0 and not err and json.loads(out)==dict(failure=want),(phase,mode,changed,out,err,stamp(path)==prior)
                    finally:
                        if p.poll() is None:p.kill()
            finally:
                os.close(lock);state.chmod(0o700)
                for link in (pi,default):link.unlink();link.symlink_to(original)
            assert stamp(path)==prior and list(state.iterdir())==[path]


def check_auth_alias(app,home,work):
    state=home/'private';state.mkdir(mode=0o700);path=state/'auth.json'
    args=[app,state];env=isolated(home)
    def op(name):return (pack(dict(op='auth_'+name,provider='openai'))+'\n').encode()
    blocked=dict(failure='PiStateIsReadOnly')
    for pi in (home/'.pi/agent',Path(env['PI_CODING_AGENT_DIR'])):
        pi.mkdir(mode=0o700,parents=True,exist_ok=True);alias=pi/'auth.json'
        future=home/'missing'/'state'
        alias.symlink_to('/System/Volumes/Data'+str(future/'auth.json'))
        out=sp.check_output([app,future],env=env,cwd=work,input=op('create'),timeout=5)
        assert json.loads(out)==blocked and not future.parent.exists();alias.unlink()
        path.write_text(pack(dict(openai=dict(type='api_key',key='synthetic-only'))));path.chmod(0o600);prior=stamp(path)
        with sp.Popen(args,cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            try:
                p.stdin.write(op('list'));p.stdin.flush();assert select.select([p.stdout],[],[],4)[0]
                assert json.loads(p.stdout.readline())==dict(generation=0)
                alias.symlink_to(path)
                out,err=p.communicate(op('list')+op('delete'),timeout=5)
                assert p.returncode==0 and not err and [json.loads(v) for v in out.splitlines()]==[blocked]*2
            finally:
                if p.poll() is None:p.kill()
        assert stamp(path)==prior;alias.unlink()
        for mode in ('delete','create'):
            if mode=='create':path.unlink()
            parent,child=socket.socketpair();sync=dict(env,RHO_TEST_STORE_SYNC_FD=str(child.fileno()))
            with parent,child,sp.Popen(args,cwd=work,env=sync,pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                child.close();parent.settimeout(4)
                try:
                    p.stdin.write(op(mode));p.stdin.flush();assert parent.recv(1)==b'!'
                    assert list(state.glob('.rho-*/data'));alias.symlink_to('/System/Volumes/Data'+str(path));parent.close()
                    out,err=p.communicate(timeout=5);assert p.returncode==0 and not err and json.loads(out)==blocked,(mode,out)
                finally:
                    if p.poll() is None:p.kill()
            if mode=='delete':assert stamp(path)==prior
            else:assert not path.exists()
            assert not list(state.glob('.rho-*'));alias.unlink()
    (home/'.pi/agent').rmdir();(home/'.pi').rmdir()
    print('Credential store: default and explicit Pi file aliases blocked at cache hit, delete, create and post-sync')


def check_saved_history(args,env,work,file,marker,previous,successor,record):
    # Independent, already running owners can see these disk revisions in different orders.
    def install(value,data):
        file.write_text(pack(dict(openai=value)));file.chmod(0o600)
        marker.write_bytes(data);marker.chmod(0o600)
    denied=dict(result='review_required');pending=dict(failure='RotationNeedsReview')
    for case in ('mixed_api',96,16,80,111,112,'one_byte','damaged_intent','independent_intent','unassociated','loose','truncated','partial','magic','body','installed','retired','pending','other','absent','unlocked','replace','remove'):
        with tempfile.TemporaryFile() as trace,sp.Popen(args,cwd=work,env=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno())),
                pass_fds=(trace.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            try:
                def op(name):
                    p.stdin.write((pack(dict(op=name,provider='openai',renew=True))+'\n').encode());p.stdin.flush()
                    assert select.select([p.stdout],[],[],4)[0]
                    return json.loads(p.stdout.readline())
                if isinstance(case,int) or case in ('mixed_api','one_byte','damaged_intent','independent_intent'):
                    install(previous,record);assert op('refresh')==pending
                    marker.write_bytes(b'')
                    command=(pack(dict(op='rotate',provider='openai'))+'\n').encode()
                    lost=sp.check_output(args,cwd=work,env=env,input=command,preexec_fn=short_auth_write,timeout=5)
                    assert json.loads(lost)==dict(result='rotation_unsaved')
                    if case=='damaged_intent':
                        damaged=bytearray(marker.read_bytes());damaged[-1]^=1;marker.write_bytes(damaged)
                    if case=='one_byte':
                        prefix=marker.read_bytes()[:1];assert prefix not in (b'\0',b'\x01');marker.write_bytes(prefix)
                    if isinstance(case,int) or case=='mixed_api':
                        prefix=marker.read_bytes();assert len(prefix)==112 and prefix[:16]!=record[:16]
                        split=case if isinstance(case,int) else 96
                        if case=='mixed_api':file.write_text(pack(dict(openai=dict(type='api_key',key='unrelated'))))
                        marker.write_bytes(prefix[:split]+record[split:]);before=stamp(marker)
                        assert op('recover')==denied and stamp(marker)==before
                    else:
                        assert op('refresh')==pending
                        install(successor,record);assert op('recover')==denied
                        assert marker.read_bytes()==record
                    assert op('logout')['storage']=='committed'
                    install(successor,b'');assert op('refresh')==pending,(case,'after logout')
                    assert op('rotate')==denied;trace.seek(0);assert not trace.read()
                elif case=='unassociated':
                    install(previous,record);assert op('recover')['storage']=='committed'
                    marker.write_bytes(b'\0');file.write_bytes(b'{');assert op('recover')==dict(result='not_committed')
                    install(successor,record);assert op('recover')==denied
                    assert marker.read_bytes()==record and op('refresh')==pending
                    assert op('logout')['storage']=='committed'
                elif case=='loose':
                    install(dict(type='api_key',key='unrelated'),b'?'+record[1:])
                    assert op('logout')['storage']=='committed' and marker.read_bytes()==b''
                    install(previous,b'');assert op('refresh')==pending,(case,'rollback')
                elif case=='truncated':
                    install(previous,record);file.write_bytes(b'{')
                    invalid=stamp(file);assert op('recover')==dict(result='not_committed') and stamp(file)==invalid
                    install(previous,b'');assert op('refresh')==pending,(case,'rollback')
                elif case=='partial':
                    install(previous,record[:8]);before=stamp(marker)
                    assert op('logout')==dict(result='unsynchronized',storage='committed')
                    assert json.loads(file.read_bytes())=={} and stamp(marker)==before
                    assert op('refresh')==pending
                elif case in ('magic','body'):
                    # The receipt signature follows the independently checked intent.
                    broken=record[:112]+b'?'+record[113:] if case=='magic' else record[:-1]+b'?'
                    install(previous,broken);assert op('recover')==denied,(case,'corrupt')
                    marker.write_bytes(b'');assert op('refresh')==pending,(case,'rollback')
                    marker.write_bytes(record);assert op('recover')['storage']=='committed'
                    assert json.loads(file.read_bytes())==dict(openai=successor)
                elif case in ('other','absent'):
                    install(dict(type='api_key',key='unrelated'),record)
                    if case=='absent':file.unlink()
                    assert op('recover')==denied
                    install(previous,b'');assert op('refresh')==pending,(case,'rollback')
                elif case in ('installed','unlocked'):
                    install(successor,record);assert op('recover')['storage']=='unchanged'
                    install(previous,b'')
                    if case=='unlocked':marker.unlink()
                    assert op('refresh')==pending,(case,'rollback')
                    if case=='unlocked':assert not marker.exists()
                elif case in ('replace','remove'):
                    install(previous,b'?'+record[1:]);assert op('recover')==denied
                    action='login' if case=='replace' else 'logout'
                    result=op(action);assert result.get('storage')=='committed',(case,result)
                    assert marker.read_bytes()==b'' and bool(json.loads(file.read_bytes()))==(case=='replace')
                else:
                    install(previous,record)
                    if case=='retired':
                        assert op('recover')['storage']=='committed';install(previous,b'\0')
                    else:
                        assert op('refresh')==pending;install(dict(successor,access='third',expires=3000),b'\0')
                    assert op('refresh')==pending
                    assert op('logout')['storage']=='committed'
                    install(successor,b'');assert op('refresh')==pending,(case,'replay')
                p.stdin.close();assert p.wait(4)==0 and not p.stderr.read()
            finally:
                if p.poll() is None:p.kill()
    install(previous,record)


def short_auth_write():
    # Let the exchange intent reach disk; fail the larger auth.json replacement.
    short_write(112)


def check_exchange_evidence(args,env,work,file,marker,old,new,record):
    # In one live owner, observe a provider response even when auth.json cannot record it.
    for case in ('other_api','other_logout','legacy',96,16,40,80,112,'external_restore','unidentified','failed_logout','write_failed','normal','missing_lock'):
        with tempfile.TemporaryFile() as trace,sp.Popen(args,cwd=work,env=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno())),
                      pass_fds=(trace.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE,
                      preexec_fn=short_auth_write if case in ('write_failed','failed_logout','external_restore') else None) as p:
            try:
                def call(name):
                    p.stdin.write((pack(dict(op=name,provider='openai',renew=True))+'\n').encode());p.stdin.flush()
                    assert select.select([p.stdout],[],[],4)[0];return json.loads(p.stdout.readline())
                file.write_text(pack(dict(openai=old)));marker.write_bytes(record);marker.chmod(0o600)
                if case=='legacy':
                    assert call('recover')['storage']=='committed'
                    file.write_text(pack(dict(openai=old)));marker.write_bytes(b'\0')
                    assert call('refresh')==dict(failure='RotationNeedsReview')
                    assert call('logout')['storage']=='committed'
                    file.write_text(pack(dict(openai=new)));assert marker.read_bytes()==b''
                    assert call('refresh')==dict(failure='RotationNeedsReview'),case
                    assert call('rotate')==dict(result='review_required');trace.seek(0);assert not trace.read()
                elif case in ('other_api','other_logout'):
                    marker.write_bytes(b'?'+record[1:]);assert call('refresh')==dict(failure='RotationNeedsReview')
                    replace='login' if case=='other_api' else 'logout'
                    command=(pack(dict(op=replace,provider='openai'))+'\n').encode()
                    assert json.loads(sp.check_output(args,cwd=work,env=env,input=command,timeout=6))['storage']=='committed'
                    actual=call('refresh');assert actual.get('view',{}).get('configured')==(replace=='login'),(case,actual)
                    file.write_text(pack(dict(openai=new)))
                    assert call('refresh')==dict(failure='RotationNeedsReview')
                    assert call('rotate')==dict(result='review_required');trace.seek(0);assert not trace.read()
                elif isinstance(case,int):
                    # The readable receipt belongs to the previous refresh token, not the current one.
                    assert call('refresh')==dict(failure='RotationNeedsReview')
                    file.write_text(pack(dict(openai=new)));marker.write_bytes(b'')
                    cmd=(pack(dict(op='rotate',provider='openai',renew=True))+'\n').encode()
                    lost=sp.check_output(args,cwd=work,env=env,input=cmd,timeout=5,preexec_fn=short_auth_write)
                    assert json.loads(lost)==dict(result='rotation_unsaved')
                    prefix=marker.read_bytes();assert len(prefix)==112 and prefix[:16]!=record[:16]
                    marker.write_bytes(prefix[:case]+record[case:]);file.write_text(pack(dict(openai=dict(type='api_key',key='unrelated'))))
                    assert call('recover')==dict(result='review_required') and call('logout')['storage']=='committed'
                    file.write_text(pack(dict(openai=new)));assert marker.read_bytes()==b''
                    assert call('refresh')==dict(failure='RotationNeedsReview'),case
                    assert call('rotate')==dict(result='review_required');trace.seek(0);assert not trace.read()
                elif case=='unidentified':
                    marker.write_bytes(b'\0');file.write_bytes(b'{')
                    assert call('recover')==dict(result='not_committed')
                    file.write_text(pack(dict(openai=old)));marker.write_bytes(b'')
                    assert call('refresh')==dict(failure='RotationNeedsReview')
                    assert call('rotate')==dict(result='review_required')
                    assert call('logout')['storage']=='committed'
                elif case in ('failed_logout','external_restore'):
                    file.write_text(pack(dict(openai=new,google=dict(type='api_key',key='x'*100))))
                    assert call('refresh')==dict(failure='RotationNeedsReview');marker.unlink()
                    before=stamp(file);assert call('logout')==dict(result='not_committed') and stamp(file)==before
                    assert call('refresh')==dict(failure='RotationNeedsReview')
                    marker.write_bytes(record)
                    if case=='external_restore':
                        cmd=(pack(dict(op='recover',provider='openai'))+'\n').encode()
                        assert json.loads(sp.check_output(args,cwd=work,env=env,input=cmd,timeout=5))['storage']=='unchanged'
                    else:assert call('recover')['storage']=='unchanged'
                    checked=call('refresh');assert checked.get('view',{}).get('configured'),checked
                elif case=='missing_lock':
                    file.write_bytes(b'{');assert call('recover')==dict(result='not_committed')
                    file.write_text(pack(dict(openai=new)));marker.unlink()
                    assert call('refresh')==dict(failure='RotationNeedsReview') and not marker.exists()
                    assert call('rotate')==dict(result='review_required') and not marker.exists()
                else:
                    if case=='normal':
                        assert call('recover')['storage']=='committed' and call('rotate')['storage']=='committed'
                    else:
                        marker.write_bytes(b'');assert call('rotate')==dict(result='rotation_unsaved')
                    file.write_text(pack(dict(openai=old)));marker.write_bytes(record);before=stamp(file)
                    outcome=call('recover');assert outcome==dict(result='review_required'),(case,outcome)
                    assert stamp(file)==before and marker.read_bytes()==record
                p.stdin.close();assert p.wait(4)==0 and not p.stderr.read()
            finally:
                if p.poll() is None:p.kill()
    # A verified API key can be replaced by an OAuth account before the local inspector reads it.
    file.write_text(pack(dict(openai=old)));marker.write_bytes(b'\0');marker.chmod(0o600)
    a,b=socket.socketpair();scan=(pack(dict(op='refresh',provider='openai'))+'\n').encode()
    with a,b,sp.Popen(args,cwd=work,env=dict(env,RHO_TEST_AUTH_INSPECT_FD=str(b.fileno())),pass_fds=(b.fileno(),),
                      stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
        b.close();a.settimeout(5)
        try:
            p.stdin.write(scan);p.stdin.flush();assert select.select([p.stdout],[],[],5)[0]
            assert json.loads(p.stdout.readline())==dict(failure='RotationNeedsReview')
            login=(pack(dict(op='login',provider='openai'))+'\n').encode()
            assert json.loads(sp.check_output(args,cwd=work,env=env,input=login,timeout=5))['storage']=='committed'
            p.stdin.write(scan);p.stdin.flush();assert a.recv(1)==b'!'
            file.write_text(pack(dict(openai=new)));a.close();out,err=p.communicate(timeout=5)
            assert p.returncode==0 and not err and json.loads(out)==dict(failure='RotationNeedsReview'),out
        finally:
            if p.poll() is None:p.kill()
    marker.write_bytes(b'');marker.chmod(0o600)
    for api in (True,False):
        # A known spent OAuth credential is also ineligible without a provider-wide seal.
        file.write_text(pack(dict(openai=old)))
        a,b=socket.socketpair()
        with a,b,sp.Popen(args,cwd=work,env=dict(env,RHO_TEST_AUTH_INSPECT_FD=str(b.fileno())),pass_fds=(b.fileno(),),
                          stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(5)
            try:
                p.stdin.write((pack(dict(op='rotate',provider='openai'))+'\n').encode());p.stdin.flush()
                assert a.recv(1)==b'!';a.sendall(b'!');assert select.select([p.stdout],[],[],4)[0]
                assert json.loads(p.stdout.readline())['storage']=='committed'
                if api:assert json.loads(sp.check_output(args,cwd=work,env=env,input=login,timeout=5))['storage']=='committed'
                p.stdin.write(scan);p.stdin.flush();assert a.recv(1)==b'!'
                file.write_text(pack(dict(openai=old)));a.close();out,err=p.communicate(scan,timeout=6)
                assert p.returncode==0 and not err
                assert list(map(json.loads,out.splitlines()))==[dict(failure='CredentialChanged'),dict(failure='RotationNeedsReview')],out
            finally:
                if p.poll() is None:p.kill()


def check_rotation(app,home,work):
    root=home/'rotation';root.mkdir(mode=0o700);file=root/'auth.json'
    args=[app,root];env=isolated(home);cmd=(pack(dict(op='rotate',provider='openai'))+'\n').encode()
    old=dict(type='oauth',access='synthetic-old',refresh='synthetic-previous',expires=1000)
    new=dict(type='oauth',access='synthetic-renewed-access-for-tests',refresh='synthetic-next',expires=2000)
    def reset():file.write_text(pack(dict(openai=old)));file.chmod(0o600);return stamp(file)
    before=reset()
    with tempfile.TemporaryFile() as trace:
        failed=sp.check_output(args,cwd=work,env=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno())),
                               pass_fds=(trace.fileno(),),input=cmd,timeout=5,preexec_fn=short_write)
        trace.seek(0);assert not trace.read() and stamp(file)==before
        assert json.loads(failed)==dict(result='not_committed') and (root/'.auth-openai.lock').read_bytes()==b''
    # The final authority check can fail after the intent was flushed but before exchange.
    marker=root/'.auth-openai.lock';alias=Path(env['PI_CODING_AGENT_DIR'])/'auth.json'
    a,b=socket.socketpair()
    with a,b,tempfile.TemporaryFile() as trace:
        cfg=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno()),RHO_TEST_INTENT_FD=str(b.fileno()))
        with sp.Popen(args,cwd=work,env=cfg,pass_fds=(b.fileno(),trace.fileno()),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            b.close();a.settimeout(4)
            try:
                p.stdin.write(cmd);p.stdin.flush();assert a.recv(1)==b'!' and marker.stat().st_size==112
                alias.symlink_to(file);a.close();out,err=p.communicate(timeout=6);trace.seek(0)
                assert not err and not trace.read() and stamp(file)==before
                assert json.loads(out)==dict(result='not_committed') and marker.read_bytes()==b'',out
            finally:
                alias.unlink(missing_ok=True)
                if p.poll() is None:p.kill()
    for override in (True,False):
        pi=home/'pi-target' if override else home/'.pi/agent';pi.parent.mkdir(mode=0o700,exist_ok=True)
        a,b=socket.socketpair()
        with a,b,tempfile.TemporaryFile() as trace:
            cfg=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno()),RHO_TEST_INTENT_FD=str(b.fileno()))
            if override:cfg['PI_CODING_AGENT_DIR']=str(pi)
            with sp.Popen(args,cwd=work,env=cfg,pass_fds=(b.fileno(),trace.fileno()),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                b.close();a.settimeout(4)
                try:
                    p.stdin.write(cmd);p.stdin.flush();assert a.recv(1)==b'!';armed=stamp(marker)
                    pi.symlink_to('/System/Volumes/Data'+str(root));a.close();out,err=p.communicate(timeout=6);trace.seek(0)
                    assert not err and not trace.read() and stamp(file)==before
                    assert json.loads(out)==dict(result='review_required') and stamp(marker)==armed,out
                finally:
                    pi.unlink(missing_ok=True)
                    if p.poll() is None:p.kill()
        marker.write_bytes(b'')
    (home/'.pi').rmdir()
    assert json.loads(sp.check_output(args,cwd=work,env=env,input=cmd,timeout=6))['storage']=='committed'
    for phase in ('STORE_WAIT','ROTATE','STORE_SYNC'):
        before=reset();lock=os.open(root,os.O_RDONLY)
        try:
            if phase=='STORE_WAIT':fcntl.flock(lock,fcntl.LOCK_EX)
            parent,child=socket.socketpair()
            with parent,child,tempfile.TemporaryFile() as trace:
                cfg=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno()))
                cfg['RHO_TEST_'+phase+'_FD']=str(child.fileno())
                with sp.Popen(args,env=cfg,cwd=work,pass_fds=(trace.fileno(),child.fileno()),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
                    child.close();parent.settimeout(4)
                    try:
                        p.stdin.write(cmd);p.stdin.flush();assert parent.recv(1)==b'!'
                        assert bool(list(root.glob('.rho-*/data')))==(phase=='STORE_SYNC')
                        armed=(root/'.auth-openai.lock').read_bytes()
                        assert len(armed)==(0 if phase=='STORE_WAIT' else 112) and b'synthetic' not in armed
                        p.terminate();parent.close();out,err=p.communicate(timeout=6)
                        assert p.returncode==143 and not err and b'synthetic' not in out,(phase,p.returncode,out,err[:160])
                        trace.seek(0);assert trace.read()==(b'!' if phase=='STORE_SYNC' else b'')
                        if phase=='STORE_WAIT':
                            assert json.loads(out)==dict(result='not_committed') and stamp(file)==before
                        else:
                            assert json.loads(out)==dict(result='unsynchronized',storage='committed')
                            assert json.loads(file.read_bytes())==dict(openai=new)
                    finally:
                        if p.poll() is None:p.kill()
            marker=root/'.auth-openai.lock'
            assert set(root.iterdir())=={file,marker} and marker.read_bytes()==b'' and marker.stat().st_mode&0o777==0o600
        finally:os.close(lock)
    # A paused exchange must not block a different provider's logout or revert its change.
    file.write_text(pack(dict(openai=old,google=dict(type='api_key',key='test-only'))))
    a,b=socket.socketpair();c,d=socket.socketpair()
    def start(control,phase,trace):
        cfg=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno()));cfg['RHO_TEST_'+phase+'_FD']=str(control.fileno())
        p=sp.Popen(args,cwd=work,env=cfg,pass_fds=(control.fileno(),trace.fileno()),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE)
        control.close();p.stdin.write(cmd);p.stdin.flush();return p
    with a,b,c,d,tempfile.TemporaryFile() as trace,start(b,'ROTATE',trace) as p:
        a.settimeout(4);c.settimeout(4)
        try:
            assert a.recv(1)==b'!'
            other=sp.run(args,cwd=work,env=env,input=(pack(dict(op='logout',provider='google'))+'\n').encode(),
                         capture_output=True,check=True,timeout=3)
            assert not other.stderr and json.loads(other.stdout)['result']=='synchronized',other.stdout
            assert json.loads(file.read_bytes())==dict(openai=old)
            with start(d,'STORE_WAIT',trace) as q:
                try:
                    assert c.recv(1)==b'!';a.close();c.close()
                    for proc,storage in ((p,'committed'),(q,'unchanged')):
                        out,err=proc.communicate(timeout=6);assert proc.returncode==0 and not err and b'synthetic' not in out
                        assert json.loads(out)==dict(result='synchronized',storage=storage,view=dict(stored='oauth',configured=True,available_models=1))
                finally:
                    if q.poll() is None:q.kill()
        finally:
            if p.poll() is None:p.kill()
        trace.seek(0);assert not trace.read() and json.loads(file.read_bytes())==dict(openai=new)
    # Hold the directory past its normal 1 s admission timeout after the exchange has started.
    for which in (file,root):
        reset();a,b=socket.socketpair();lock=os.open(which,os.O_RDONLY)
        with a,b,tempfile.TemporaryFile() as trace,start(b,'ROTATE',trace) as p:
            a.settimeout(4)
            try:
                assert a.recv(1)==b'!';fcntl.flock(lock,fcntl.LOCK_SH if which==file else fcntl.LOCK_EX);a.close()
                assert not select.select([p.stdout],[],[],2)[0], 'post-exchange write abandoned at the admission timeout'
                fcntl.flock(lock,fcntl.LOCK_UN);out,err=p.communicate(timeout=6)
                assert not err and json.loads(out)['storage']=='committed' and json.loads(file.read_bytes())==dict(openai=new)
            finally:
                os.close(lock)
                if p.poll() is None:p.kill()
    # Even an unresponsive directory-lock holder must not strand shutdown with the only new value in memory.
    before=reset();a,b=socket.socketpair();lock=os.open(root,os.O_RDONLY)
    with a,b,tempfile.TemporaryFile() as trace,start(b,'ROTATE',trace) as p:
        a.settimeout(4)
        try:
            assert a.recv(1)==b'!';fcntl.flock(lock,fcntl.LOCK_EX);p.terminate();a.close()
            out,err=p.communicate(timeout=7)
            assert p.returncode==143 and not err and json.loads(out)==dict(result='deferred')
            assert stamp(file)==before and marker.stat().st_size>1
        finally:
            os.close(lock)
            if p.poll() is None:p.kill()
    with tempfile.TemporaryFile() as trace:
        recover=(pack(dict(op='recover',provider='openai'))+'\n').encode()
        record=marker.read_bytes();marker.write_bytes(record[:-1]+b'?')
        assert json.loads(sp.check_output(args,cwd=work,env=env,input=recover,timeout=5))==dict(result='review_required')
        assert stamp(file)==before;marker.write_bytes(record)
        other=dict(type='api_key',key='synthetic-other');file.write_text(pack(dict(openai=other)))
        modified=stamp(file)
        assert json.loads(sp.check_output(args,cwd=work,env=env,input=recover,timeout=5))==dict(result='review_required')
        assert stamp(file)==modified and marker.read_bytes()==record
        file.write_text(pack(dict(openai=old,google=other)))
        p=sp.run(args,cwd=work,env=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno())),input=cmd+recover+recover,
                 pass_fds=(trace.fileno(),),capture_output=True,timeout=6,check=True)
        trace.seek(0);assert not trace.read() and not p.stderr and b'synthetic' not in p.stdout
        blocked,saved,repeated=map(json.loads,p.stdout.splitlines());assert blocked==dict(result='review_required')
        assert saved['result']=='synchronized' and saved['storage']=='committed'
        assert repeated==dict(saved,storage='unchanged'),repeated
        assert json.loads(file.read_bytes())==dict(openai=new,google=other) and marker.read_bytes()==b''
    check_exchange_evidence(args,env,work,file,marker,old,new,record)
    # A valid response may keep the refresh token while changing access and expiry.
    # An old empty lock must not authorize a repeat of that already deferred exchange.
    kept=dict(old,refresh=new['refresh']);file.write_text(pack(dict(openai=kept)))
    a,b=socket.socketpair();lock=os.open(root,os.O_RDONLY)
    with a,b,tempfile.TemporaryFile() as trace,start(b,'ROTATE',trace) as p:
        a.settimeout(4)
        try:
            def request(data):
                p.stdin.write(data);p.stdin.flush();assert select.select([p.stdout],[],[],6)[0]
                return json.loads(p.stdout.readline())
            assert a.recv(1)==b'!';fcntl.flock(lock,fcntl.LOCK_EX);a.close()
            assert select.select([p.stdout],[],[],6)[0] and json.loads(p.stdout.readline())==dict(result='deferred')
            fcntl.flock(lock,fcntl.LOCK_UN);held=marker.read_bytes();marker.write_bytes(b'')
            assert request(recover)==dict(result='review_required')
            assert request((pack(dict(op='refresh',provider='openai'))+'\n').encode())==dict(failure='RotationNeedsReview')
            assert request(cmd)==dict(result='review_required')
            marker.write_bytes(held[:-1]+b'?');assert request(recover)==dict(result='review_required')
            check_saved_history(args,env,work,file,marker,kept,new,held)
            saved=request(recover);assert saved.get('storage')=='committed',saved
            assert json.loads(file.read_bytes())==dict(openai=new) and request(cmd)['storage']=='unchanged'
            scan=(pack(dict(op='refresh',provider='openai'))+'\n').encode()
            # Simulate a subsequent successful rotation by a second host, with the same refresh token.
            file.write_text(pack(dict(openai=dict(new,access='third',expires=3000))))
            assert request(scan)['view']['configured']
            file.write_text(pack(dict(openai=kept)))
            assert request(scan)==dict(failure='RotationNeedsReview')
            p.stdin.close();assert p.wait(4)==0 and not p.stderr.read()
        finally:
            os.close(lock)
            if p.poll() is None:p.kill()
    # A failed final fsync after a complete transfer is not a second unknown exchange.
    file.write_text(pack(dict(openai=kept)));a,b=socket.socketpair();lock=os.open(root,os.O_RDONLY)
    cfg=dict(env,RHO_TEST_ROTATE_FD=str(b.fileno()),RHO_TEST_DEFERRED_SYNC_FAIL='1')
    with a,b,sp.Popen(args,env=cfg,cwd=work,pass_fds=(b.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
        a.settimeout(4);b.close()
        try:
            p.stdin.write(cmd);p.stdin.flush();assert a.recv(1)==b'!';fcntl.flock(lock,fcntl.LOCK_EX);a.close()
            assert select.select([p.stdout],[],[],6)[0] and json.loads(p.stdout.readline())==dict(result='rotation_unsaved')
            assert marker.stat().st_size>1
            fcntl.flock(lock,fcntl.LOCK_UN);out,err=p.communicate(recover,timeout=6)
            assert not err and json.loads(out)['storage']=='committed' and json.loads(file.read_bytes())==dict(openai=new)
        finally:
            os.close(lock)
            if p.poll() is None:p.kill()
    # The output of a stale deferred record may itself have since been spent. Test both
    # the apply and the already-installed shortcut with the same live owner.
    file.write_text(pack(dict(openai=dict(new,expires=0))))
    with sp.Popen(args,cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE,preexec_fn=short_auth_write) as p:
        try:
            def exchange(data):
                p.stdin.write(data);p.stdin.flush();assert select.select([p.stdout],[],[],4)[0]
                return json.loads(p.stdout.readline())
            assert exchange(cmd)==dict(result='rotation_unsaved')
            for restored in (old,new):
                file.write_text(pack(dict(openai=restored)));marker.write_bytes(record);prior=stamp(file)
                result=exchange(recover);assert result==dict(result='review_required'),result
                assert marker.read_bytes()==record and stamp(file)==prior
            p.stdin.close();assert p.wait(4)==0 and not p.stderr.read()
        finally:
            if p.poll() is None:p.kill()
    marker.write_bytes(b'')
    # Restoring a missing marker must not expose an empty inode on cancellation.
    for action in ('login','logout'):
        before=reset();a,b=socket.socketpair();cfg=dict(env,RHO_TEST_STORE_SYNC_FD=str(b.fileno()))
        with a,b,sp.Popen(args,cwd=work,env=cfg,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE,pass_fds=(b.fileno(),),preexec_fn=short_auth_write) as p:
            b.close();a.settimeout(4)
            try:
                p.stdin.write(cmd);p.stdin.flush();assert select.select([p.stdout],[],[],5)[0]
                assert json.loads(p.stdout.readline())==dict(result='rotation_unsaved');marker.unlink()
                p.stdin.write((pack(dict(op=action,provider='openai'))+'\n').encode());p.stdin.flush()
                assert a.recv(1)==b'!' and not marker.exists()
                staged,=root.glob('.rho-*/data');assert staged.read_bytes()==b'\x01'
                p.terminate();a.close();out,err=p.communicate(timeout=6)
                assert p.returncode==143 and not err and json.loads(out)==dict(result='not_committed')
                assert stamp(file)==before and not marker.exists() and not list(root.glob('.rho-*'))
            finally:
                if p.poll() is None:p.kill()
    # A non-cooperating replacement during the exchange must win over the late response.
    reset();a,b=socket.socketpair()
    with a,b,tempfile.TemporaryFile() as trace,start(b,'ROTATE',trace) as p:
        a.settimeout(4)
        try:
            assert a.recv(1)==b'!'
            fresh=root/'next';fresh.write_text(pack(dict(openai=dict(type='api_key',key='test-only'))));fresh.chmod(0o600);fresh.replace(file)
            prior=stamp(file);a.close();out,err=p.communicate(timeout=6)
            assert not err and json.loads(out)==dict(result='rotation_unsaved') and stamp(file)==prior
        finally:
            if p.poll() is None:p.kill()
    recovery=(pack(dict(op='logout',provider='openai'))+'\n').encode()
    assert json.loads(sp.check_output(args,cwd=work,env=env,input=recovery,timeout=5))['storage']=='committed'
    before=reset();p=sp.run(args,cwd=work,env=env,input=cmd,capture_output=True,timeout=6,preexec_fn=short_auth_write,check=True)
    assert not p.stderr and json.loads(p.stdout)==dict(result='rotation_unsaved') and stamp(file)==before
    intent=marker.read_bytes();assert len(intent)==112
    with sp.Popen(args,cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as peer:
        try:
            file.write_bytes(b'{');peer.stdin.write((pack(dict(op='recover',provider='openai'))+'\n').encode());peer.stdin.flush()
            assert select.select([peer.stdout],[],[],4)[0] and json.loads(peer.stdout.readline())==dict(result='not_committed')
            reset();marker.write_bytes(b'')
            out,err=peer.communicate((pack(dict(op='refresh',provider='openai'))+'\n').encode(),timeout=5)
            assert not err and json.loads(out)==dict(failure='RotationNeedsReview')
        finally:
            if peer.poll() is None:peer.kill()
    marker.write_bytes(intent);before=stamp(file)
    with tempfile.TemporaryFile() as trace:
        p=sp.run(args,cwd=work,env=dict(env,RHO_TEST_ROTATE_FD=str(trace.fileno())),input=cmd,
                 pass_fds=(trace.fileno(),),capture_output=True,timeout=5,check=True)
        trace.seek(0);assert not trace.read() and stamp(file)==before and json.loads(p.stdout)==dict(result='review_required')
    refresh=(pack(dict(op='refresh',provider='openai'))+'\n').encode()
    with sp.Popen(args,cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
        try:
            def ask(data):
                p.stdin.write(data);p.stdin.flush();assert select.select([p.stdout],[],[],4)[0]
                return json.loads(p.stdout.readline())
            assert ask(cmd)==dict(result='review_required')
            assert ask(refresh)==dict(failure='RotationNeedsReview')
            held=root/'held';marker.rename(held)
            try:assert ask(refresh)==dict(failure='RotationNeedsReview') and not marker.exists()
            finally:held.rename(marker)
            # Process B confirms recovery. Process A can explicitly rescan without another mutation.
            assert json.loads(sp.check_output(args,cwd=work,env=env,input=recovery,timeout=5))['storage']=='committed'
            assert ask(refresh)==dict(view=dict(configured=False,available_models=0))
            # Rolling the old credential back in after the other process logged out isn't a new login.
            reset();assert ask(cmd)==dict(result='review_required')
            file.write_text(pack(dict(openai=dict(old,refresh='synthetic-fresh'))))
            assert ask(refresh)['view']['configured'] and ask(cmd)['storage']=='committed'
            p.stdin.close();assert p.wait(4)==0 and not p.stderr.read()
        finally:
            if p.poll() is None:p.kill()
    reset();deny_cleanup=['/usr/bin/sandbox-exec','-p','(version 1)(allow default)(deny file-write-unlink (regex #"/[.]rho-[a-f0-9]+$"))']
    p=sp.run([*deny_cleanup,*args],cwd=work,env=env,input=cmd+refresh,capture_output=True,timeout=6)
    assert p.returncode==0 and not p.stderr and json.loads(file.read_bytes())==dict(openai=new)
    assert marker.read_bytes()==b''
    failed,checked=map(json.loads,p.stdout.splitlines())
    assert failed==dict(result='unsynchronized',storage='committed',cleanup_required=True) and checked['view']['configured']
    leftover,=root.glob('.rho-*');leftover.rmdir()
    before=reset()
    deny=['/usr/bin/sandbox-exec','-D','DEST='+str(file),'-p',
          '(version 1)(allow default)(deny file-write-unlink (literal (param "DEST")) (regex #"/[.]rho-[a-f0-9]+/data$"))']
    out=sp.check_output([*deny,*args],cwd=work,env=env,input=cmd,timeout=6)
    assert json.loads(out)==dict(result='rotation_unsaved',cleanup_required=True) and stamp(file)==before
    stage,=root.glob('.rho-*/data');assert json.loads(stage.read_bytes())==dict(openai=new)
    # A terminal signal is not an EOF that authorizes delivery of an incomplete frame.
    for tail in (b'', b'{"op":'):
        with sp.Popen(args,cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as p:
            try:
                p.stdin.write((pack(command('a'))+'\n').encode()+tail);p.stdin.flush()
                assert select.select([p.stdout],[],[],4)[0] and json.loads(p.stdout.readline())==dict(generation=0)
                p.terminate();assert p.wait(5)==143 and not p.stdout.read() and not p.stderr.read()
            finally:
                if p.poll() is None:p.kill()
    print('Credential rotation: TERM at lock/exchange/sync/idle, independent providers, single exchange, deferred recovery and cleanup passed')


def main(app,pi=None):
    app=Path(app).resolve()
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'project';work.mkdir(mode=0o700);state=home/'agent';path=state/'models-store.json'
        args=[app,state];env=isolated(home)
        def run(ops,**kw):
            p=sp.run(args,cwd=work,env=env,input=''.join(pack(o)+'\n' for o in ops).encode(),capture_output=True,timeout=10,check=True,**kw)
            assert not p.stderr,p.stderr[:240]
            return [json.loads(line) for line in p.stdout.splitlines()]
        if pi:return compare(pi,run,home)
        check_auth_alias(app,home,work)
        check_rotation(app,home,work)
        assert run([command('a'),dict(op='delete',provider='a')])==[dict(generation=0)]*2
        assert not state.exists()
        no_home(app,work,state)
        one=entry('a',1)
        assert run([command('a',one),command('a'),command('b')])==[dict(generation=0),dict(generation=1,value=one),dict(generation=1)]
        assert state.stat().st_mode&0o777==0o700 and path.stat().st_mode&0o777==0o600
        before=stamp(path)
        revalidate(app,home,work,state)
        no_home(app,work,state)
        assert run([command('a',one)])==[dict(generation=0)]
        assert stamp(path)==before
        assert run([command('b',entry('b',2))],preexec_fn=short_write)==[dict(failure='WriteFailed')]
        assert stamp(path)==before and list(state.iterdir())==[path]
        # Both peers prime their cache on the same old revision, then compete for the directory lock.
        def spawn():return sp.Popen(args,cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE)
        def send(p,op):p.stdin.write((pack(op)+'\n').encode());p.stdin.flush()
        def receive(p):
            assert select.select([p.stdout],[],[],4)[0]
            return json.loads(p.stdout.readline())
        with spawn() as p,spawn() as q:
            lock=os.open(state,os.O_RDONLY)
            try:
                for peer in (p,q):
                    send(peer,command('a'));assert receive(peer)==dict(generation=1,value=one)
                fcntl.flock(lock,fcntl.LOCK_EX)
                send(p,command('b',entry('b',2)));send(q,command('c',entry('c',3)))
                assert not select.select([p.stdout,q.stdout],[],[],.03)[0]
                fcntl.flock(lock,fcntl.LOCK_UN)
                for peer in (p,q):assert receive(peer)==dict(generation=1)
                for peer in (p,q):
                    for i,k in enumerate('abc',1):
                        send(peer,command(k));assert receive(peer)==dict(generation=2,value=entry(k,i))
                    peer.stdin.close();assert peer.wait(4)==0 and not peer.stderr.read()
            finally:
                os.close(lock)
                for peer in (p,q):
                    if peer.poll() is None:peer.kill()
        assert json.loads(path.read_bytes())=={k:entry(k,i) for i,k in enumerate('abc',1)}
        # Decoded provider keys, original ordering and opaque entry bytes survive unrelated edits.
        untouched=b'{\r\n"future":9007199254740993.0,"raw":23e-1\n}'
        path.write_bytes(b'{"future":'+untouched+b',"\\u0061":{"models":[]}}')
        assert run([command('a')])==[dict(generation=1,value=dict(models=[]))]
        assert run([command('a',one),command('b',entry('b',2)),dict(op='delete',provider='a')])==[dict(generation=0)]*3
        assert path.read_bytes().startswith(b'{"future":'+untouched+b',"b":')
        assert list(json.loads(path.read_bytes()))==['future','b']
        path.write_bytes(b'{"a":{},"\\u0061":{}}');prior=stamp(path)
        assert run([command('b'),command('a',one)])==[dict(failure='DuplicateField')]*2
        assert stamp(path)==prior
        path.chmod(0o644);before=stamp(path)
        assert run([command('a'),command('d',entry('d',4))])==[dict(failure='UnsafeStateFile')]*2
        assert stamp(path)==before
        path.chmod(0o600);saved=state/'saved';path.rename(saved);before=stamp(saved)
        path.symlink_to(saved)
        assert run([command('a'),dict(op='delete',provider='a')])==[dict(failure='InvalidStateFile'),dict(failure='NotRegularFile')]
        assert stamp(saved)==before and path.is_symlink()
        path.unlink();os.link(saved,path)
        assert run([command('a'),command('d',entry('d',4))])==[dict(failure='InvalidStateFile'),dict(failure='MultipleHardLinks')]
        assert path.read_bytes()==before[-1]
    print('Model store: private roots, cold miss, independent writers, revision changes, links and short write passed')


if __name__=='__main__':main(*sys.argv[1:])
