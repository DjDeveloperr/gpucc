"""Tiny CPU-only fixtures for the multi-archive Mesa relinker."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_mesa_relink as relink
import arm64_parity as parity


class MapTest(unittest.TestCase):
    def test_forbid_reference_and_thin_member_fallback(self):
        cwd = Path.cwd()
        lib = dict(original=cwd / 'lib.a', rows=[dict(output='lib.a.p/a.o')],
                   members=[dict(id=3)], names={'gpu': ['3.o']},
                   archives={'gpu': cwd / 'gpu.a', 'reference': cwd / 'reference.a'})
        header = 'Archive member included to satisfy reference by file (symbol)\n\n'
        mapping = header + 'gpu.a(3.o)  main.o (f)\n\nLOAD gpu.a\n'
        def audit(text):
            return relink.audit_map(text, cwd, [lib], 'gpu', [], {}, [])
        self.assertEqual(audit(mapping)['selected'][str(cwd / 'gpu.a')], [3])
        for bad in [mapping + 'LOAD lib.a\n', mapping + 'LOAD reference.a\n',
                    mapping + 'LOAD unlisted.a\n', mapping + 'LOAD hidden.o\n',
                    mapping.replace('3.o', '4.o'), mapping.replace('gpu.a(3.o)', 'lib.a.p/a.o'),
                    mapping.replace('gpu.a(3.o)', 'lib.a(a.o)'), 'LOAD gpu.a\n']:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                audit(bad)


CC = 'aarch64-linux-gnu-gcc'
AR = 'aarch64-linux-gnu-ar'
CXX = 'aarch64-linux-gnu-g++'


@unittest.skipUnless(all(map(shutil.which, [CC, AR, CXX])), 'needs GNU AArch64 cross tools')
class RelinkTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.db = []
        self.args = [sys.executable, relink.__file__, 'result', '--tests', 'main.o',
                     '--support', 'support.a']
        (self.root / 'value.h').write_text('#define VALUE 42\n')
        self.compile('main', 'int f(void); int main(void) { return f() != 42; }')
        self.compile('helper', '#include "value.h"\nint h(void) { return VALUE; }')
        self.run_cmd(AR, 'rcsT', 'support.a', 'helper.o')
        self.archive('first', [('f', 'int g(void); int f(void) { return g(); }'),
                               ('unused', 'int unused(void) { return 0; }')])
        self.archive('second', [('g', '#include "value.h"\nint h(void); int g(void) { return h() + VALUE - 42; }'),
                                ('other', 'int other() { return 0; }', '.cpp')])
        (self.root / 'compile_commands.json').write_text(json.dumps(self.db))

    def run_cmd(self, *cmd):
        subprocess.run(cmd, cwd=self.root, check=True)

    def compile(self, stem, code, ext='.c'):
        source = stem + ext
        (self.root / source).write_text(code)
        args = [CC if ext == '.c' else CXX, '-c', source, '-o', stem + '.o']
        self.run_cmd(*args)
        return dict(directory=str(self.root), file=source, arguments=args)

    def archive(self, name, sources):
        entries = [self.compile(*item) for item in sources]
        self.db.extend(entries)
        folder = self.root / name
        folder.mkdir()
        database = folder / 'db.json'
        report = folder / 'report.jsonl'
        database.write_text(json.dumps(entries))
        rows = []
        for i, entry in enumerate(entries):
            row = parity.capture_one((i, entry), folder, {CC: 'gcc', CXX: 'g++'}, verify=True)
            if row['status'] == 'ready':
                # Simulate retained candidates without running a GPU compiler.
                candidate = folder / f'{i}.o'
                shutil.copyfile(self.root / row['output'], candidate)
                row.update(mode='source', runs=2, status='exact', driver_sha256='1' * 64, diagnostics=[],
                           reference_bytes=candidate.stat().st_size, candidate_bytes=candidate.stat().st_size,
                           source_sha256=row['captured_source_sha256'], unreplayed_errors=[],
                           unreplayed_warnings=[], candidate_sha256=row['reference_sha256'])
            rows.append(row)
        report.write_text(''.join(json.dumps(row) + '\n' for row in reversed(rows)))
        self.run_cmd(AR, 'rcsT', name + '.a', *(r['output'] for r in rows))
        self.args.extend(['--archive', name + '.a', database, report, folder])

    def invoke(self, *args, error=None):
        result = subprocess.run([*self.args, *args], cwd=self.root, capture_output=True, text=True)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_legacy_cpp_exclusion(self):
        report = self.root / 'second/report.jsonl'
        rows = [json.loads(line) for line in report.read_text().splitlines()]
        for row in rows:
            if row['file'] == 'other.cpp':
                row['status'] = 'unsupported-language'
        report.write_text(''.join(json.dumps(row) + '\n' for row in rows))
        self.invoke('--link-only')
        links = json.loads((self.root / 'result/links.json').read_text())
        self.assertEqual(links['archives'][1]['excluded'], ['other.cpp'])

    def test_link_and_selection(self):
        run = shutil.which('qemu-aarch64-static')
        self.invoke(*([] if run else ['--link-only']))
        out = self.root / 'result'
        links = json.loads((out / 'links.json').read_text())
        self.assertEqual(links['archives'][1]['excluded'], [])
        self.assertEqual([r['file'] for r in links['archives'][1]['members']], ['g.c', 'other.cpp'])
        for kind in ('reference', 'gpu'):
            link = links['links'][kind]
            self.assertEqual(list(link['selected'].values()), [[0], [0]])
            self.assertEqual(link['cpu_support'][str(self.root / 'support.a')][0]['object'],
                             str(self.root / 'helper.o'))
            if run:
                self.assertTrue((out / (kind + '.log')).exists())

    @unittest.skipUnless(shutil.which('qemu-aarch64-static'), 'needs QEMU')
    def test_different_output(self):
        self.compile('main', '#include <stdio.h>\nint f(void); int main(void) { printf("%d", f()); }')
        self.compile('different', 'int h(void); int g(void) { return h() + 1; }')
        candidate = self.root / 'second/0.o'
        shutil.copyfile(self.root / 'different.o', candidate)
        report = self.root / 'second/report.jsonl'
        rows = [json.loads(line) for line in report.read_text().splitlines()]
        rows[1].update(status='different', candidate_sha256=parity.digest(candidate.read_bytes()),
                       candidate_bytes=candidate.stat().st_size)
        report.write_text(''.join(json.dumps(row) + '\n' for row in rows))
        self.invoke(error='test output differs')

    def test_changed_header(self):
        (self.root / 'value.h').write_text('#define VALUE 43\n')
        self.invoke('--link-only', error='preprocessed input changed')

    def test_disguised_fallback(self):
        self.compile('copy', 'int g(void) { return 42; }')
        self.run_cmd(AR, 'rcsT', 'support.a', 'copy.o')
        self.invoke('--link-only', error='CPU fallback')

    def test_changed_archive_order(self):
        (self.root / 'first.a').unlink()
        self.run_cmd(AR, 'rcsT', 'first.a', 'unused.o', 'f.o')
        self.invoke('--link-only', error='complete ordered')

    def test_unused_member_still_checked(self):
        (self.root / 'first/1.o').write_bytes(b'bad')
        self.invoke('--link-only', error='gpu object changed')

    def test_inconsistent_control(self):
        report = self.root / 'first/report.jsonl'
        rows = [json.loads(line) for line in report.read_text().splitlines()]
        rows[0]['reference_control']['hashes'][0] = '0' * 64
        report.write_text(''.join(json.dumps(row) + '\n' for row in rows))
        self.invoke('--link-only', error='inconsistent source report')

    def test_mixed_drivers(self):
        report = self.root / 'second/report.jsonl'
        report.write_text(report.read_text().replace('1' * 64, '2' * 64))
        self.invoke('--link-only', error='mixed compiler identities')

    def test_missing_driver(self):
        for report in self.root.glob('*/report.jsonl'):
            rows = [json.loads(line) for line in report.read_text().splitlines()]
            for row in rows:
                row.pop('driver_sha256', None)
            report.write_text(''.join(json.dumps(row) + '\n' for row in rows))
        self.invoke('--link-only', error='driver_sha256')
        self.args[2] = 'legacy'
        self.invoke('--link-only', '--allow-legacy-driver')
        self.assertIsNone(json.loads((self.root / 'legacy/links.json').read_text())['driver_sha256'])

    def test_aliased_candidate(self):
        candidate = self.root / 'first/0.o'
        candidate.unlink()
        candidate.hardlink_to(self.root / 'f.o')
        self.invoke('--link-only', error='aliases a reference')


if __name__ == '__main__':
    unittest.main()
