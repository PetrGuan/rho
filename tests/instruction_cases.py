"""Instruction discovery consults only test-owned trees and loopback requests."""
import os
from pathlib import Path
import re
import subprocess as sp
from contract import Server,batch,pack,stream


def files(prompt):
    return re.findall(r'<project_instructions path="([^"]*)">\n(.*?)\n</project_instructions>',prompt,re.S)


def put(path,body):
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_bytes(body.encode() if isinstance(body,str) else body);path.chmod(0o600)
    return path


def link(main,tree,kind='nested'):
    base=main/('.bare' if kind=='bare' else '.git')
    admin=base/('modules' if kind=='submodule' else 'worktrees')/'topic'
    put(base/'HEAD','ref: refs/heads/main\n')
    put(admin/'HEAD','ref: refs/heads/topic\n')
    if kind!='submodule':put(admin/'commondir','../..\n')
    put(tree/'.git','gitdir: '+(os.path.relpath(admin,tree) if kind=='relative' else str(admin))+'\n')
    return admin


class InstructionCases:
    def instructions(self,cwd,*flags,fail=False):
        with Server([stream([dict(content='ok')])]) as peer:
            p=sp.run([self.app,'--no-session','--no-tools','--model','m','--base-url',peer.url,'--system-prompt','base',*flags,'-p','work'],
                     cwd=cwd,env=self.env,capture_output=True,stdin=sp.DEVNULL,timeout=5)
        if fail:
            self.assertEqual((p.returncode,p.stdout,len(peer.requests)),(1,b'',0),p.stderr)
            self.assertIn(b'--no-context-files',p.stderr);self.assertNotIn(b'not public',p.stderr);return
        self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b'ok\n',b''))
        req,=peer.requests;self.assertNotIn('tools',req)
        return files(req['messages'][0]['content'])

    def test_instructions_user_first_trust_without_settings_and_suppression(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700)
        top=put(agent/'CLAUDE.md','\ufeffglobal\n');base=put(self.wd/'AGENTS.md','root')
        cwd=self.wd/'app'/'src';middle=put(cwd.parent/'AGENTS.override.md','override');leaf=put(cwd/'AGENTS.md','child')
        put(cwd.parent/'AGENTS.md','ignored');put(cwd/'CLAUDE.md','ignored')
        entries=[(str(top),'global\n'),(str(base),'root'),(str(middle),'override'),(str(leaf),'child')]
        self.assertEqual(self.instructions(cwd),entries[:1])
        self.assertEqual(self.instructions(cwd,'--approve'),entries)
        self.assertEqual(self.instructions(cwd,'--no-approve','-a'),entries[:1])
        self.assertEqual(self.instructions(cwd,'-a','-nc'),[])
        self.assertEqual(self.instructions(cwd,'--no-context-files'),[])
        self.assertFalse((agent/'trust.json').exists());self.assertFalse(self.logs())
        self.manage('--trust-project','yes');self.assertEqual(self.instructions(cwd),entries)
        self.manage('--trust-project','no',directory=cwd.parent);self.assertEqual(self.instructions(cwd),entries[:1])
        self.manage('--trust-project','yes',directory=cwd);self.assertEqual(self.instructions(cwd),[entries[0],entries[-1]])
        self.assertEqual(self.instructions(cwd,'--approve'),entries)

    def test_instructions_worktree_shadow_is_not_target_dedup_or_repository_cutoff(self):
        self.user_home();main=self.wd/'main';worktree=main/'worktrees'/'topic';cwd=worktree/'src';cwd.mkdir(parents=True)
        admin=link(main,worktree,'relative');self.manage('--trust-project','yes')
        outer=put(self.wd/'AGENTS.md','outer');original=put(main/'AGENTS.md','main');own=worktree/'AGENTS.md'
        self.assertEqual(self.instructions(cwd),[(str(outer),'outer'),(str(original),'main')])
        put(own,'worktree');self.assertEqual(self.instructions(cwd),[(str(outer),'outer'),(str(own),'worktree')])
        alias=self.wd/'alias';alias.symlink_to(cwd,target_is_directory=True)
        self.assertEqual(self.instructions(alias),[(str(outer),'outer'),(str(own),'worktree')])
        own.unlink();own.symlink_to(original)
        self.assertEqual(self.instructions(cwd),[(str(outer),'outer'),(str(own),'main')])
        shared=put(self.wd/'shared.md','shared');original.unlink();original.symlink_to(shared);own.unlink();own.symlink_to(shared)
        self.assertEqual(self.instructions(cwd),[(str(outer),'outer'),(str(own),'shared')])
        own.unlink();put(own,'worktree');(admin/'HEAD').unlink()
        self.assertEqual(self.instructions(cwd),[(str(outer),'outer'),(str(original),'shared'),(str(own),'worktree')])
        put(admin/'HEAD','topic');original.unlink();other=put(main/'CLAUDE.md','different')
        self.assertEqual(self.instructions(cwd),[(str(outer),'outer'),(str(other),'different'),(str(own),'worktree')])

    def test_instructions_bare_sibling_submodule_and_broken_metadata_do_not_shadow(self):
        self.user_home();self.manage('--trust-project','yes')
        for kind in ('bare','sibling','submodule','broken','ordinary'):
            main=self.wd/kind;root=main/'worktree';cwd=root/'src';cwd.mkdir(parents=True)
            if kind=='broken':put(root/'.git','gitdir: /does-not-exist/worktrees/t\n')
            elif kind=='ordinary':put(root/'.git'/'HEAD','ref: refs/heads/main')
            else:link(main/'elsewhere' if kind=='sibling' else main,root,kind)
            parent=put(main/'AGENTS.md','same');own=put(root/'AGENTS.md','same')
            self.assertEqual(self.instructions(cwd),[(str(parent),'same'),(str(own),'same')],kind)

    def test_instructions_link_escape_hardlinks_private_state_and_input_budgets(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700);name=self.wd/'AGENTS.md'
        outside=put(self.wd.parent/'unrelated'/'AGENTS.md','not public')
        for target in (outside,put(agent/'other.md','not public'),put(self.wd/'secrets.json','not public')):
            name.symlink_to(target);self.assertEqual(self.instructions(self.wd),[])
            self.instructions(self.wd,'--approve',fail=True);self.assertEqual(self.instructions(self.wd,'-a','-nc'),[]);name.unlink()
        os.link(outside,name);self.instructions(self.wd,'-a',fail=True);name.unlink()
        for data in (b'bad\xff',b'a\0b',b'x'*(1048576+1)):
            put(name,data);self.instructions(self.wd,'--approve',fail=True)
            self.assertEqual(self.manage('--trust-project','status'),'undecided\n')
        put(name,'x'*700000);child=self.wd/'nested';put(child/'AGENTS.md','y'*400000)
        self.instructions(child,'--approve',fail=True)
        name.unlink();os.mkfifo(name);lower=put(self.wd/'CLAUDE.md','fallback')
        self.assertEqual(self.instructions(self.wd,'-a'),[(str(lower),'fallback')])
        self.assertFalse(self.logs())

    def test_instructions_real_file_dedup_retains_nearest_or_global_spelling(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700);self.manage('--trust-project','yes')
        root=put(self.wd/'AGENTS.md','common');cwd=self.wd/'src';cwd.mkdir();leaf=cwd/'CLAUDE.md'
        leaf.symlink_to(root);self.assertEqual(self.instructions(cwd),[(str(leaf),'common')])
        global_file=agent/'AGENTS.md';global_file.symlink_to(root)
        self.assertEqual(self.instructions(cwd),[(str(global_file),'common')])
        global_file.unlink();leaf.unlink();root.unlink();put(self.wd/'AGENTS.MD','UPPER')
        lower=self.wd/'agents.md'
        if lower.exists():
            leaf.symlink_to(lower);self.assertEqual(self.instructions(cwd),[(str(leaf),'UPPER')])
        else:
            self.assertEqual(self.instructions(cwd),[(str(self.wd/'AGENTS.MD'),'UPPER')])

    def test_instructions_path_escaping_session_restore_and_workspace_authority(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700)
        work=self.wd/'a"<&b';put(work/'AGENTS.md','unambiguous');self.manage('--trust-project','yes')
        self.assertEqual(self.instructions(work),[(str(self.wd)+'/a&quot;&lt;&amp;b/AGENTS.md','unambiguous')])
        source=put(self.wd/'AGENTS.md','old instructions')
        p,requests,_=self.replay([batch(('bash',dict(command='touch never'))),stream([dict(content='done')])],
                                 ['--append-system-prompt','added','--session-id','context','-p','work'])
        self.assertEqual(p.returncode,0,p.stderr);self.assertFalse((self.wd/'never').exists())
        system=requests[0]['messages'][0]['content'];self.assertTrue(system.index('added')<system.index('old instructions')<system.index('<model>'))
        self.assertIn('ShellNotAuthorized',pack(requests[-1]));self.assertNotIn('bash',[t['function']['name'] for t in requests[0]['tools']])
        put(source,'current instructions')
        with self.rpc('--session','context',script=dict(responses=[stream([dict(content='ok')])])) as c:
            c.call('prompt',message='more');c.until('agent_settled')
        sent,=[r['body'] for r in c.trace if r['type']=='request']
        self.assertIn('current instructions',pack(sent));self.assertNotIn('old instructions',pack(sent))
        with self.rpc('--session','context','--no-approve',script=dict(responses=[stream([dict(content='ok')])])) as c:
            c.call('prompt',message='again');c.until('agent_settled')
        self.assertNotIn('current instructions',pack([r for r in c.trace if r['type']=='request']))
