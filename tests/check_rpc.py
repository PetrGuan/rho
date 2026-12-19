"""Reconcile the pinned Pi RPC surface and Rho's dispatch table with the public matrix."""
from pathlib import Path
import json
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
    definitions=source('types')
    types=definitions.split('export type RpcCommand =',1)[1].split(';\n\n//',1)[0]
    fields={name:re.findall(r';\s*(\w+\??)\s*:',rest) for name,rest in re.findall(r'\{ id\?: string; type: "([a-z_]+)"([^}]*)\}',types)}
    commands=set(re.findall('type: "([a-z_]+)"',types))
    responses=definitions.split('export type RpcResponse =',1)[1].split('// Error response',1)[0]
    success=set(re.findall(r'command: "([a-z_]+)";\s*success: true',responses))
    assert success==commands==set(fields)
    docs=(ROOT/'docs/rpc.md').read_text()
    table=dict(re.findall(r'^\| `([a-z_]+)` \| (?:是|部分|否) \| ([^|]+) \|',docs,re.M))
    samples=json.loads((ROOT/'docs/rpc-examples.json').read_text())
    assert samples['pi']==PI_SHA and set(samples['commands'])==commands
    for name,expected in fields.items():
        extra=['position?'] if name=='fork' else []
        assert re.findall(r'\w+\??',table[name])==expected+extra,(name,expected,table[name])
        request=samples['commands'][name]['stdin']
        actual=set(request)-{'id','type'}
        assert request['type']==name and {k for k in expected if not k.endswith('?')}<=actual<={k.rstrip('?') for k in expected},request
    dispatch=set(re.findall('case "([a-z_]+)":',source('mode').split('const handleCommand =',1)[1]))
    client=set(re.findall(r'this.send\(\{ type: "([a-z_]+)"',source('client')))
    status=matrix()
    assert commands==dispatch==client==set(status),(commands^dispatch,commands^client,commands^set(status))
    code=(ROOT/'src/rpc.zig').read_text().split('const Kind = enum {',1)[1].split('}',1)[0]
    implemented=set(re.findall('[a-z_]+',code))
    assert implemented-commands=={'rho_navigate_tree','rho_reload','rho_export_jsonl'}
    implemented &= commands
    assert implemented=={k for k,v in status.items() if v!='否'}
    print(PI_SHA,len(commands),'Pi commands,',len(implemented),'supported or partial,',len(commands-implemented),'explicitly unsupported')


if __name__=='__main__':
    check(Path(sys.argv[1]).resolve())
