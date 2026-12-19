"""Warm first-frame and standard/headless RPC readiness measurements on macOS."""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import struct
import subprocess as sp
import sys
import tempfile
import termios
import time

from bench import close_rpc,output,spawn_rpc,summary
from contract import isolated,sha256
from terminal_cases import READY,ENTER


def frame(app, work):
    start=time.perf_counter_ns()
    master,slave=pty.openpty()
    try:
        fcntl.ioctl(slave,termios.TIOCSWINSZ,struct.pack('HHHH',24,80,0,0))
        saved=termios.tcgetattr(slave)
        with sp.Popen([app,'--no-session'],cwd=work,env=dict(isolated(work),TERM='xterm-256color'),
                      stdin=slave,stdout=slave,stderr=sp.PIPE) as proc:
            try:
                buf=bytearray()
                while READY not in buf:
                    assert select.select([master],[],[],5)[0] and len(buf)<16384
                    buf.extend(os.read(master,8192))
                end=time.perf_counter_ns()
                assert ENTER in buf and not termios.tcgetattr(slave)[3]&termios.ICANON
                os.write(master,b'\x04')
                assert proc.wait(4)==0 and proc.stderr.read()==b'' and termios.tcgetattr(slave)==saved
                return end-start
            finally:
                if proc.poll() is None: proc.kill()
    finally:
        os.close(master);os.close(slave)


def main(small,headless):
    assert not sp.check_output(['git','diff','HEAD','--','src','tests','build.zig','.zigversion'])
    apps={'standard':Path(small).resolve(),'headless':Path(headless).resolve()}
    result=dict(commit=output('git','rev-parse','HEAD'),zig=output('zig','version'),cpu=output('sysctl','-n','machdep.cpu.brand_string'),
                os=output('sw_vers','-productVersion'),mode='ReleaseSmall',warmup=5,iterations=50,profiles={})
    samples={name:[] for name in apps}
    frames=[]
    for name,app in apps.items():
        b=app.read_bytes()
        assert (ENTER in b)==(name=='standard')
        result['profiles'][name]=dict(signed_bytes=len(b),sha256=sha256(b),dylibs=output('otool','-L',app).splitlines()[1:])
    with tempfile.TemporaryDirectory() as d:
        work=Path(d).resolve()
        for i in range(55):
            for name in list(apps)[::1 if i%2==0 else -1]:
                start=time.perf_counter_ns()
                proc,end=spawn_rpc(apps[name],work)
                close_rpc(proc)
                if i>=5: samples[name].append(end-start)
            elapsed=frame(apps['standard'],work)
            if i>=5: frames.append(elapsed)
    for name in apps: result['profiles'][name]['get_state']=summary(samples[name])
    result['profiles']['standard']['openpty_to_ready']=summary(frames)
    print(json.dumps(result,indent=2))

if __name__=='__main__':
    main(*sys.argv[1:])
