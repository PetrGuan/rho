"""Exercise the actual JSONL queue against pinned Pi's tokenizer, substitutions and Markdown loader."""
import json
from pathlib import Path
import random
import shutil
import subprocess as sp
import sys
import tempfile
from contract import PI_SHA,Server,isolated,pack,stream
from instruction_cases import put
from rpc_cases import Client
from resource_cases import skill


REFERENCE=r'''
import {readFileSync} from 'node:fs';
import {loadPromptTemplates,expandPromptTemplate} from './packages/coding-agent/src/core/prompt-templates.ts';
import {loadSkills} from './packages/coding-agent/src/core/skills.ts';
import {stripFrontmatter} from './packages/coding-agent/src/utils/frontmatter.ts';
const {cwd,agentDir,inputs}=JSON.parse(readFileSync(0,'utf8'));
const opts={cwd,agentDir,includeDefaults:true,skillPaths:[],promptPaths:[]};
const {templates}=loadPromptTemplates(opts);
const {skills}=loadSkills(opts);
const commands=[...templates.map(t=>({name:t.name,source:'prompt',description:t.description,sourceInfo:t.sourceInfo})),
  ...skills.map(s=>({name:'skill:'+s.name,source:'skill',description:s.description,sourceInfo:s.sourceInfo}))];
const expanded=inputs.map(text=>expandPromptTemplate(text,templates));
const bodies=skills.map(s=>({name:s.name,body:stripFrontmatter(readFileSync(s.filePath,'utf8')).trim()}));
console.log(JSON.stringify({expanded,commands,bodies}));
'''


def main(pi,app):
    pi=Path(pi).resolve();app=Path(app).resolve()
    assert sp.check_output(['git','rev-parse','HEAD'],cwd=pi,text=True).strip()==PI_SHA
    sp.run(['git','diff','--exit-code','HEAD','--','packages/coding-agent/src'],cwd=pi,check=True)
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();work=home/'work';work.mkdir(mode=0o700);env=isolated(home)
        agent=home/'.rho/agent';agent.mkdir(mode=0o700,parents=True)
        bodies=['a$1|$2|$03|$000|$100|$@|$ARGUMENTS','<$@> $ARGUMENTSX $@x $1.5 $1$2',
                '${1:-left} ${2:-$1 $@} ${ARGUMENTS:-none} ${@:-empty}',
                'x${@:0:1}|${@:1:0}|${@:2}|${@:3:2}|${@:100:100}',
                'x${1:-incomplete $@ ${@:-$2}',r'x\$1 $$${1} ${@:} $arg $ARGUMENTS $@ $$',
                '🌙${2:-${1:-never}}月${@:2:0}${@:0}a',
                'x${@:9999999999999999999999999} $99999999999999999999 ${@:2:99999999999999999}']
        for n,body in enumerate(bodies):put(agent/'prompts'/f'case{n}.md',f'\ufeff---\r\ndescription: test {n}\r\n---\r\n{body}\r\n')
        put(agent/'prompts/intro.md','First line\r\nAnother')
        skill(agent/'skills'/'first','hello\n$1');skill(agent/'skills'/'second','do not substitute $@',manual=True)
        put(agent/'skills'/'third'/'SKILL.md',"---\nname: 'third'\ndescription: >-\n  One line\n  and two\n---\nbody\n")
        words=['plain',"can't",'""',"''",'\t', '"with spaces"','a"b"','"one\ntwo"','"x\ty"',"'no end",'"unmatched',"'it\\'s'",'"say \\"hi\\""',
               '"prefix"suffix','/skill:first','$1','$@','$ARGUMENTS','${2:-default}', '月🌙','\u3000','\u00a0','\ufeff','\n','\\','"','\'']
        rng=random.Random(107)
        arguments=['','a b c','"a b" "" tail',"'not closed here",'\n"x y"\tA','a\tb\r\nc',*words]
        for _ in range(160):arguments.append(''.join(rng.choice(words)+rng.choice(['',' ','  ','\t','\n']) for _ in range(rng.randrange(1,10))))
        inputs=[f'/case{i}'+rng.choice([' ','\t','\n','\u3000'])+args for i in range(len(bodies)) for args in arguments]
        ref=json.loads(sp.check_output([shutil.which('node'),'--input-type=module','-e',REFERENCE],cwd=pi,env=env,
                       input=pack(dict(cwd=str(work),agentDir=str(agent),inputs=inputs)).encode(),timeout=30))
        assert len(ref['expanded'])==len(inputs) and len(ref['commands'])==len(bodies)+4
        with Server([stream([dict(content='ok')])]*len(ref['bodies'])) as peer,sp.Popen([app,'--mode','rpc','--no-session','--model','m','--base-url',peer.url],
                cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc)
            try:
                commands=c.call('get_commands')['commands'];assert commands==ref['commands'],commands
                for text,want in zip(inputs,ref['expanded']):
                    c.call('steer',message=text);got=c.call('clear_queue')['steering'];assert got==[want],(text,want,got)
                    c.seen.clear()
                assert not peer.requests
                for index,row in enumerate(ref['bodies']):
                    path=agent/'skills'/row['name']/'SKILL.md';args='today\n$@'
                    c.call('prompt',message='/skill:'+row['name']+' '+args);c.until('agent_settled')
                    expected=f'<skill name="{row["name"]}" location="{path}">\nReferences are relative to {path.parent}.\n\n{row["body"]}\n</skill>\n\n{args}'
                    assert peer.requests[index]['messages'][-1]['content'][0]['text']==expected
                c.finish();assert not proc.stderr.read()
            finally:
                if proc.poll() is None:proc.kill()
        assert not list(home.rglob('*.jsonl'))
        print(f'{PI_SHA}: {len(inputs)} template expansions, {len(commands)} command descriptors and {len(ref["bodies"])} explicit skill bodies matched')


if __name__=='__main__':main(*sys.argv[1:])
