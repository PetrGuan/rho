"""Offline release gate. Only execute binaries built here; never install into a user's PATH."""
import io
import json
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from bench import VERSION,output
from compare_modes import inspect
from contract import PI_SHA,CASES,Server,isolated,sha256
from terminal_cases import READY,terminal

ROOT=Path(__file__).resolve().parents[1]
NOTICES=('LICENSE','THIRD_PARTY_NOTICES')
ZIG_LICENSE_SHA256='5c537d6853e005298a285d508cff9ac7192cea23576c840d485b2b586a7ff177'


def clean(commit):
    assert output('git','rev-parse','HEAD')==commit
    sp.run(['git','diff','--quiet',commit,'--','src','build.zig','scripts','tests','.zigversion',*NOTICES],check=True,timeout=15)
    assert not output('git','ls-files','--others','--exclude-standard','--','scripts','tests')


def source(pi):
    assert output('git','-C',pi,'rev-parse','HEAD')==PI_SHA
    def upstream(path):return sp.check_output(['git','-C',pi,'show',PI_SHA+':'+path],timeout=10)
    checks={
        'packages/schema/THIRD_PARTY_NOTICES/typebox-LICENSE':b'Copyright (c) 2017-2026 Haydn Paterson',
        'packages/mcp/THIRD_PARTY_NOTICES/modelcontextprotocol-typescript-sdk.txt':b'Copyright (c) 2024 Anthropic, PBC',
        'packages/coding-agent/src/core/export-html/vendor/marked.min.js':b'marked v18.0.11',
        'packages/coding-agent/src/core/export-html/vendor/marked-cjk-friendly.min.js':b'marked-cjk-friendly v0.1.2',
        'packages/coding-agent/src/core/export-html/vendor/highlight.min.js':b'Highlight.js v11.9.0 (git: f47103d4f1)',
    }
    for path,marker in checks.items():
        header=upstream(path)[:600];assert marker in header,path
        assert (b'BSD-3-Clause' if 'highlight.min' in path else b'MIT') in header,path
    vendor='packages/coding-agent/src/core/export-html/vendor/'
    marked=upstream(vendor+'marked.min.js')[:600]
    assert b'2018-2026, MarkedJS' in marked and b'2011-2018, Christopher Jeffrey' in marked
    assert b'2024 Tatsunori Uchino' in upstream(vendor+'marked-cjk-friendly.min.js')[:600]
    commit=output('git','rev-parse','HEAD')
    clean(commit)
    with tarfile.open(fileobj=io.BytesIO(sp.check_output(['git','archive',commit],timeout=20))) as archive:
        names=set(archive.getnames())
        assert {'src/main.zig','build.zig','scripts/package.py','.zigversion',*NOTICES}<=names
        assert not any('node_modules' in Path(n).parts or Path(n).name in {Path(p).name for p in checks} for n in names)
        texts={n:archive.extractfile(n).read() for n in NOTICES}
    assert texts['LICENSE']==upstream('LICENSE')
    notices=texts['THIRD_PARTY_NOTICES'];assert PI_SHA.encode() in notices
    oklab=upstream('packages/tui/src/oklab.ts').split(b'*/',1)[0]
    copyright='Copyright (c) 2021 Björn Ottosson'.encode()
    assert copyright in oklab and copyright in notices
    permission=oklab[oklab.index(b'Permission is hereby granted'):].replace(b'\n *',b' ')
    assert b' '.join(permission.split()) in b' '.join(notices.split())
    assert sha256(notices[notices.index(b'The MIT License (Expat)'):])==ZIG_LICENSE_SHA256
    return commit,texts


def run_cli(app,wd,env,*args,data=b'',status=0):
    p=sp.run([app,*args],cwd=wd,env=env,input=data,capture_output=True,timeout=6)
    assert p.returncode==status and (not p.stderr if status==0 else not p.stdout),(args,p.returncode,p.stderr[:256])
    return p.stdout if status==0 else p.stderr


def smoke(root,wd,env,headless):
    app=root/'bin/rho'
    assert run_cli(app,wd,{},'--version')==VERSION
    assert b'native coding agent' in run_cli(app,wd,env,'--help')
    assert not run_cli(app,wd,env,'--list-sessions')
    state=json.loads(run_cli(app,wd,env,'--mode','rpc','--no-session',data=b'{"type":"get_state"}\n'))
    assert state['success'] and state['data']['messageCount']==0 and 'sessionFile' not in state['data']
    case=unittest.TestCase();case.wd=wd;case.env=env;case.app=app
    if headless:
        with terminal(case,'--no-session',status=1,error=b'headless build'):pass
    else:
        with terminal(case,'--no-session') as screen:
            screen.until(READY);assert 'ρ Rho'.encode() in screen.data;screen.send(b'\x04')
    assert not list(wd.iterdir())
    (wd/'example.txt').write_text('sample-123\n')
    with Server(CASES['read']) as peer:
        args=['--no-session','--base-url',peer.url,'--model','mock','-p','inspect']
        assert b'trusted fd' in run_cli(app,wd,env,'--tools','+find',*args,status=1)
        assert b'trusted rg' in run_cli(app,wd,env,'--tools','+grep',*args,status=1)
        assert not peer.requests
        assert run_cli(app,wd,env,*args)=='done:月\n'.encode()
        assert len(peer.requests)==2 and peer.requests[-1]['messages'][-1]['content']=='sample-123\n'
    assert list(wd.iterdir())==[wd/'example.txt'] and not list(Path(env['HOME']).iterdir())


def replaced_before_recheck(name,app,destination):
    package=runpy.run_path('scripts/package.py')['package']
    original=os.lstat;checks=[]
    other=destination.with_suffix('.replacement');data=destination.read_bytes();other.write_bytes(data)
    expected=other.stat()
    def swap(path,*args,**kwargs):
        if path==destination:
            checks.append(path)
            if len(checks)==2:os.replace(other,destination)
        return original(path,*args,**kwargs)
    with patch.object(os,'lstat',swap),unittest.TestCase().assertRaises(FileExistsError):
        package(name,app,*NOTICES,destination)
    assert len(checks)==2 and os.path.samestat(expected,destination.stat()) and destination.read_bytes()==data


def profile(tmp,texts,headless):
    label='headless' if headless else 'standard';prefix=tmp/(label+' prefix');wd=tmp/'outside repo';wd.mkdir()
    home=tmp/'home';home.mkdir();env=dict(isolated(home),PATH='')
    name='rho-'+VERSION.decode().split()[1]+'-macos-arm64'+('-headless' if headless else '')
    sp.run(['zig','build','install','dist','-Doptimize=ReleaseSmall','-Dheadless='+str(headless).lower(),'-p',prefix],check=True,timeout=110)
    app=prefix/'bin/rho';archive=prefix/'dist'/(name+'.tar.gz')
    expected={'bin/rho':app.read_bytes(),**{'share/doc/rho/'+k:v for k,v in texts.items()}}
    paths=list(prefix.rglob('*'));assert not any(p.is_symlink() for p in paths)
    assert {str(p.relative_to(prefix)) for p in paths if not p.is_dir()}=={*expected,'dist/'+archive.name}
    assert all((prefix/k).read_bytes()==v for k,v in expected.items())
    with tarfile.open(archive,'r:gz') as package:
        assert package.getnames()==[name+'/'+k for k in expected]
        for entry,(key,data) in zip(package,expected.items()):
            assert entry.isfile() and not entry.pax_headers and entry.mode==(0o755 if key=='bin/rho' else 0o644)
            assert entry.uid==entry.gid==entry.mtime==0 and not (entry.uname or entry.gname)
            assert package.extractfile(entry).read()==data
    # Repack independently, not a Zig cache hit. Check the host's actual extraction too.
    second=tmp/'again.tar.gz'
    args=['-I','-S','-B','scripts/package.py',name,app,*NOTICES,second]
    limit=('import os,resource,signal,sys;signal.signal(signal.SIGXFSZ,signal.SIG_IGN);'
           'resource.setrlimit(resource.RLIMIT_FSIZE,(64,64));os.execv(sys.executable,[sys.executable,*sys.argv[1:]])')
    old=set(tmp.iterdir())
    failed=sp.run([sys.executable,'-I','-S','-c',limit,*args],capture_output=True,timeout=15)
    assert failed.returncode and b'OSError' in failed.stderr and set(tmp.iterdir())==old
    sp.run([sys.executable,*args],check=True,timeout=15)
    assert second.read_bytes()==archive.read_bytes()
    inode=second.stat().st_ino
    sp.run([sys.executable,*args],check=True,timeout=15)
    assert second.stat().st_ino==inode and second.read_bytes()==archive.read_bytes()
    replaced_before_recheck(name,app,second)
    for collision in ('different','partial','alias','hardlink','pipe'):
        second.unlink()
        if collision=='alias':second.symlink_to(archive)
        elif collision=='hardlink':os.link(archive,second)
        elif collision=='pipe':os.mkfifo(second)
        else:
            data=archive.read_bytes();original=data[:64] if collision=='partial' else data[:-1]+bytes([data[-1]^1])
            second.write_bytes(original)
        before=second.lstat()
        exists=sp.run([sys.executable,*args],capture_output=True,timeout=15)
        assert exists.returncode and b'FileExistsError' in exists.stderr,collision
        after=second.lstat()
        assert os.path.samestat(before,after) and before.st_ctime_ns==after.st_ctime_ns and set(tmp.iterdir())==old|{second}
        if collision=='alias':assert second.is_symlink() and second.read_bytes()==archive.read_bytes()
        if collision=='hardlink':assert second.samefile(archive)
        if collision in ('different','partial'):assert second.read_bytes()==original
    sp.run(['/usr/bin/tar','-xzf',archive],cwd=tmp,env=env,check=True,timeout=10)
    root=tmp/name;exe=root/'bin/rho';assert os.access(exe,os.X_OK)
    assert not any(p.is_symlink() for p in root.rglob('*'))
    assert {str(p.relative_to(root)):p.read_bytes() for p in root.rglob('*') if p.is_file()}==expected
    assert output('lipo','-archs',exe)=='arm64'
    sp.run(['codesign','--verify','--strict',exe],check=True,timeout=12)
    assert 'Signature=adhoc' in output('codesign','-dv',exe,stderr=sp.STDOUT)
    info=inspect(exe,headless)
    build=re.search(r'LC_BUILD_VERSION.*?minos\s+([.\d]+).*?sdk\s+([.\d]+)',output('otool','-l',exe),re.S)
    assert build
    for marker in (b'RHO_TEST_',b'/proc/self/environ',b'.pi-native-quarantine',b'quickjs.wasm',b'marked-cjk-friendly',b'Highlight.js v11.9.0'):
        assert marker not in expected['bin/rho'],marker
    paths=[root,*root.rglob('*')]
    try:
        for p in paths:p.chmod(0o555 if p.is_dir() or p==exe else 0o444)
        smoke(root,wd,env,headless)
        assert {str(p.relative_to(root)):p.read_bytes() for p in root.rglob('*') if p.is_file()}==expected
    finally:
        for p in paths:
            if p.is_dir():p.chmod(0o700)
    return dict(**info,archive=archive.name,archive_bytes=archive.stat().st_size,archive_sha256=sha256(archive.read_bytes()),
                install_bytes=sum(map(len,expected.values())),minos=build[1],sdk=build[2],arch='arm64',signature='adhoc')


def main(pi):
    assert Path.cwd().resolve()==ROOT and output('uname','-s')=='Darwin' and output('uname','-m')=='arm64'
    zig=output('zig','version');assert zig==Path('.zigversion').read_text().strip()
    commit,texts=source(Path(pi).resolve());profiles={}
    with tempfile.TemporaryDirectory() as tmp:
        base=Path(tmp).resolve()
        for invalid in [[],['-Doptimize=ReleaseSmall','-Dtarget=x86_64-macos']]:
            p=sp.run(['zig','build','dist','-p',base/'invalid',*invalid],capture_output=True,timeout=45)
            assert p.returncode!=0 and b'dist requires native macOS arm64' in p.stderr
            assert not list((base/'invalid').glob('dist/*'))
        for mode in ('standard','headless'):
            work=base/mode;work.mkdir();profiles[mode]=profile(work,texts,mode=='headless')
    clean(commit)
    print(json.dumps(dict(commit=commit,pi=PI_SHA,zig=zig,os=output('sw_vers','-productVersion'),mode='ReleaseSmall',
          notices={n:dict(bytes=len(v),sha256=sha256(v)) for n,v in texts.items()},profiles=profiles),indent=2))


if __name__=='__main__':main(*sys.argv[1:])
