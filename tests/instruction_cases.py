"""Instruction discovery consults only test-owned trees and loopback requests."""
import base64
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile
import unittest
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
            self.assertEqual(self.manage('--approve','--list-sessions'),'')
        put(name,'x'*700000);child=self.wd/'nested';put(child/'AGENTS.md','y'*400000)
        self.instructions(child,'--approve',fail=True)
        name.unlink();os.mkfifo(name);lower=put(self.wd/'CLAUDE.md','fallback')
        self.assertEqual(self.instructions(self.wd,'-a'),[(str(lower),'fallback')])
        self.assertFalse(self.logs())

    def test_instructions_rejects_indirect_links_even_if_the_final_file_is_eligible(self):
        self.user_home();note=put(self.wd/'notes.md','not public')
        folder=self.wd/'docs';folder.mkdir();(folder/'current.md').symlink_to(note)
        sp.run(['/bin/chmod','+a','user:nobody allow search,add_file,delete_child',folder],check=True,timeout=4)
        link=self.wd/'AGENTS.md';link.symlink_to('docs/current.md');self.instructions(self.wd,'-a',fail=True)
        link.unlink();(self.wd/'alias.md').symlink_to(note);link.symlink_to('alias.md');self.instructions(self.wd,'-a',fail=True)
        link.unlink();link.symlink_to('docs/../notes.md');self.instructions(self.wd,'-a',fail=True)
        link.unlink();link.symlink_to('notes.md');self.assertEqual(self.instructions(self.wd,'-a'),[(str(link),'not public')])

    def test_instructions_state_firmlink_alias_uses_actual_directory_identity(self):
        agent=self.wd.parent/'user-state';agent.mkdir(mode=0o700);work=agent/'exports';work.mkdir()
        alternate=Path('/System/Volumes/Data')/str(agent).lstrip('/')
        self.assertTrue(os.path.samefile(agent,alternate))
        put(agent/'AGENTS.md','user');put(work/'notes.md','not public');(work/'AGENTS.md').symlink_to('notes.md')
        self.assertEqual(self.instructions(work,'--agent-dir',str(alternate),'--approve'),[(str(alternate/'AGENTS.md'),'user')])

    def test_instructions_overridden_private_store_remains_outside_project_authority(self):
        home=self.user_home().parent.parent;backup=home/'backup';backup.mkdir(mode=0o700)
        current=home/'current';current.mkdir(mode=0o700);active=put(current/'AGENTS.md','current')
        put(backup/'AGENTS.md','inactive');work=backup/'exports';put(work/'notes.md','not public')
        (work/'AGENTS.md').symlink_to('notes.md')
        for spelling in ('~/backup','/System/Volumes/Data'+str(backup)):
            self.env['RHO_CODING_AGENT_DIR']=spelling
            self.assertEqual(self.instructions(work,'--agent-dir',str(current),'-a'),[(str(active),'current')])

    def test_instructions_directory_spelling_alias_must_match_a_pinned_inode(self):
        self.user_home();self.manage('--trust-project','yes')
        cwd=self.wd/'Src';put(cwd/'notes.md','case');alias=cwd/'AGENTS.md';alias.symlink_to('../src/notes.md')
        other=self.wd/'src'
        if other.exists():
            self.assertTrue(os.path.samefile(other,cwd));self.assertEqual(self.instructions(cwd),[(str(alias),'case')])
        else:
            put(other/'notes.md','not public');self.instructions(cwd,fail=True)
        alias.unlink();(self.wd/'shortcut').symlink_to(cwd,target_is_directory=True)
        alias.symlink_to('../shortcut/notes.md');self.instructions(cwd,fail=True)

    def test_instructions_overridden_shared_paths_cannot_disable_a_project_image_restriction(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700)
        png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC'
        with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp:
            work=Path(tmp)/'repo';put(work/'.rho/settings.json',pack(dict(images=dict(blockImages=True))))
            put(work/'photo',base64.b64decode(png));put(work/'AGENTS.md','approved instructions');Path(tmp).chmod(0o755)
            for other in ('/tmp','/private/tmp',tmp):
                self.env['RHO_CODING_AGENT_DIR']=other
                with Server([stream([dict(content='ok')])]) as peer:
                    p=sp.run([self.app,'--agent-dir',agent,'--approve','--no-session','--no-tools','--model','m','--base-url',peer.url,'@photo','-p','check'],
                             env=self.env,cwd=work,stdin=sp.DEVNULL,capture_output=True,timeout=5)
                    self.assertEqual(p.returncode,0,p.stderr);self.assertNotIn(png,pack(peer.requests))
                    self.assertIn('Image reading is disabled.',pack(peer.requests))
                    self.assertIn('approved instructions',pack(peer.requests))

    def test_instructions_unsearchable_obsolete_state_does_not_block_explicit_directory(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700)
        old=agent.parent.parent/'old';old.mkdir(mode=0o700);(old/'state').mkdir(mode=0o700)
        path=put(self.wd/'AGENTS.md','project');old.chmod(0)
        try:
            self.env['RHO_CODING_AGENT_DIR']='~/old/state'
            self.assertEqual(self.instructions(self.wd,'--agent-dir',str(agent),'-a'),[(str(path),'project')])
        finally:old.chmod(0o700)
        self.env['RHO_CODING_AGENT_DIR']='~/'+'x'*256
        self.assertEqual(self.instructions(self.wd,'--agent-dir',str(agent),'-a'),[(str(path),'project')])

    def test_instructions_explicit_state_overrides_invalid_environment(self):
        root=self.user_home();root.mkdir(parents=True,mode=0o700);path=put(self.wd/'AGENTS.md','project')
        self.env['RHO_CODING_AGENT_DIR']='/'
        self.assertEqual(self.instructions(self.wd,'--agent-dir',str(root),'--approve'),[(str(path),'project')])

    def test_instructions_acl_stops_ancestor_discovery_before_reading_its_files(self):
        self.user_home();parent=self.wd/'shared';cwd=parent/'child';cwd.mkdir(parents=True)
        put(self.wd/'AGENTS.md','above');put(parent/'shared.md','not public');(parent/'AGENTS.md').symlink_to('shared.md')
        local=put(cwd/'AGENTS.md','local');self.manage('--trust-project','yes')
        sp.run(['/bin/chmod','+a','user:nobody allow search,add_file,delete_child',parent],check=True,timeout=4)
        self.assertEqual(self.instructions(cwd),[(str(local),'local')])
        self.assertEqual(self.instructions(parent),[])

    def test_instructions_inside_user_state_never_enables_a_project_layer(self):
        agent=self.wd.parent/'state';agent.mkdir(mode=0o700);work=agent/'exports';work.mkdir()
        global_file=put(agent/'AGENTS.md','user');put(work/'notes.md','not public');(work/'AGENTS.md').symlink_to('notes.md')
        self.assertEqual(self.instructions(work,'--agent-dir',str(agent),'--approve'),[(str(global_file),'user')])
        self.env['RHO_CODING_AGENT_DIR']=str(agent)
        self.assertEqual(self.instructions(work,'--approve'),[(str(global_file),'user')])

    @unittest.skipUnless(os.getenv('RHO_TEST_NOOWNERS_APFS'),'requires a disposable APFS image mounted with -owners off')
    def test_instructions_noowners_volume_never_lends_ownership_to_project_files(self):
        with tempfile.TemporaryDirectory(dir=os.environ['RHO_TEST_NOOWNERS_APFS']) as tmp:
            work=Path(tmp);put(work/'AGENTS.md','not public')
            self.assertEqual(self.instructions(work,'--approve'),[])

    def test_instructions_combined_limit_counts_bom_bytes(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700)
        put(agent/'AGENTS.md',b'\xef\xbb\xbf'+b'x'*(1048576-3))
        put(self.wd/'AGENTS.md','abc')
        self.instructions(self.wd,'--approve',fail=True)
        (self.wd/'AGENTS.md').unlink();self.assertEqual(len(self.instructions(self.wd,'--approve')[0][1]),1048576-3)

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
