"""Refresh may change data, never the active authority or a frozen input."""
import os
import socket
import subprocess as sp
from contract import Server,pack,stream,batch
from instruction_cases import put
from resource_cases import skill
from fork_cases import ask


def names(c):return [row['name'] for row in c.call('get_commands')['commands']]

def answer(text):return stream([dict(content=text)])


class ReloadCases:
    def test_reload_settings_reread_exclusions_custom_paths_and_cli_precedence(self):
        agent=self.resource_home();proj=self.wd/'.rho'
        put(agent/'prompts/test.md','was present');put(agent/'extra/a.md','new $@');put(agent/'extra/b.md','excluded')
        put(agent/'commands.md','extra one');put(proj/'prompts/project.md','local')
        skill(agent/'skills/one','one');skill(agent/'skills/two','two');skill(proj/'skills/three','three')
        self.manage('--trust-project','yes')
        with self.rpc('--no-session',script={}) as c:
            self.assertEqual(names(c),['test','project','skill:one','skill:two','skill:three'])
            self.manage('--set-settings',pack(dict(prompts=['-prompts/test.md','extra','!extra/*','+extra/a.md','commands.md'],skills=['!skills/**','+skills/two'])))
            self.manage('--set-project-settings',pack(dict(prompts=['-prompts/project.md'],skills=['-skills/three'])))
            self.assertIn('test',names(c));r=c.call('rho_reload');self.assertEqual(r,dict(count=3,warnings=''))
            self.assertEqual(names(c),['a','commands','skill:two'])
            c.call('steer',message='/test');c.call('follow_up',message='/a value')
            self.assertEqual(c.call('clear_queue'),dict(steering=['/test'],followUp=['new value']))
            self.manage('--set-settings',pack(dict(enableSkillCommands=False)))
            c.call('rho_reload');self.assertEqual(names(c),['a','commands'])
        self.assertFalse(self.logs());self.assertFalse([r for r in c.trace if r['type']=='request'])
        with self.rpc('--no-session','-nc','-ns','-np','--prompt-template',str(agent/'prompts/test.md'),script={}) as c:
            self.assertEqual(names(c),['test']);c.call('rho_reload');self.assertEqual(names(c),['test'])

    def test_reload_shared_skill_ancestor_order_boundaries_and_no_trust(self):
        self.resource_home();outer=self.wd;root=outer/'repo';work=root/'src'/'app'
        skill(outer/'.agents/skills/above','above');put(root/'.git/HEAD','ref: refs/heads/main')
        skill(root/'.agents/skills/parent','parent');skill(work.parent/'.agents/skills/nested','nested')
        skill(work/'.agents/skills/here','inside');skill(work/'.rho/skills/local','local')
        put(work/'.agents/skills/ignored.md','---\ndescription: top level\n---\nignored')
        previous=self.wd;self.wd=work
        try:
            with self.rpc('--no-session',script={}) as c:
                self.assertEqual(names(c),[])
                self.manage('--trust-project','yes',directory=outer)
                c.call('rho_reload');self.assertEqual(names(c),['skill:parent','skill:nested','skill:here','skill:local'])
                self.manage('--trust-project','yes',directory=work.parent)
                c.call('rho_reload');self.assertEqual(names(c),['skill:nested','skill:here','skill:local'])
                self.manage('--trust-project','no');c.call('rho_reload');self.assertEqual(names(c),[])
            with self.rpc('--no-session','--approve','--no-context-files',script={}) as c:
                self.assertEqual(names(c),['skill:parent','skill:nested','skill:here','skill:local'])
            with self.rpc('--no-session','--approve','-ns',script={}) as c:self.assertEqual(names(c),[])
        finally:self.wd=previous
        self.assertFalse(self.logs())

    def test_reload_drops_old_system_and_snapshot_authority_across_fork_clone_and_switch(self):
        agent=self.resource_home();path=skill(agent/'skills'/'demo','old snapshot')
        project=put(self.wd/'AGENTS.md','private project guidance');self.manage('--trust-project','yes')
        for n,flags in enumerate((('--no-session',),('--session-id','durable'))):
            self.manage('--trust-project','yes');put(project,'private project guidance');skill(path.parent,'old snapshot')
            with self.rpc(*flags,'--model','m',script=dict(responses=[answer('one'),batch(('read',dict(path=str(path)))),answer('two'),answer('three'),answer('four')])) as c:
                ask(c,'original');before=c.call('get_entries');old_id=before['leafId']
                self.assertIn('private project guidance',pack(before));self.assertIn('private project guidance',pack(c.call('get_messages')))
                self.manage('--trust-project','no');skill(path.parent,'new snapshot');c.call('rho_reload')
                self.assertEqual(c.call('get_entries'),before);self.assertNotIn('private project guidance',pack(c.call('get_messages')))
                self.assertEqual(c.call('clone'),dict(cancelled=False));self.assertNotIn('private project guidance',pack(c.call('get_messages')))
                ask(c,'more');self.assertIn('new snapshot',pack(c.call('get_messages')))
                self.assertEqual(c.call('fork',entryId=old_id,position='at'),dict(cancelled=False))
                ask(c,'after fork');c.call('new_session');ask(c,'new')
            req=[r['body'] for r in c.trace if r['type']=='request']
            self.assertEqual(len(req),5);self.assertIn('private project guidance',pack(req[0]))
            self.assertNotIn('private project guidance',pack(req[1:]));self.assertIn('new snapshot',pack(req[2]));self.assertNotIn('old snapshot',pack(req))
            for body in req:self.assertEqual(sum(m['role']=='system' for m in body['messages']),1)
            if n==0:self.assertFalse(self.logs())

    def test_reload_failure_blocks_stale_prompts_and_summary_until_success(self):
        agent=self.resource_home();skill(agent/'skills/demo','instructions');put(self.wd/'AGENTS.md','old guidance')
        self.manage('--trust-project','yes')
        with self.rpc('--no-session','--model','m',script=dict(responses=[answer('before'),answer('after')])) as c:
            ask(c,'question');raw=c.call('get_entries');settings=put(agent/'settings.json','{')
            self.assertEqual(c.call('rho_reload',ok=False),'InvalidUserSettings')
            self.assertTrue(c.call('get_state')['resourceReloadRequired']);self.assertEqual(c.call('get_entries'),raw)
            self.assertNotIn('old guidance',pack(c.call('get_messages')))
            for kind in ('get_commands','prompt','steer','follow_up','compact','new_session','clone'):
                self.assertEqual(c.call(kind,ok=False,message='rejected'),'ResourceReloadRequired')
            put(settings,pack(dict(images=dict(blockImages=True))))
            self.assertEqual(c.call('rho_reload',ok=False),'RestartRequired')
            put(settings,pack(dict(skills=['../escape'])))
            self.assertEqual(c.call('rho_reload',ok=False),'InvalidResourcePath')
            put(settings,'{}');self.manage('--trust-project','no');c.call('rho_reload')
            self.assertNotIn('resourceReloadRequired',c.call('get_state'));ask(c,'second')
        requests=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual(len(requests),2);self.assertNotIn('old guidance',pack(requests[-1]));self.assertNotIn('rejected',pack(requests))
        self.assertFalse(self.logs())

    def test_reload_rebuilds_default_and_switched_model_system_snapshots(self):
        agent=self.resource_home();note=put(agent/'AGENTS.md','startup-note')
        for name in ('alpha','beta'):self.saved('--session-id',name,'--model',name)
        with self.rpc('--session','alpha',script=dict(responses=[answer('ok')]*4)) as c:
            put(note,'one-note');c.call('rho_reload');ask(c,'first')
            c.call('switch_session',sessionPath='beta');ask(c,'second')
            put(note,'two-note');c.call('rho_reload');c.call('new_session');ask(c,'third')
            c.call('switch_session',sessionPath='alpha');ask(c,'last')
        bodies=[r['body'] for r in c.trace if r['type']=='request']
        self.assertEqual([r['model'] for r in bodies],['alpha','beta','mock','alpha'])
        for i,r in enumerate(bodies):
            system=r['messages'][0]['content'];self.assertIn('one-note' if i<2 else 'two-note',system)
            self.assertIn('model '+r['model']+' (provider: local)',system)
            self.assertNotIn('startup-note',pack(r))

    def test_reload_patterns_cannot_open_untrusted_or_out_of_layer_paths(self):
        self.resource_home();project=self.wd/'.rho';other=self.wd/'elsewhere'
        put(other/'outside.md','not public');settings=put(project/'settings.json','{}');(project/'link').symlink_to(other,target_is_directory=True)
        with self.rpc('--no-session',script={}) as c:
            put(settings,pack(dict(prompts=['../elsewhere'])))
            c.call('rho_reload');self.assertFalse(names(c))
            self.manage('--trust-project','yes');self.assertEqual(c.call('rho_reload',ok=False),'InvalidResourcePath')
            put(settings,pack(dict(prompts=['link'])))
            self.assertEqual(c.call('rho_reload',ok=False),'InvalidResourcePath')
            put(settings,pack(dict(prompts=['agent/private.md'])))
            self.assertEqual(c.call('rho_reload',ok=False),'InvalidResourcePath')
            put(settings,'{}');c.call('rho_reload');self.assertFalse(names(c))
        self.assertFalse(self.logs())

    def test_reload_busy_guards_active_question_and_pending_queue(self):
        agent=self.resource_home();put(agent/'prompts/x.md','old')
        with self.rpc('--no-session',script=dict(rpc_hooks=True)) as c:
            c.call('steer',message='/x');put(agent/'prompts/x.md','new')
            self.assertEqual(c.call('rho_reload',ok=False),'Busy');self.assertEqual(c.call('clear_queue')['steering'],['old'])
            key=c.send('prompt',message='/confirm');question=c.until('extension_ui_request')
            self.assertEqual(c.call('rho_reload',ok=False),'Busy')
            c.send('extension_ui_response',id=question['id'],confirmed=True);self.assertTrue(c.until('response',key)['success'])
            c.call('rho_reload');c.call('steer',message='/x');self.assertEqual(c.call('clear_queue')['steering'],['new'])
        with Server(['']) as peer,self.rpc('--no-session','--model','m','--base-url',peer.url) as c:
            c.call('prompt',message='/x');self.assertTrue(peer.entered.wait(4))
            self.assertEqual(c.call('rho_reload',ok=False),'Busy');c.call('abort');peer.release.set()
            self.assertNotIn('resourceReloadRequired',c.call('get_state'));c.call('rho_reload')
        self.assertEqual(len(peer.requests),1)

    def test_reload_project_cannot_reclassify_filtered_or_other_private_roots(self):
        root=self.wd;private=root/'.agents';private.mkdir(mode=0o700);work=root/'project';work.mkdir()
        put(root/'.git/HEAD','ref: refs/heads/main');skill(private/'skills/private','not public')
        put(private/'settings.json',pack(dict(skills=['-skills/private'])))
        active=self.resource_home();self.wd=work
        try:
            for source in ('active','backup','pi'):
                if source=='backup':self.env['RHO_CODING_AGENT_DIR']=str(private)
                else:self.env.pop('RHO_CODING_AGENT_DIR',None)
                if source=='pi':self.env['PI_CODING_AGENT_DIR']=str(private)
                with self.rpc('--no-session','--approve','--agent-dir',str(private if source=='active' else active),script=dict(responses=[answer('ok')])) as c:
                    self.assertFalse(names(c),source);c.call('rho_reload');self.assertFalse(names(c));ask(c,'test')
                self.assertNotIn('skills/private',pack(c.trace))
        finally:self.wd=root

    def test_reload_replaced_private_root_cannot_be_published_as_an_ancestor(self):
        from rpc_cases import Client
        work=self.wd/'project';work.mkdir();put(self.wd/'.git/HEAD','ref: refs/heads/main')
        for base in (self.wd/'.agents',self.wd/'next'):
            base.mkdir(mode=0o700);skill(base/'skills/private','not public');put(base/'settings.json',pack(dict(skills=['-skills/private'])))
        self.script.write_text(pack(dict(responses=[])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session','--agent-dir',self.wd/'.agents','-a'],cwd=work,
                env=dict(self.env,RHO_TEST_RESOURCES_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!');self.assertFalse(names(c))
                key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!')
                (self.wd/'.agents').rename(self.wd/'old');(self.wd/'next').rename(self.wd/'.agents');parent.sendall(b'!')
                response=c.until('response',key);self.assertEqual(response.get('error'),'ResourceRootsChanged',response)
                self.assertTrue(c.call('get_state')['resourceReloadRequired'])
                key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                self.assertEqual(c.until('response',key)['data']['count'],0);self.assertFalse(names(c))
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_reload_pin_covers_settings_to_discovery_including_absent_roots(self):
        from rpc_cases import Client
        for i,change in enumerate(('replace','appear','filter','trust','project')):
            root=self.wd/str(i);work=root/'work';work.mkdir(parents=True);private=root/'state'
            if change!='appear':private.mkdir(mode=0o700)
            if change=='project':put(work/'.rho/settings.json','{}')
            if change=='trust':put(private/'trust.json',pack({str(work):True}))
            self.script.write_text(pack(dict(responses=[])))
            opts=[] if change=='trust' else ['--approve']
            parent,child=socket.socketpair()
            with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session','--agent-dir',private,*opts],cwd=work,
                    env=dict(self.env,RHO_TEST_SETTINGS_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                    stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                c=Client(proc);parent.settimeout(4)
                try:
                    self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!');self.assertFalse(names(c))
                    key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!')
                    if change=='replace':private.rename(root/'old')
                    if change in ('replace','appear'):private.mkdir(mode=0o700)
                    base=work/'.rho' if change in ('project','trust') else private
                    skill(base/'skills/private','must not activate')
                    if change=='trust':put(private/'trust.json',pack({str(work):False}))
                    else:put(base/'settings.json',pack(dict(skills=['-skills/private'])))
                    parent.sendall(b'!');reply=c.until('response',key)
                    self.assertEqual(reply.get('error'),'ResourceRootsChanged',(change,reply))
                    self.assertEqual(c.call('get_commands',ok=False),'ResourceReloadRequired')
                    key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                    self.assertEqual(c.until('response',key)['data']['count'],0);c.finish();self.assertFalse(proc.stderr.read())
                finally:
                    if proc.poll() is None:proc.kill()

    def test_reload_transient_trust_file_cannot_lend_a_vote_to_a_snapshot(self):
        from rpc_cases import Client
        agent=self.resource_home();skill(self.wd/'.rho/skills/private','not public');self.script.write_text(pack(dict(responses=[])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_PIN_FD=str(child.fileno()),RHO_TEST_SETTINGS_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                for _ in range(2):self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                self.assertFalse(names(c));key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!')
                trust=put(agent/'trust.json',pack({str(self.wd):True}));parent.sendall(b'!')
                self.assertEqual(parent.recv(1),b'!');trust.unlink();parent.sendall(b'!')
                result=c.until('response',key)
                if result['success']:self.assertEqual(result['data']['count'],0);self.assertFalse(names(c))
                else:self.assertEqual(result['error'],'ResourceRootsChanged')
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_reload_user_permissions_are_rechecked_without_project_approval(self):
        from rpc_cases import Client
        agent=self.resource_home();skill(agent/'skills/demo','data');self.script.write_text(pack(dict(responses=[])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session','-na'],cwd=self.wd,
                env=dict(self.env,RHO_TEST_SETTINGS_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!');self.assertEqual(names(c),['skill:demo'])
                key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!');agent.chmod(0o755);parent.sendall(b'!')
                result=c.until('response',key);self.assertFalse(result['success']);self.assertTrue(c.call('get_state')['resourceReloadRequired'])
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                agent.chmod(0o700)
                if proc.poll() is None:proc.kill()

    def test_reload_private_exclusions_revalidated_without_any_project_layer(self):
        from rpc_cases import Client
        agent=self.resource_home();(agent/'skills').mkdir();pi=agent/'skills/restored'
        self.script.write_text(pack(dict(responses=[answer('ok')])))
        parent,child=socket.socketpair()
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--no-session','-na'],cwd=self.wd,
                env=dict(self.env,PI_CODING_AGENT_DIR=str(pi),RHO_TEST_SETTINGS_FD=str(child.fileno())),pass_fds=(child.fileno(),),
                stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!');self.assertFalse(names(c))
                key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!')
                skill(pi,'not public');parent.sendall(b'!')
                self.assertEqual(c.until('response',key).get('error'),'ResourceRootsChanged')
                key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                self.assertEqual(c.until('response',key)['data']['count'],0);self.assertFalse(names(c))
                ask(c,'test');self.assertNotIn('restored/SKILL.md',pack(c.seen))
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_reload_transient_private_tree_is_excluded_even_between_identity_checks(self):
        from rpc_cases import Client
        agent=self.resource_home();(agent/'skills').mkdir();target=agent/'skills/transient'
        put(agent/'settings.json',pack(dict(skills=['skills/transient/SKILL.md'])))
        self.script.write_text(pack(dict(responses=[answer('ok')])))
        for i,mode in enumerate(('direct','backup','shared','readonly','dangling','mixed')):
            replaced=mode in ('shared','readonly')
            if replaced:target.mkdir();target.chmod(0o755 if mode=='shared' else 0o500)
            if mode=='dangling':
                put(agent/'settings.json','{}');target.symlink_to(self.wd/'missing',target_is_directory=True)
            spelling='/sYsTeM/VoLuMeS/dAtA'+str(agent) if mode=='mixed' else str(agent)
            if mode=='mixed' and not os.path.isdir(spelling):continue
            source=self.wd/str(i);source.mkdir(mode=0o700);skill(source,'x'*(1<<20),name='transient')
            parent,child=socket.socketpair()
            env=dict(self.env,RHO_TEST_SCAN_FD=str(child.fileno()),RHO_TEST_RESOURCES_FD=str(child.fileno()))
            if mode=='backup' or replaced:env['RHO_CODING_AGENT_DIR']='/System/Volumes/Data'+str(target)
            else:env['PI_CODING_AGENT_DIR']=str(target)
            with self.subTest(mode=mode),parent,child,sp.Popen([self.replay_app,'--mode','rpc','--agent-dir',spelling,'--no-session','-na'],cwd=self.wd,
                    env=env,pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
                c=Client(proc);parent.settimeout(4)
                try:
                    for _ in range(2):self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                    self.assertFalse(names(c));key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!')
                    if mode=='dangling':target.unlink()
                    if replaced:target.rename(target.with_name('.saved'))
                    source.rename(target);parent.sendall(b'!');self.assertEqual(parent.recv(1),b'!');target.rename(source)
                    if replaced:target.with_name('.saved').rename(target)
                    if mode=='dangling':target.symlink_to(self.wd/'missing',target_is_directory=True)
                    parent.sendall(b'!')
                    # The oversized marker would cause ResourceTooLarge if the scanner entered the tree.
                    self.assertEqual(c.until('response',key).get('error'),'ResourceRootsChanged')
                    self.assertEqual(c.call('get_commands',ok=False),'ResourceReloadRequired')
                    key=c.send('rho_reload')
                    for _ in range(2):self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                    self.assertEqual(c.until('response',key)['data']['count'],0)
                    self.assertFalse(names(c));ask(c,'test');self.assertNotIn('transient/SKILL.md',pack(c.seen))
                    c.finish();self.assertFalse(proc.stderr.read())
                finally:
                    if proc.poll() is None:proc.kill()
                    if target.is_symlink():target.unlink()
                    if replaced:target.chmod(0o700);target.rmdir()

    def test_reload_transient_private_ancestor_invalidates_project_discovery(self):
        active=self.resource_home()
        for mode in ('leaf','parent','link','chain','missing','directory','sticky'):
            with self.subTest(mode=mode):self.change_ancestor(active,mode)

    def change_ancestor(self,active,mode):
        from rpc_cases import Client
        root=self.wd/mode;shared=root/'shared';backup=shared/'backup';backup.mkdir(parents=True,mode=0o700)
        other=root/'other';other.mkdir(mode=0o700);alias=root/'alias';current=root/'current'
        if mode=='leaf':backup.chmod(0o755)
        if mode=='parent':shared.chmod(0o775)
        switching=mode in ('link','chain','missing','directory','sticky')
        if mode=='sticky':
            from pathlib import Path
            from uuid import uuid4
            current=Path('/private/tmp')/('rho-test-'+uuid4().hex)
        elif mode=='directory':current.mkdir();current.chmod(0o755)
        elif mode!='missing':current.symlink_to(other if switching else backup,target_is_directory=True)
        if mode=='chain':alias.symlink_to('current',target_is_directory=True)
        else:alias=current
        work=backup/'exports';work.mkdir();put(backup/'.git/HEAD','ref: refs/heads/main')
        skills=backup/'.agents/skills';skills.mkdir(parents=True)
        stash=root/'stash';stash.mkdir()
        self.script.write_text(pack(dict(responses=[answer('ok')])))
        parent,child=socket.socketpair()
        env=dict(self.env,RHO_CODING_AGENT_DIR=str(alias),RHO_TEST_PROJECT_FD=str(child.fileno()))
        env['RHO_TEST_RESOURCES_FD' if mode in ('leaf','link') else 'RHO_TEST_ANCESTORS_FD']=str(child.fileno())
        with parent,child,sp.Popen([self.replay_app,'--mode','rpc','--agent-dir',active,'--no-session','-a'],cwd=work,
                env=env,pass_fds=(child.fileno(),),stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc);parent.settimeout(4)
            try:
                for _ in range(2):self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                self.assertFalse(names(c));key=c.send('rho_reload');self.assertEqual(parent.recv(1),b'!')
                if mode=='leaf':backup.chmod(0o700)
                if mode=='parent':shared.chmod(0o755)
                if mode=='directory':current.rename(root/'original')
                if mode in ('link','chain'):current.unlink()
                if switching:current.symlink_to(backup,target_is_directory=True)
                try:
                    skill(skills/'transient','private')
                    parent.sendall(b'!');self.assertEqual(parent.recv(1),b'!')
                    (skills/'transient').rename(stash/'saved')
                finally:
                    if switching:current.unlink()
                if mode=='leaf':backup.chmod(0o755)
                if mode=='parent':shared.chmod(0o775)
                if mode in ('link','chain'):current.symlink_to(other,target_is_directory=True)
                if mode=='directory':(root/'original').rename(current)
                parent.sendall(b'!')
                result=c.until('response',key);self.assertEqual(result.get('error'),'ResourceRootsChanged',result)
                self.assertTrue(c.call('get_state')['resourceReloadRequired'])
                key=c.send('rho_reload')
                for _ in range(2):self.assertEqual(parent.recv(1),b'!');parent.sendall(b'!')
                self.assertEqual(c.until('response',key)['data']['count'],0);self.assertFalse(names(c))
                ask(c,'test');self.assertNotIn('transient/SKILL.md',pack(c.seen))
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_reload_private_case_pair_by_actual_volume(self):
        agent=self.resource_home();upper=agent/'skills/Demo';lower=agent/'skills/demo'
        skill(upper,'not public',name='Demo');self.env['PI_CODING_AGENT_DIR']=str(upper)
        if lower.exists():
            self.assertTrue(os.path.samefile(upper,lower));expected=[]
        else:
            skill(lower,'ordinary');self.assertFalse(os.path.samefile(upper,lower));expected=['skill:demo']
        with self.rpc('--no-session','-na',script={}) as c:
            self.assertEqual(names(c),expected);c.call('rho_reload');self.assertEqual(names(c),expected)

    def test_reload_ineligible_alternate_store_does_not_suppress_a_complete_resource_directory(self):
        active=self.resource_home();target=active/'skills';skill(target/'ordinary','public');target.chmod(0o755)
        alias=self.wd/'alias';alias.symlink_to(target,target_is_directory=True)
        for root in (alias,target):
            self.env['RHO_CODING_AGENT_DIR']=str(root)
            with self.rpc('--agent-dir',str(active),'--no-session','-na',script={}) as c:
                self.assertEqual(names(c),['skill:ordinary']);c.call('rho_reload');self.assertEqual(names(c),['skill:ordinary'])
                target.chmod(0o700);c.call('rho_reload');self.assertFalse(names(c))
                target.chmod(0o755);c.call('rho_reload');self.assertEqual(names(c),['skill:ordinary'])

    def test_reload_alternate_qualification_checks_the_whole_path(self):
        active=self.resource_home();parent=self.wd/'shared';parent.mkdir();parent.chmod(0o775)
        self.wd=parent/'work';target=self.wd/'.rho/skills';skill(target/'ordinary','public')
        self.wd.chmod(0o700);target.chmod(0o700);self.env['RHO_CODING_AGENT_DIR']=str(target)
        with self.rpc('--agent-dir',str(active),'--no-session','--approve',script={}) as c:
            self.assertEqual(names(c),['skill:ordinary']);c.call('rho_reload');self.assertEqual(names(c),['skill:ordinary'])
            parent.chmod(0o755);c.call('rho_reload');self.assertFalse(names(c))
            parent.chmod(0o775);c.call('rho_reload');self.assertEqual(names(c),['skill:ordinary'])

    def test_reload_linked_alternate_store_cannot_be_an_ancestor_skill_source(self):
        active=self.resource_home();backup=self.wd/'backup';backup.mkdir(mode=0o700)
        alias=self.wd/'link';alias.symlink_to(backup,target_is_directory=True)
        self.env['RHO_CODING_AGENT_DIR']=str(alias)
        work=backup/'exports';work.mkdir();put(backup/'.git/HEAD','ref: refs/heads/main');skill(backup/'.agents/skills/private','private skill')
        self.wd=work
        with self.rpc('--agent-dir',str(active),'--no-session','-a',script=dict(responses=[answer('ok')])) as c:
            self.assertEqual(names(c),[]);c.call('rho_reload');self.assertEqual(names(c),[]);ask(c,'test')
        self.assertNotIn('skills/private',pack(c.trace))
        backup.chmod(0o755)
        with self.rpc('--agent-dir',str(active),'--no-session','-a',script={}) as c:
            self.assertEqual(names(c),['skill:private'])

    def test_reload_subtree_suffix_works_for_all_three_prefixes(self):
        agent=self.resource_home();skill(agent/'skills/archive','no');skill(agent/'skills/live','yes')
        self.manage('--set-settings',pack(dict(skills=['!skills/*','+skills/live/**','-skills/archive/**'])))
        with self.rpc('--no-session',script={}) as c:self.assertEqual(names(c),['skill:live'])

    def test_reload_shared_loose_files_are_scoped_to_direct_skill_directories(self):
        self.resource_home();base=self.wd/'.agents/skills/demo'
        put(base/'entry.md','---\ndescription: first level\n---\nbody')
        put(base/'docs/notes.md','---\ndescription: not public\n---\nprivate note')
        skill(base/'more'/'nested','nested marker')
        with self.rpc('--no-session','-a',script=dict(responses=[answer('ok')])) as c:
            self.assertEqual(names(c),['skill:demo','skill:nested']);ask(c,'work')
        self.assertNotIn('not public',pack(c.trace))

    def test_reload_configured_path_cannot_bypass_skill_ignore_markers(self):
        agent=self.resource_home();file=skill(agent/'skills/demo','not public');put(agent/'skills/.ignore','demo/\n')
        put(agent/'settings.json',pack(dict(skills=['skills/demo/SKILL.md','skills/demo'])))
        with self.rpc('--no-session',script={},stderr=b'UnsupportedResourceIgnore') as c:
            self.assertFalse(names(c));self.assertEqual(c.call('rho_reload')['count'],0)
        with self.rpc('--no-session','-ns','--skill',str(file),script={}) as c:self.assertEqual(names(c),['skill:demo'])

    def test_reload_prunes_excluded_subtrees_before_opening_but_reaches_force_included_child(self):
        agent=self.resource_home();archive=agent/'skills/archive';archive.mkdir(parents=True);archive.chmod(0)
        skill(agent/'skills/current/ok','current')
        try:
            put(agent/'settings.json',pack(dict(skills=['-skills/archive'])))
            with self.rpc('--no-session',script={}) as c:
                self.assertEqual(names(c),['skill:ok'])
                put(agent/'settings.json',pack(dict(skills=['!skills/**','+skills/current/ok'])))
                c.call('rho_reload');self.assertEqual(names(c),['skill:ok'])
                put(agent/'settings.json',pack(dict(skills=['-skills/archive','+skills/archive/keep'])))
                c.call('rho_reload');self.assertEqual(names(c),['skill:ok'])
        finally:archive.chmod(0o700)

    def test_reload_shared_skill_root_marker_cannot_shadow_sibling_skills(self):
        self.resource_home();base=self.wd/'.agents/skills'
        skill(base,'not a child');skill(base/'valid','valid child')
        with self.rpc('--no-session','-a',script={}) as c:
            self.assertEqual(names(c),['skill:valid']);self.assertEqual(c.call('rho_reload')['count'],1)

    def test_reload_rpc_repeated_invalid_resources_do_not_require_a_stderr_consumer(self):
        agent=self.resource_home();file=put(agent/'prompts'/('x'*210+'.md'),'not public')
        with sp.Popen([self.app,'--mode','rpc','--no-session'],cwd=self.wd,env=self.env,
                      stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            from rpc_cases import Client
            c=Client(proc)
            try:
                self.assertEqual(len(names(c)),1);file.chmod(0o660)
                for _ in range(240):self.assertEqual(c.call('rho_reload',ok=False),'InvalidTemplateFile')
                file.chmod(0o600);self.assertEqual(c.call('rho_reload')['count'],1)
                c.finish();self.assertFalse(proc.stderr.read())
            finally:
                if proc.poll() is None:proc.kill()

    def test_reload_invalid_path_settings_do_not_commit(self):
        agent=self.resource_home();settings=put(agent/'settings.json',pack(dict(prompts=['-prompts/old.md'])))
        before=settings.read_bytes()
        for entry in ('../outside','agent/private.md','/absolute','!skills/*/SKILL.md'):
            self.assertIn('settings',self.manage('--set-settings',pack(dict(prompts=[entry])),fail=True))
            self.assertEqual(settings.read_bytes(),before)
        self.assertIn('settings',self.manage('--approve','--set-project-settings',pack(dict(skills=['../../unsafe'])),fail=True))
        self.assertFalse((self.wd/'.rho/settings.json').exists())

    def test_reload_initially_empty_read_map_and_multiple_replacements(self):
        agent=self.resource_home();file=agent/'skills/demo/SKILL.md';calls=[]
        for n in range(6):calls.extend([batch(('read',dict(path=str(file)))),answer('ok')])
        with self.rpc('--no-session',script=dict(responses=calls)) as c:
            self.assertEqual(names(c),[])
            for n in range(6):
                if n%2==0:skill(file.parent,'doc-'+str(n))
                else:file.unlink()
                c.call('rho_reload');ask(c,'request-'+str(n))
                last=[m for m in c.call('get_messages')['messages'] if m['role']=='toolResult'][-1]
                self.assertIn('doc-'+str(n) if n%2==0 else 'OutsideWorktree',pack(last))
        req=[r['body'] for r in c.trace if r['type']=='request'];self.assertEqual(len(req),12)
        for n in range(6):self.assertEqual('skill>' in req[2*n]['messages'][0]['content'],n%2==0)
        self.assertFalse(self.logs())
