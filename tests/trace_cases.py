"""Only the offline replay host opts in to the in-memory observer."""
import json
import subprocess as sp
import tempfile
from contract import batch,pack,stream


def capture(app,work,env,responses,*,observe=True,**settings):
    script=work/'observer-fixture.json'
    script.write_text(pack(dict(responses=responses,**settings)))
    env=dict(env,RHO_TEST_SCRIPT=str(script),OPENAI_API_KEY='fixture-secret-credential')
    with tempfile.TemporaryFile() as log:
        if observe:env['RHO_TEST_SPANS_FD']=str(log.fileno())
        p=sp.run([app,'--no-session','--model','fixture-secret-model','--system-prompt','fixture-secret-system','-p','fixture-secret-input'],
                 cwd=work,env=env,pass_fds=(log.fileno(),),stdin=sp.DEVNULL,capture_output=True,timeout=10)
        log.seek(0);raw=log.read()
    assert bool(raw)==observe and b'fixture-secret' not in raw and str(work).encode() not in raw
    return (p.returncode,p.stdout,p.stderr),json.loads(raw) if observe else None


class TraceCases:
    def test_observation_matches_noop_for_read_tool_errors_truncation_cancellation_and_eof(self):
        name='fixture-secret-path';(self.wd/name).write_text('fixture-secret-file')
        text=stream([dict(content='fixture-secret-reply')])
        for responses,opts,expected in [
            ([batch(('read',dict(path=name)),('fixture-secret-tool',{})),text],{},['stop','toolUse','ok','error','stop']),
            ([stream([dict(content='fixture-secret-text')],'length')],{},['length','length']),
            ([text],dict(cancel_on_request=1),['aborted','aborted']),
            ([stream([dict(content='fixture-secret-partial')],None)],{},['error','error']),
            (['data: {"error":{"message":"fixture-secret-failure"}}\n\n'],{},['error','error']),
        ]:
            plain,_=capture(self.replay_app,self.wd,self.env,responses,observe=False,**opts)
            result,snap=capture(self.replay_app,self.wd,self.env,responses,**opts)
            self.assertEqual(plain,result)
            self.assertEqual(snap['dropped'],0)
            rows=snap['spans']
            self.assertEqual([r['status'] for r in rows],expected)
            self.assertEqual([r['parent'] for r in rows],[0]+[1]*(len(rows)-1))
            self.assertEqual(sum(r['kind']=='request' for r in rows),len(responses))
            for r in rows:
                self.assertGreaterEqual(r['durationMs'],r.get('firstMs',0))
                if r['kind']!='request':self.assertNotIn('meter',r)
            if len(responses)>1:
                self.assertEqual(result,(0,b'fixture-secret-reply\n',b''))
                self.assertEqual([r['kind'] for r in rows],['run','request','tool','tool','request'])
                self.assertEqual([r['meter']['total'] for r in rows if 'meter' in r],[12,12])
        self.assertFalse((self.wd.parent/'.rho').exists())

    def test_observation_block_capacity_never_stops_stream_or_changes_response(self):
        # 256 blocks in the first message fill the recorder before the next turn.
        deltas=[dict(reasoning_content='月',content='😺') for _ in range(127)]
        calls=[dict(index=0,id='a',function=dict(name='read',arguments=pack(dict(path='absent'))))]
        responses=[stream([*deltas,dict(reasoning_content='p',tool_calls=calls)],'tool_calls'),stream([dict(content='ok')])]
        plain,_=capture(self.replay_app,self.wd,self.env,responses,observe=False)
        result,snap=capture(self.replay_app,self.wd,self.env,responses)
        self.assertEqual(plain,result);self.assertEqual(result[0],0,result[2])
        self.assertEqual(len(snap['blocks']),256)
        self.assertEqual(snap['dropped'],1)
        self.assertEqual(snap['spans'][-1]['status'],'stop')
        self.assertEqual(snap['spans'][-1]['meter']['total'],12)
