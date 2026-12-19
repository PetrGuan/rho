"""Frozen data-only command resources, synthetic project/agent roots and actual prompt paths."""
import os
import subprocess as sp
from contract import Server,batch,pack,stream
from instruction_cases import put
from fork_cases import ask


def skill(directory,body,name=None,description='Use for examples',manual=False):
    fields=('name: '+name+'\n' if name else '')+'description: '+description+'\n'
    if manual:fields+='disable-model-invocation: true\n'
    return put(directory/'SKILL.md','---\n'+fields+'---\n'+body+'\n')


def messages(client):return [m['content'][0]['text'] for m in client.call('get_messages')['messages'] if m['role']=='user']


class ResourceCases:
    def resource_home(self):
        agent=self.user_home();agent.mkdir(parents=True,mode=0o700);return agent

    def test_resource_scopes_precedence_declaration_order_and_disable_flags(self):
        agent=self.resource_home();project=self.wd/'.rho'
        one=put(agent/'prompts'/'one.md','---\ndescription: first template\n---\nuser: $1')
        put(agent/'prompts/sub/nested.md','ignored');put(project/'prompts'/'one.md','project: $1');put(project/'prompts'/'two.md','second: $@')
        a=skill(agent/'skills'/'alpha','ALPHA-BODY');skill(a.parent/'child','not a separate skill')
        skill(agent/'skills'/'.private','hidden');skill(agent/'skills'/'node_modules'/'package','ignored')
        skill(project/'skills'/'beta','BETA-BODY');skill(project/'skills'/'alpha','project conflict')
        with self.rpc('--no-session',script={}) as c:
            commands=c.call('get_commands')['commands']
            self.assertEqual([item['name'] for item in commands],['one','skill:alpha'])
            self.assertEqual(commands[0],dict(name='one',source='prompt',description='first template',sourceInfo=dict(path=str(one),source='local',origin='top-level',scope='user',baseDir=str(one.parent))))
            self.assertNotIn('ALPHA-BODY',pack(commands));self.assertNotIn('user: $1',pack(commands))
        with self.rpc('--no-session','-a','-nc',script={},stderr=b'ResourceCollision') as c:
            commands=c.call('get_commands')['commands']
            self.assertEqual([x['name'] for x in commands],['one','two','skill:alpha','skill:beta'])
            self.assertEqual([x['sourceInfo']['scope'] for x in commands],['user','project','user','project'])
            c.call('steer',message='/one A');c.call('follow_up',message='/two B')
            self.assertEqual(c.call('clear_queue'),dict(steering=['user: A'],followUp=['second: B']))
        self.assertEqual(c.errors.count(b'ResourceCollision'),2)
        self.manage('--trust-project','yes')
        for flags,names in ((['-na'],['one','skill:alpha']),(['-ns'],['one','two']),(['--no-prompt-templates'],['skill:alpha','skill:beta']),(['-np','--no-skills'],[])):
            with self.rpc(*flags,script={},stderr=b'ResourceCollision' if flags[0] in ('-ns','--no-prompt-templates') else b'') as c:
                self.assertEqual([cmd['name'] for cmd in c.call('get_commands')['commands']],names)
        self.assertFalse(self.logs())

    def test_resource_handler_then_skill_then_template_once_and_preserve_images(self):
        agent=self.resource_home();file=skill(agent/'skills'/'physical','/wrap $1 $ARGUMENTS',name='declared')
        put(agent/'skills'/'declared'/'notes.md','DO NOT INFER')
        for name,body in [('handled','do not send'),('wrap','<$1> $@'),('refer','/skill:declared $1'),('rewrite','should not expand twice')]:
            put(agent/'prompts'/(name+'.md'),body)
        image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=')
        script=dict(rpc_hooks=True,responses=[stream([dict(content='ok')])]*4)
        with self.rpc('--no-session',script=script,stderr=b'SkillDirectoryNameMismatch') as c:
            self.assertEqual(c.call('prompt',message='/handled'),dict(disposition='handled'))
            self.assertFalse(c.call('get_messages')['messages'])
            c.call('prompt',message='/rewrite /skill:declared  arg\nwith\ttabs ',images=[image]);c.until('agent_settled')
            ask(c,'/rewrite /wrap "a b" $1');ask(c,'/refer arg')
            c.call('prompt',message='/rewrite /refer literal',expandPromptTemplates=False);c.until('agent_settled')
            self.assertEqual(c.call('prompt',message='x',expandPromptTemplates=0,ok=False),'InvalidExpansionOption')
            users=[m for m in c.call('get_messages')['messages'] if m['role']=='user']
            self.assertEqual(users[0]['content'][1],image)
            expected=f'<skill name="declared" location="{file}">\nReferences are relative to {file.parent}.\n\n/wrap $1 $ARGUMENTS\n</skill>\n\narg\nwith\ttabs'
            self.assertEqual(messages(c),[expected,'<a b> a b $1','/skill:declared arg','/refer literal'])
            c.call('steer',message='/skill:physical');c.call('follow_up',message='/skill:declared off',expandPromptTemplates=False)
            self.assertEqual(c.call('clear_queue'),dict(steering=['/skill:physical'],followUp=['/skill:declared off']))
        requests=[r['body'] for r in c.trace if r['type']=='request'];self.assertEqual(len(requests),4)
        self.assertNotIn('DO NOT INFER',pack(requests));self.assertEqual(requests[0]['messages'][-1]['content'][0]['text'],expected)
        self.assertIn(str(file).encode(),c.errors)

    def test_resource_registered_read_only_snapshot_not_a_directory_grant(self):
        agent=self.resource_home();path=skill(agent/'skills'/'demo','registered instructions',description='"use <A> & B"')
        other=put(path.parent/'sibling.txt','not registered');hidden=skill(agent/'skills'/'hidden','explicit only',manual=True)
        ops=batch(('read',dict(path=str(path),offset=4,limit=1)),('read',dict(path=str(other))),('read',dict(path=str(hidden))))
        with self.rpc('--no-session',script=dict(responses=[ops,stream([dict(content='done')]),stream([dict(content='explicit')])])) as c:
            cmds=c.call('get_commands')['commands'];self.assertEqual([x['name'] for x in cmds],['skill:demo','skill:hidden'])
            path.unlink();path.symlink_to(other)
            ask(c,'work');ask(c,'/skill:hidden text')
            self.assertIn('explicit only',messages(c)[1]);self.assertIn('hidden',messages(c)[1])
        requests=[r['body'] for r in c.trace if r['type']=='request'];system=requests[0]['messages'][0]['content']
        self.assertIn('use &lt;A&gt; &amp; B',system);self.assertIn(str(path),system)
        for secret in ('registered instructions','explicit only',str(hidden)):self.assertNotIn(secret,system)
        self.assertNotIn('not registered',pack(requests))
        self.assertEqual([m['content'] for m in requests[1]['messages'] if m['role']=='tool'],['registered instructions\n\n[1 more lines in file. Use offset=5 to continue.]','OutsideWorktree','OutsideWorktree'])
        self.assertFalse(self.logs())

    def test_resource_explicit_paths_and_disabled_discovery_across_text_json_rpc(self):
        agent=self.resource_home();put(agent/'prompts'/'test.md','default')
        skill(agent/'skills'/'hidden','not selected')
        template=put(self.wd/'manual'/'test.md',b'\xef\xbb\xbf---\r\ndescription: title\r\n---\r\nHello, $1\r\n${2:-default}\r\n')
        command=skill(self.wd/'manual'/'visible','/test $@')
        flags=['--no-session','--no-tools','-np','-ns','--skill',str(command.parent),'--prompt-template','manual/test.md','--prompt-template',str(template)]
        for mode in ('text','json'):
            p,req,events=self.replay([stream([dict(content='done')])]*2,[*flags,'--mode',mode,'-p','/test "a b" ""','/skill:visible today'])
            self.assertEqual((p.returncode,p.stderr),(0,b''));self.assertEqual(len(req),2)
            self.assertEqual(req[0]['messages'][-1]['content'][0]['text'],'Hello, a b\ndefault')
            self.assertNotIn('<available_skills>',pack(req));self.assertNotIn('not selected',pack(req))
            self.assertIn('/test $@\n</skill>\n\ntoday',req[1]['messages'][-1]['content'][0]['text'])
        with self.rpc(*flags,script={}) as c:
            commands=c.call('get_commands')['commands'];self.assertEqual([x['name'] for x in commands],['test','skill:visible'])
            self.assertTrue(all(x['sourceInfo']['scope']=='temporary' for x in commands))
        self.assertFalse(self.logs())

    def test_resource_rejected_metadata_and_unsafe_entries_cannot_expose_private_contents(self):
        agent=self.resource_home();root=agent/'skills'
        put(root/'missing'/'SKILL.md','---\nname: empty\n---\nsecret metadata')
        put(root/'broken'/'SKILL.md','---\ndescription: ok\ndisable-model-invocation: maybe\n---\nsecret metadata')
        put(root/'invalid'/'SKILL.md','---\nname: ../../never\ndescription: demo\n---\nsecret metadata')
        outside=put(agent/'sibling.md','---\ndescription: not public\n---\nsecret metadata')
        (root/'link.md').symlink_to(outside);(root/'sub').symlink_to(agent,target_is_directory=True)
        os.mkfifo(root/'pipe.md')
        with self.rpc(script={},stderr=b'InvalidFrontmatter') as c:
            self.assertEqual(c.call('get_commands'),dict(commands=[]))
        self.assertNotIn(b'secret metadata',c.errors);self.assertIn(b'MissingSkillDescription',c.errors);self.assertIn(b'UnsafeResource',c.errors)
        self.assertIn('InvalidResourcePath',self.manage('--skill',str(root/'link.md'),'--mode','rpc',fail=True))
        self.assertIn('ResourceNotFound',self.manage('--prompt-template',str(self.wd/'missing.md'),'--mode','rpc',fail=True))
        for flag,hint in (('--skill','--no-skills'),('--prompt-template','--no-prompt-templates')):
            error=self.manage(flag,'a/../b.md','--mode','rpc',fail=True)
            self.assertIn(hint,error);self.assertNotIn('AGENTS.md',error)
        self.assertFalse(self.logs())

    def test_resource_rpc_rejects_amplified_template_before_queuing_or_requesting(self):
        agent=self.resource_home();put(agent/'prompts'/'many.md','$1'*100)
        with self.rpc(script=dict(responses=[stream([dict(content='ok')])])) as c:
            huge='/many '+'x'*100000
            for kind in ('prompt','steer','follow_up'):self.assertEqual(c.call(kind,message=huge,ok=False),'LimitExceeded')
            self.assertFalse(self.logs());self.assertEqual(c.call('get_state')['pendingMessageCount'],0)
            ask(c,'plain')
        self.assertEqual(sum(r['type']=='request' for r in c.trace),1)

    def test_resource_loopback_never_interprets_expansion_as_a_command_or_scans_ignored_skills(self):
        agent=self.resource_home();root=agent/'skills'
        put(root/'.ignore','unlisted/\n');skill(root/'unlisted','not public')
        put(agent/'prompts'/'only.md','/skill:unlisted $ARGUMENTS')
        with Server([stream([dict(content='ok')])]) as peer:
            p=sp.run([self.app,'--no-session','--model','m','--base-url',peer.url,'-p','/only "a b"'],
                     cwd=self.wd,env=self.env,stdin=sp.DEVNULL,capture_output=True,timeout=6)
            self.assertEqual((p.returncode,p.stdout),(0,b'ok\n'));self.assertIn(b'UnsupportedResourceIgnore',p.stderr)
            req,=peer.requests;self.assertNotIn('<available_skills>',pack(req));self.assertNotIn('not public',pack(req))
            self.assertEqual(req['messages'][-1]['content'][0]['text'],'/skill:unlisted a b')
        self.assertFalse(self.logs())

    def test_resource_rpc_expanded_message_envelope_and_unreplyable_id_are_rejected_before_dispatch(self):
        agent=self.resource_home();put(agent/'prompts'/'expand.md','$1'*8)
        with self.rpc('--no-session',script=dict(responses=[stream([dict(content='ok')])])) as c:
            c.call('steer',message='saved')
            text='/expand '+'a'*1048575
            self.assertEqual(c.call('prompt',message=text,ok=False),'LimitExceeded')
            self.assertEqual(c.call('steer',message=text,ok=False),'LimitExceeded')
            c.write(pack(dict(id='x'*(8388608-40),type='clear_queue')).encode()+b'\n')
            error=c.until('response');self.assertNotIn('id',error);self.assertEqual(error['error'],'Invalid id')
            self.assertEqual(c.call('clear_queue'),dict(steering=['saved'],followUp=[]))
            self.assertFalse(any(e['type']=='agent_start' for e in c.seen));ask(c,'plain')
        self.assertEqual(sum(e['type']=='request' for e in c.trace),1)

    def test_resource_rpc_checks_disposition_token_budget_before_input_hook_or_start(self):
        with self.rpc('--no-session',script=dict(rpc_hooks=True,responses=[stream([dict(content='ok')])])) as c:
            for ch,text in (('\n','/shutdown'),('\t','prompt')):
                reply=c.until('response',c.send('prompt',id=ch*131060,message=text))
                self.assertEqual((reply['success'],reply.get('error')),(False,'LimitExceeded'))
            self.assertEqual(c.call('get_state')['messageCount'],0)
            ask(c,'safe')
        self.assertEqual(sum(e['type']=='request' for e in c.trace),1)

    def test_resource_rpc_combined_queue_token_limit_returns_after_clear(self):
        text='\n'*70000
        with self.rpc('--no-session',script={}) as c:
            c.call('steer',message=text)
            self.assertEqual(c.call('follow_up',message=text,ok=False),'LimitExceeded')
            self.assertEqual(c.call('clear_queue'),dict(steering=[text],followUp=[]))
            c.call('follow_up',message=text)
            self.assertEqual(c.call('clear_queue'),dict(steering=[],followUp=[text]))
            self.assertEqual(c.call('get_state')['pendingMessageCount'],0)

    def test_resource_queue_always_fits_a_native_clear_reply_at_byte_and_token_edges(self):
        for text in ('a'*(4194304-32),'\n'*65528):
            with self.rpc('--no-session',script={}) as c:
                c.call('steer',message=text)
                self.assertEqual(c.call('follow_up',message=text,ok=False),'LimitExceeded')
                data=c.call('clear_queue',id='req_18446744073709551615')
                self.assertTrue(data==dict(steering=[text],followUp=[]))
                self.assertEqual(c.call('get_state')['pendingMessageCount'],0)

    def test_resource_rpc_limits_encoded_queue_and_clear_reply_before_mutation(self):
        agent=self.resource_home();put(agent/'prompts'/'repeat.md','$1'*50)
        with self.rpc('--no-session',script={}) as c:
            def repeated(n):return '/repeat '+"'"+'"'*n+"'"
            c.call('steer',message='A')
            self.assertEqual(c.call('follow_up',message=repeated(90000),ok=False),'LimitExceeded')
            self.assertEqual(c.call('follow_up',message=repeated(12000),ok=False),'LimitExceeded')
            self.assertEqual(c.call('get_state')['pendingMessageCount'],1)
            plain='/repeat '+'a'*90000
            c.call('follow_up',message=plain)
            self.assertEqual(c.call('steer',message=plain,ok=False),'LimitExceeded')
            self.assertEqual(c.call('clear_queue',id='id'*2200000,ok=False),'LimitExceeded')
            self.assertEqual(c.call('get_state')['pendingMessageCount'],2)
            removed=c.call('clear_queue');self.assertEqual(removed['steering'],['A'])
            self.assertTrue(removed['followUp']==['a'*4500000]);self.assertEqual(c.call('get_state')['pendingMessageCount'],0)
            self.assertTrue(all(len(pack(e).encode())<=8388608 for e in c.seen))

    def test_resource_disabled_skill_commands_keep_model_visibility_separate(self):
        agent=self.resource_home();path=skill(agent/'skills'/'demo','explicit body')
        self.manage('--approve','--set-project-settings',pack(dict(enableSkillCommands=True)))
        for setting in (dict(enableSkillCommands=False),dict(skills=dict(enableSkillCommands=False)),dict(skills=dict(enableSkillCommands=False,futureOption=True))):
            put(agent/'settings.json',pack(setting))
            with self.rpc('--no-session','--approve',script=dict(responses=[stream([dict(content='ok')])])) as c:
                self.assertEqual(c.call('get_commands')['commands'],[])
                ask(c,'/skill:demo unchanged');self.assertEqual(messages(c),['/skill:demo unchanged'])
            req,=[e['body'] for e in c.trace if e['type']=='request']
            self.assertIn(str(path),req['messages'][0]['content']);self.assertNotIn('explicit body',pack(req))
        self.assertIn('settings',self.manage('--set-settings','{"enableSkillCommands":1}',fail=True))
        put(agent/'settings.json',pack(dict(skills=dict(enableSkillCommands='no',unknown=True))))
        self.assertIn('settings',self.manage('--mode','rpc',fail=True))

    def test_resource_empty_expansion_requires_an_image_even_after_rewrite(self):
        agent=self.resource_home();put(agent/'prompts'/'empty.md','$1')
        with self.rpc(script=dict(rpc_hooks=True,responses=[stream([dict(content='ok')])])) as c:
            for kind in ('prompt','steer','follow_up'):
                self.assertEqual(c.call(kind,message='/rewrite /empty',ok=False),'MissingPrompt')
            self.assertEqual(c.call('get_state')['pendingMessageCount'],0);self.assertFalse(self.logs())
            image=dict(type='image',mimeType='image/png',data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=')
            c.call('prompt',message='/empty',images=[image]);c.until('agent_settled')
        req,=[e['body'] for e in c.trace if e['type']=='request'];self.assertIn(image['data'],pack(req))
        p,req,_=self.replay([],['--no-session','-p','/empty']);self.assertEqual((p.returncode,len(req)),(1,0));self.assertIn(b'prompt',p.stderr)

    def test_resource_skill_marker_link_does_not_hide_real_children(self):
        agent=self.resource_home();base=agent/'skills'/'group';skill(base/'child','valid')
        (base/'SKILL.md').symlink_to('child/SKILL.md')
        with self.rpc(script={},stderr=b'UnsafeResource') as c:
            self.assertEqual([cmd['name'] for cmd in c.call('get_commands')['commands']],['skill:child'])

    def test_resource_unreadable_template_diagnostic_is_actionable_and_body_free(self):
        agent=self.resource_home();file=put(agent/'prompts'/'unsafe.md','not public');file.chmod(0o660)
        for i in range(80):put(agent/'prompts'/f'bad-{i}.md','---\ndescription: *alias\n---\nnot public')
        error=self.manage('--mode','rpc',fail=True)
        self.assertIn('--no-prompt-templates',error);self.assertIn('unsafe.md',error)
        self.assertNotIn('--no-context-files',error);self.assertNotIn('not public',error)
        self.assertEqual(self.manage('-np','--mode','rpc'),'')

    def test_resource_expanded_queue_is_frozen_and_does_not_dispatch_inserted_commands(self):
        agent=self.resource_home();template=put(agent/'prompts'/'fmt.md','/handled $@')
        with self.rpc('--no-session',script=dict(rpc_hooks=True,responses=[stream([dict(content='ok')])]*2)) as c:
            c.call('follow_up',message='/fmt aaa');put(template,'changed');ask(c,'first')
            self.assertEqual(messages(c),['first','/handled aaa'])
            self.assertEqual(c.call('get_state')['pendingMessageCount'],0)
        self.assertEqual(sum(r['type']=='request' for r in c.trace),2)
        with self.rpc('--no-session',script={}) as c:
            c.call('steer',message='/fmt aaa');self.assertEqual(c.call('clear_queue')['steering'],['changed'])
