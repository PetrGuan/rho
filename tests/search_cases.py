"""File search tests use only a temporary tree and explicitly selected installed tools."""
from pathlib import Path
import shutil
import tempfile
import unittest

from contract import CASES, batch


class SearchCases:
    def search(self, kind, path='tree', **args):
        if kind != 'ls':
            binary = shutil.which('rg' if kind == 'grep' else 'fd')
            if binary is None:
                self.skipTest(f'optional {kind} executable not installed')
            self.env['PATH'] = str(Path(binary).resolve().parent)
        reply = batch((kind, dict(path=str(path), **args)))
        p, req, events = self.replay([reply, CASES['read'][1]], ['-t',kind,'-p','inspect'])
        self.assertEqual((p.returncode,len(req)), (0,2), p.stderr)
        self.assertEqual([t['function']['name'] for t in req[0]['tools']],[kind])
        result, = [e for e in events if e['type']=='tool_execution_end']
        text = result['result']['content'][0]['text']
        self.assertEqual(text, req[1]['messages'][-1]['content'])
        return text, result['result'].get('details',{}), result['isError']

    def test_ls_includes_hidden_sorts_and_proves_limits(self):
        d = self.wd/'tree'
        d.mkdir()
        self.assertEqual(self.search('ls'), ('(empty directory)',{},False))
        (d/'Z').touch()
        (d/'dir').mkdir()
        (d/'.hidden').touch()
        self.assertEqual(self.search('ls',limit=3),('.hidden\ndir/\nZ',{},False))
        for limit in (0, -2, 1.5):
            text, details, err = self.search('ls',limit=limit)
            self.assertFalse(err)
            self.assertEqual(details, {'entryLimitReached':1})
            self.assertEqual(text,'.hidden\n\n[1 entries limit reached. Use limit=2 for more]')
        self.assertEqual(self.search('ls',limit=4)[1],{})
        self.assertTrue(self.search('ls',path='tree/Z')[2])
        self.assertTrue(self.search('ls',path='../out')[2])
        self.assertTrue(self.search('ls',path='missing')[2])
        (d/'a\nb').touch()
        (d/'a\\nb').touch()
        (d/'a"b').mkdir()
        text, _, failed = self.search('ls')
        self.assertFalse(failed)
        self.assertIn('"a\\nb"',text.splitlines())
        self.assertIn('"a\\\\nb"',text.splitlines())
        self.assertIn('"a\\"b"/',text.splitlines())

    def test_find_root_relative_glob_smart_case_dotfiles_and_ignores(self):
        root = self.wd/'src/Upper[1]'
        for name in ('src/A.ts','pkg/src/b.ts','.hidden.ts','c.ts','pkg/d.ts'):
            file = root/name
            file.parent.mkdir(exist_ok=True,parents=True)
            file.touch()
        (root/'.gitignore').write_text('c.ts\n')
        (root/'pkg/.gitignore').write_text('d.ts\n')
        for pattern, expected in [('./src/*.ts',['src/A.ts']),('src/a.ts',['src/A.ts']),('src/a.TS',[]),
                                  ('**/src/*.ts',['src/A.ts','pkg/src/b.ts']),('*.ts',['.hidden.ts','src/A.ts','pkg/src/b.ts']),('--help',[])]:
            text, details, err = self.search('find',path=root,pattern=pattern,limit=3)
            self.assertFalse(err,text)
            self.assertEqual(details,{})
            self.assertEqual(sorted(text.splitlines()),sorted(expected or ['No files found matching pattern']))
        text, details, _ = self.search('find',path=root.as_uri(),pattern='*.ts',limit=2)
        self.assertEqual(len(text.split('\n\n')[0].splitlines()),2)
        self.assertEqual(details['resultLimitReached'],2)
        self.assertTrue(self.search('find',path=root,pattern='[')[2])

    def test_grep_counts_extra_matches_as_context_and_preserves_utf16(self):
        d = self.wd/'tree'
        d.mkdir()
        (d/'f').write_text('a\nmatch one\nb\nmatch two\nmatch three\nc\nmatch four\n')
        text, details, err = self.search('grep',pattern='match',limit=2,context=1)
        self.assertFalse(err,text)
        self.assertEqual(text.split('\n\n')[0],'f-1- a\nf:2: match one\nf-3- b\nf:4: match two\nf-5- match three')
        self.assertEqual(details,{'matchLimitReached':2})
        self.assertEqual(self.search('grep',pattern='MATCH',ignoreCase=True,limit=4)[1],{})
        self.assertEqual(self.search('grep',pattern='m.tch',literal=True),('No matches found',{},False))
        self.assertTrue(self.search('grep',pattern='[')[2])
        self.assertTrue(self.search('grep',path='tree/f',pattern='match',glob='[z-a]')[2])
        (d/'utf16').write_bytes('before\rprogress\r\nneedle 中文\r\nafter'.encode('utf-16'))
        self.assertEqual(self.search('grep',path='tree/utf16',pattern='needle',context=1),
                         ('utf16-1- before\rprogress\nutf16:2: needle 中文\nutf16-3- after',{},False))
        (d/'.hidden.txt').write_text('--help\n')
        (d/'.gitignore').write_text('ignore.txt\n')
        (d/'ignore.txt').write_text('--help\n')
        self.assertEqual(self.search('grep',pattern='--help'),('.hidden.txt:1: --help',{},False))
        # Pi forwards --glob, which explicitly overrides matching .gitignore exclusions in rg.
        text, details, err = self.search('grep',pattern='--help',glob='./*.txt')
        self.assertFalse(err or details)
        self.assertEqual(sorted(text.splitlines()),['.hidden.txt:1: --help','ignore.txt:1: --help'])

    def test_grep_maps_multiple_batches_of_checked_descriptors_to_names(self):
        d = self.wd/'tree'
        d.mkdir()
        self.assertTrue(self.search('grep',pattern='[')[2])
        self.assertEqual(self.search('grep',pattern='needle'), ('No matches found',{},False))
        expected = set()
        for i in range(73):
            (d/f'f {i}').write_text(f'needle {i}月')
            expected.add(f'f {i}:1: needle {i}月')
        text, details, failed = self.search('grep',pattern='needle',limit=73)
        self.assertFalse(failed or details, text[:100])
        self.assertEqual(set(text.splitlines()),expected)
        text, details, failed = self.search('grep',pattern='needle',limit=32)
        self.assertFalse(failed)
        self.assertEqual(len(text.split('\n\n')[0].splitlines()),32)
        self.assertEqual(details['matchLimitReached'],32)

    def test_limit_notice_is_inside_the_byte_budget(self):
        d = self.wd/'tree'
        d.mkdir()
        for i in range(257): (d/(f'{i:03}'+('x'*196))).touch()
        text, details, failed = self.search('ls',limit=256)
        self.assertFalse(failed)
        self.assertLessEqual(len(text.encode()),50*1024)
        self.assertEqual(details['entryLimitReached'],256)
        self.assertEqual(details['truncation']['outputLines'],255)
        self.assertEqual(details['truncation']['outputBytes'],len(text.split('\n\n')[0].encode()))

    def test_search_byte_and_match_limits_are_independent(self):
        d = self.wd/'tree'
        d.mkdir()
        for i in range(300):
            (d/(f'{i:03}'+('x'*193)+'.txt')).touch()
        for tool in ('ls','find'):
            args = dict(pattern='*.txt') if tool=='find' else {}
            text, details, err = self.search(tool,limit=300,**args)
            self.assertFalse(err,text[:120])
            self.assertEqual(set(details),{'truncation'})
            self.assertEqual(details['truncation']['totalBytes'],300*201-1)
            self.assertLessEqual(details['truncation']['outputBytes'],50*1024)
        (d/'large').write_text(('match '+('🌊'*350)+'\n')*200)
        text, details, err = self.search('grep',path='tree/large',pattern='match',limit=150)
        self.assertFalse(err,text[:120])
        self.assertEqual(details['matchLimitReached'],150)
        self.assertEqual(details['truncation']['totalLines'],150)
        self.assertTrue(details['linesTruncated'])
        self.assertNotIn('�',text)

    @unittest.skipUnless(shutil.which('rg'), 'optional ripgrep not installed')
    def test_trusted_tool_installed_through_a_directory_link(self):
        with tempfile.TemporaryDirectory() as install:
            real = Path(install).resolve()
            link = real/'opt'
            link.symlink_to(real/'version')
            (real/'version/bin').mkdir(parents=True)
            (real/'version/bin/rg').symlink_to(Path(shutil.which('rg')).resolve())
            self.env['PATH'] = str(link/'bin')
            (self.wd/'x').write_text('needle')
            p, req, _ = self.replay([batch(('grep',dict(path='x',pattern='needle'))),CASES['read'][1]],['-t','grep','-p','find'])
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertEqual(req[1]['messages'][-1]['content'],'x:1: needle')

    def test_linked_path_directory_cannot_source_a_project_selected_binary(self):
        with tempfile.TemporaryDirectory() as install:
            link = Path(install).resolve()/'opt'
            tools = self.wd/'tools'
            tools.mkdir()
            (tools/'rg').symlink_to('/usr/bin/true')
            link.symlink_to(tools)
            for suffix in ('/', '//', '/.'):
                self.env['PATH'] = str(link)+suffix
                p, req, _ = self.replay([CASES['read'][1]],['-t','grep','-p','find'])
                self.assertEqual((p.returncode, req), (1,[]))

    def test_search_refuses_links_and_untrusted_programs(self):
        d = self.wd/'tree'
        d.mkdir()
        (self.wd/'other').write_text('secret')
        (d/'link').symlink_to('../other')
        (d/'alias').symlink_to('..')
        self.assertTrue(self.search('ls',path='tree/alias')[2])
        create = ('write',dict(path='not-created',content='never'))
        check = ('ls',dict(path='tree/alias'))
        p, req, _ = self.replay([batch(create,check),CASES['read'][1]], ['--allow-effects','write','-t','+ls','-p','inspect'])
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual([t['function']['name'] for t in req[0]['tools']],['read','edit','write','ls'])
        self.assertFalse((self.wd/'not-created').exists())
        for kind in ('grep','find'):
            self.assertTrue(self.search(kind,path='tree/alias',pattern='secret')[2])
        self.assertTrue(self.search('grep',path='tree/link',pattern='secret')[2])
        self.assertEqual(self.search('grep',pattern='secret')[0],'No matches found')
        for kind, binary in [('grep','rg'),('find','fd')]:
            fake = d/binary
            fake.write_text('#!/bin/sh\necho bad > marker\n')
            fake.chmod(0o700)
            for path in ('tree',str(d)):
                self.env['PATH'] = path
                p, req, _ = self.replay([CASES['read'][1]], ['-t',kind,'-p','inspect'])
                self.assertEqual((p.returncode,req),(1,[]))
                self.assertIn(b'outside the project',p.stderr)
                self.assertFalse((self.wd/'marker').exists())
            fake.unlink()
            fake.symlink_to('/usr/bin/true')
            p, req, _ = self.replay([CASES['read'][1]], ['-t',kind,'-p','inspect'])
            self.assertEqual((p.returncode,req),(1,[]))
        self.env['PATH'] = ''
        p, req, _ = self.replay([CASES['read'][1]], ['--no-tools','-t','grep,find,ls','-p','inspect'])
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertNotIn('tools',req[0])
