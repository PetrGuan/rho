"""Optional developer differential. Only the reference calculation needs a pinned Pi checkout and Node."""
import argparse
import json
from pathlib import Path
import random
import shutil
import subprocess
import tempfile

from contract import PI_SHA, batch, isolated, pack, stream


REFERENCE = r"""
import { readFileSync } from 'node:fs';
const pi = await import(process.argv[1]);
for (const {source, edits, reject} of JSON.parse(readFileSync(0, 'utf8'))) {
    const bom = source.startsWith('\ufeff') ? '\ufeff' : '';
    const raw = source.slice(bom.length);
    let plan;
    try {
        plan = pi.applyEditsToNormalizedContent(pi.normalizeToLF(raw), edits, 'x');
    } catch (error) {
        if (!reject || !error.message.includes(reject[0])) throw error;
        console.log(JSON.stringify({error: reject[1]}));
        continue;
    }
    if (reject) throw Error('Pi unexpectedly accepted an invalid edit');
    const bytes = bom + pi.applyReplacementsToOriginal(raw, plan.replacements);
    const details = pi.generateEditDiff('x', plan.baseContent, plan.newContent, plan.replacements);
    console.log(JSON.stringify({bytes, details}));
}
"""


def sample(source, pairs, reject=None):
    return dict(source=source, edits=[dict(oldText=x, newText=y) for x,y in pairs], reject=reject)


def cases():
    yield sample('a\rb\nc', [('b','')])
    yield sample('a\rb\nc', [('b','\nB')])
    yield sample('🍏\r\na\r\nb\nc\rd', [('a\nb','x\ry'), ('d','z\nZ')])
    yield sample('a\nb\r\n', [('a\nb','ab')])
    yield sample('ＡＢＣ１２３\ncafe\u0301\n', [('ABC123\ncafé\n','XYZ789\ncoffee\n')])
    yield sample('keep　\r\nＡ，🍏 ‘cafe\u0301’—light  \r\nuntouched  \nend\r',
                 [('A,🍏','月'), ("'café'-",'star'), ('end','last')])
    yield sample('replace me   \nafter   \n', [('replace me\n','after\n')])
    yield sample('\ufeffheader\r\n月\r\nlight\n', [('light','shine'), ('月','日\nSun')])
    yield sample('a\n'+'x\n'*40+'b\n', [('a','AA\nB'), ('b','BB')])
    yield sample('test', [('test','')])
    yield sample('a\n', [('a\n','')])
    yield sample('\n', [('\n','')])
    yield sample('a\nb\nc', [('a\n',''), ('b\n','')])
    yield sample('A\nB\nC', [('A\n','a'), ('B','b')])
    yield sample('x target y\nＡ\n', [('target ','T-'), ('A','B')])
    yield sample('ab\ncd\nef', [('ab\nc','AB\nc'), ('ef','EF')])
    yield sample('abc', [('a','A'), ('A','b')], ('Could not find', 'OldTextNotFound'))
    yield sample('abc abc', [('abc','x')], ('occurrences', 'AmbiguousOldText'))
    yield sample('a-b\na—b', [('a-b','x')], ('occurrences', 'AmbiguousOldText'))
    yield sample('abc', [('ab','a'),('bc','b')], ('overlap', 'OverlappingEdits'))
    yield sample('foo', [('foo','foo')], ('No changes', 'NoChange'))
    rng = random.Random(20261219)
    for _ in range(1000):
        total = rng.randrange(1, 60)
        seq, pairs = [], []
        for i in range(total):
            mark = f'<{i}>'
            prefix = rng.choice(['💡','你，','foo ',''])
            suffix = rng.choice(['!', '’', '   ', '', '', ''])
            eol = rng.choice(['\r','\n','\r\n'] + ([''] if i == total-1 else []))
            line = prefix + mark + suffix + eol
            seq.append(line)
            if rng.random() < .14:
                replacement = rng.choice([f'[{i}]', f'[{i}]\n🌴', '\n', '', f'[{i}]\r\n'])
                folded = prefix.replace('，', ',') + mark + suffix.replace('’', "'").rstrip() + eol
                pairs.append((rng.choice([mark, mark, line, folded]), replacement))
        rng.shuffle(pairs)
        yield sample(('\ufeff' if rng.random()<.5 else '') + ''.join(seq), pairs or [('<0>', 'z\nZ')])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('pi', type=Path, help='clean Pi checkout with dependencies installed')
    parser.add_argument('replay', type=Path, help='Rho replay executable')
    args = parser.parse_args()
    git = ['git','-C',args.pi]
    assert subprocess.check_output([*git,'rev-parse','HEAD'], text=True).strip() == PI_SHA
    assert not subprocess.check_output([*git,'status','--porcelain','--untracked-files=no'])
    source = args.pi.resolve()/'packages/coding-agent/src/core/tools/edit-diff.ts'
    samples = list(cases())
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp).resolve()
        work = home/'project'
        work.mkdir(mode=0o700)
        env = isolated(home)
        node = [shutil.which('node'),'--input-type=module','-e',REFERENCE,source.as_uri()]
        output = subprocess.check_output(node, input=pack(samples).encode(), cwd=work, env=env, timeout=30)
        expected = [json.loads(line) for line in output.split(b'\n') if line]
        assert len(samples) == len(expected)
        script = work/'script'
        env['RHO_TEST_SCRIPT'] = str(script)
        cmd = [args.replay.resolve(), '--no-session', '--allow-effects', 'write', '--mode', 'json', '-p', 'edit']
        for i, (case, ref) in enumerate(zip(samples, expected)):
            (work/'x').write_bytes(case['source'].encode())
            call = batch(('edit', dict(path='x', edits=case['edits'])))
            script.write_text(pack(dict(responses=[call,stream([dict(content='ok')])])))
            raw = subprocess.check_output(cmd, cwd=work, input=b'', env=env, timeout=6)
            events = [json.loads(line) for line in raw.split(b'\n') if line]
            end, = [e for e in events if e['type']=='tool_execution_end']
            assert end['isError'] == ('error' in ref), (i, end)
            assert (work/'x').read_bytes() == ref.get('bytes',case['source']).encode(), i
            if end['isError']:
                assert end['result']['content'][0]['text'] == ref['error'], (i, end)
            else:
                assert end['result']['details'] == ref['details'], (i, case, end, ref)
        errors = sum('error' in r for r in expected)
        print(f'{PI_SHA}: {len(expected)-errors} byte- and diff-identical edits, {errors} matching rejections')


if __name__ == '__main__':
    main()
