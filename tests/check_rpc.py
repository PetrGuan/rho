"""Reconcile the pinned Pi RPC surface and Rho's dispatch table with the public matrix."""
from pathlib import Path
import re
import subprocess
import sys

from contract import PI_SHA

ROOT=Path(__file__).resolve().parents[1]

def matrix():
    rows=re.findall(r'^\| `([a-z_]+)` \| (是|部分|否) \|', (ROOT/'docs/rpc.md').read_text(),re.M)
    assert len(rows)==len(dict(rows))==33
    return dict(rows)


def check(root):
    git=['git','-C',root]
    assert subprocess.check_output([*git,'rev-parse','HEAD'],text=True).strip()==PI_SHA
    def source(name):
        path='packages/coding-agent/src/modes/rpc/rpc-'+name+'.ts'
        return subprocess.check_output([*git,'show',PI_SHA+':'+path],text=True)
    types=source('types').split('export type RpcCommand =',1)[1].split(';\n\n//',1)[0]
    commands=set(re.findall('type: "([a-z_]+)"',types))
    dispatch=set(re.findall('case "([a-z_]+)":',source('mode').split('const handleCommand =',1)[1]))
    client=set(re.findall(r'this.send\(\{ type: "([a-z_]+)"',source('client')))
    status=matrix()
    assert commands==dispatch==client==set(status),(commands^dispatch,commands^client,commands^set(status))
    code=(ROOT/'src/rpc.zig').read_text().split('const Kind = enum {',1)[1].split('}',1)[0]
    implemented=set(re.findall('[a-z_]+',code))
    assert implemented-commands=={'rho_navigate_tree'}
    implemented &= commands
    assert implemented=={k for k,v in status.items() if v!='否'}
    print(PI_SHA,len(commands),'Pi commands,',len(implemented),'supported or partial,',len(commands-implemented),'explicitly unsupported')


if __name__=='__main__':
    check(Path(sys.argv[1]).resolve())
