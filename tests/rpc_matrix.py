"""Record Rho's public JSONL exchange for every command in the pinned Pi surface."""
import json
from pathlib import Path
import subprocess as sp
import sys
import tempfile

from check_rpc import ROOT,matrix
from context_cases import compact,edit,message
from contract import PI_SHA,Server,isolated,pack,stream
from rpc_cases import Client

SAMPLES=ROOT/'docs/rpc-examples.json'


def comparable(value):
    # JSON object order is not a contract. Array order and JSON types are.
    return json.dumps(value,ensure_ascii=False,sort_keys=True,separators=(',',':'))


def canonical(value,work,log=None):
    """Keep all fields, call IDs, order and references. Only normalize time, private paths and session headers."""
    if isinstance(value,list): return [canonical(v,work,log) for v in value]
    if isinstance(value,dict):
        result={}
        for key,v in value.items():
            if key in ('timestamp','durationMs'):
                if isinstance(v,str): result[key]='1970-01-01T00:00:00.000Z'
                else:
                    assert type(v)==int and v>=0
                    result[key]=0
            elif key=='id' and value.get('type')=='session': result[key]='$SESSION_ID'
            elif key=='path' and log is not None and v==str(log.parents[2]/'exports/sample.html'):
                result[key]='$EXPORT_FILE'
            elif key=='sessionFile' and log is not None:
                assert v==str(log)
                result[key]='$SOURCE_LOG'
            else:result[key]=canonical(v,work,log)
        return result
    if isinstance(value,str):return value.replace(str(work),'$WORK')
    return value


def capture(app):
    statuses=matrix(); samples={}
    with tempfile.TemporaryDirectory() as tmp:
        home=Path(tmp).resolve();env=isolated(home)
        # System prompt estimates include cwd. Fix its UTF-16 length, not the measured usage.
        work=home/('w'*(191-len(str(home).encode('utf-16-le'))//2));work.mkdir(mode=0o700)
        assert len(str(work).encode('utf-16-le'))==384
        sp.run([app,'--set-settings',pack(dict(compaction=dict(keepRecentTokens=1)))],cwd=work,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=6,check=True)
        models=home/'.rho/agent/models.json'
        models.write_text(pack(dict(providers=dict(local=dict(models=[dict(id='mock'),dict(id='other')])))));models.chmod(0o600)
        rows=[message('first',None,'user','summarized'),message('keep','first','user','original'),
              dict(compact('cp','keep','keep','handoff'),systemMessage=None),edit('fix','cp','keep','replacement'),
              message('last','fix','assistant','prior answer',provider='local',model='mock',stopReason='stop')]
        header=dict(type='session',version=3,id='source',cwd=str(work))
        source=work/'source.jsonl'
        source.write_text('\n'.join(map(pack,[header,*rows]))+'\n')
        imported=sp.run([app,'--import-session',source],cwd=work,env=env,stdin=sp.DEVNULL,capture_output=True,timeout=6)
        assert (imported.returncode,imported.stdout,imported.stderr)==(0,b'source\n',b'')
        log,=home.glob('.rho/agent/sessions/*/source.jsonl')
        with Server([stream([dict(content='prefix')]),stream([dict(content='ok')])]) as peer, sp.Popen(
                [app,'--mode','rpc','--session','source','--model','mock','--models','mock,other:high','--base-url',peer.url,'--no-tools'],
                cwd=work,env=env,stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.PIPE) as proc:
            c=Client(proc)
            def command(kind,until=None,**fields):
                assert kind in statuses and kind not in samples
                start=len(c.seen);request=dict(type=kind,id='sample-'+kind,**fields)
                c.write(pack(request).encode()+b'\n')
                ack=c.until('response',request['id'])
                assert ack['command']==kind and ack['success']==(statuses[kind]!='否'),ack
                if until:c.until(until)
                lines=c.seen[start:]
                if statuses[kind]=='否':
                    assert len(lines)==1 and ack['error']=='Unsupported RPC command',lines
                samples[kind]=dict(stdin=request,stdout=lines)
                return ack.get('data')
            try:
                assert command('get_state')['sessionId']=='source'
                stats=command('get_session_stats')
                assert stats['sessionId']=='source' and stats['totalMessages']==3 and stats['cost'] is None
                assert stats['contextUsage']['tokens'] is None
                assert command('get_entries',since='first')==dict(entries=rows[1:],leafId='last')
                assert command('get_tree')['leafId']=='last'
                projected=command('get_messages')['messages']
                assert projected[0]['summary']=='handoff' and projected[1]['content'][0]['text']=='replacement'
                assert command('get_last_assistant_text')==dict(text='prior answer')
                assert command('get_fork_messages')['messages'][-1]==dict(entryId='keep',text='original')
                models=command('get_available_models')['models']
                assert [m['id'] for m in models]==['mock','other']
                assert command('set_model',provider='local',modelId='other')==models[1]
                assert command('cycle_model')==dict(model=models[0],thinkingLevel='off',isScoped=True)
                command('get_commands');command('get_available_thinking_levels')
                command('set_thinking_level',level='low');command('cycle_thinking_level')
                command('set_steering_mode',mode='all');command('set_follow_up_mode',mode='one-at-a-time')
                command('steer','queue_update',message='interrupt')
                command('follow_up','queue_update',message='next')
                assert command('clear_queue')==dict(steering=['interrupt'],followUp=['next'])
                command('abort')
                command('set_auto_retry',enabled=False);command('abort_retry')
                unsupported={'bash':dict(command='touch never',excludeFromContext=True)}
                before=log.read_bytes()
                exported=Path(command('export_html',outputPath='sample.html')['path'])
                assert exported==home/'.rho/agent/exports/sample.html' and 'prior answer' in exported.read_text()
                for name,status in statuses.items():
                    if status=='否':command(name,**unsupported.get(name,{}))
                assert log.read_bytes()==before and not (work/'never').exists() and not peer.requests
                cp=command('compact',customInstructions='preserve decisions')
                assert cp['firstKeptEntryId']=='fix' and cp['summary'].endswith('prefix') and len(peer.requests)==1
                command('set_session_name',name='sample title')
                assert json.loads(log.read_bytes().splitlines()[-1])['name']=='sample title'
                before=log.read_bytes()
                assert command('clone')==dict(cancelled=False)
                assert log.read_bytes()==before
                child,=[p for p in log.parent.glob('*.jsonl') if p!=log]
                assert json.loads(child.read_bytes().splitlines()[0])['parentSession']==str(log)
                assert command('switch_session',sessionPath='source')==dict(cancelled=False)
                assert command('fork',entryId='keep')==dict(cancelled=False,text='original')
                assert command('new_session')==dict(cancelled=False)
                assert command('prompt','agent_settled',message='inspect')==dict(disposition='started')
                assert len(peer.requests)==2 and not samples['prompt']['stdout'][-1]['aborted']
                assert samples['prompt']['stdout'][1]['type']=='agent_start'
                # Auto usage carries a cwd-dependent context key. Keep the default prompt example deterministic.
                command('set_auto_compaction',enabled=True)
                assert log.read_bytes()==before
                c.write(b'{"id":"unknown","type":"not_a_command"}\n{bad}\n')
                unknown,invalid=c.next(),c.next()
                assert unknown==dict(id='unknown',command='not_a_command',type='response',success=False,error='Unsupported RPC command')
                assert invalid==dict(type='response',command='parse',success=False,error='Invalid JSON command')
                count=len(c.seen);c.finish();assert len(c.seen)==count and not proc.stderr.read()
            finally:
                if proc.poll() is None:proc.kill()
        assert set(samples)==set(statuses)
        return canonical(dict(pi=PI_SHA,commands={name:samples[name] for name in statuses},
                              invalid=[dict(stdin='{"id":"unknown","type":"not_a_command"}',stdout=unknown),
                                       dict(stdin='{bad}',stdout=invalid)]),work,log)


if __name__=='__main__':
    print(json.dumps(capture(Path(sys.argv[1]).resolve()),ensure_ascii=False,indent=2))
