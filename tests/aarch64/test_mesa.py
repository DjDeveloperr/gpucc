"""Guard the two sides of the optional Mesa runtime test against stale objects."""
import json
from pathlib import Path
import sys
import tempfile
from unittest import TestCase, main, mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_mesa as mesa


class MesaInputsTest(TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)
        source = 'src/util/foo.c'
        (self.root / source).parent.mkdir(parents=True)
        (self.root / source).write_bytes(b'int foo;')
        ref = b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x01\x00\xb7\x00' + bytes(44)
        (self.root / 'foo.o').write_bytes(ref)
        (self.root / '0.o').write_bytes(ref + b'gpu')
        args = ['gcc', '-Iinc', '-DTEST', '-c', source, '-o', 'foo.o']
        self.db = [dict(directory=str(self.root), file=source, arguments=args)]
        self.row = dict(id=0, file=source, output='foo.o', mode='source', runs=3, status='different',
                        reference_control=dict(status='same'), source_sha256=mesa.digest(b'int foo;'),
                        command_sha256=mesa.digest(json.dumps(args).encode()),
                        reference_sha256=mesa.digest(ref), candidate_sha256=mesa.digest(ref + b'gpu'))

    def load(self, **changes):
        return mesa.inputs(self.db, [dict(self.row, **changes)], self.root, ['foo'])

    def test_sides_are_distinct(self):
        with mock.patch.object(mesa, 'symbol_diff', return_value=dict(missing=[], extra=[], changed=[], changed_tls_imports=[])):
            cwd, flags, pairs = self.load()
        self.assertEqual(cwd, self.root)
        self.assertEqual(flags, ['-Iinc', '-DTEST'])
        self.assertEqual(pairs, {'reference': [self.root / 'foo.o'], 'gpu': [self.root / '0.o']})

    def test_nested_module(self):
        path = 'src/util/format/foo.c'
        (self.root / path).parent.mkdir()
        (self.root / self.row['file']).rename(self.root / path)
        self.db[0]['file'] = self.row['file'] = path
        args = self.db[0]['arguments']
        args[args.index('src/util/foo.c')] = path
        self.row['command_sha256'] = mesa.digest(json.dumps(args).encode())
        with mock.patch.object(mesa, 'symbol_diff', return_value=dict(missing=[], extra=[], changed=[], changed_tls_imports=[])):
            _, _, pairs = mesa.inputs(self.db, [self.row], self.root, ['format/foo'])
        self.assertEqual(pairs['gpu'], [self.root / '0.o'])
        with self.assertRaises(ValueError):
            self.load()

    def test_stale_or_unverified(self):
        for changes in (dict(runs=1), dict(status='unstable'), dict(mode='preprocessed'),
                        dict(reference_control=dict(status='different')), dict(command_sha256='bad'),
                        dict(source_sha256='bad'), dict(reference_sha256='bad'), dict(candidate_sha256='bad')):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.load(**changes)

    def test_archive_order_and_exclusions(self):
        entries = [dict(file=name) for name in ('a.c', 'b.cpp', 'c.c')]
        rows = [dict(id=i, file=e['file'], status='exact', unreplayed_errors=[],
                     unreplayed_flags=[], unreplayed_warnings=[]) for i, e in enumerate(entries)]
        rows[1]['status'] = 'unsupported-language'
        self.assertEqual(mesa.c_members(entries, rows[::-1]), [rows[0], rows[2]])
        for bad in [rows[:-1], [rows[0], rows[0], rows[2]],
                    [dict(rows[0], status='rejected'), *rows[1:]],
                    [dict(rows[0], unreplayed_warnings=['-Wfuture']), *rows[1:]]]:
            with self.subTest(records=bad), self.assertRaises(ValueError):
                mesa.c_members(entries, bad)

    def test_archive_requires_complete_manifest(self):
        opt = mock.Mock()
        opt.database = self.root / 'db.json'
        opt.ar = 'ar'
        def write_manifest(options):
            options.output.write_text(json.dumps([*self.db, dict(file='other.c')]))
        with mock.patch.object(mesa, 'archive_database', side_effect=write_manifest), \
                mock.patch.object(mesa.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'complete ordered'):
                mesa.build_archives(opt, self.root, self.root, self.db, [self.row])
            run.assert_not_called()

    def test_nir_requires_unique_complete_replay(self):
        row = dict(self.row, file='src/compiler/nir/nir_constant_expressions.c',
                   unreplayed_flags=[], unreplayed_errors=[], unreplayed_warnings=[])
        with mock.patch.object(mesa, 'validated') as validate:
            mesa.nir_input(self.db, [self.row, row], self.root)
            validate.assert_called_once_with(self.db, [row], self.root)
            for records in ([], [row, row], [dict(row, status='unstable')],
                            [dict(row, unreplayed_flags=['-flto'])],
                            [dict(row, unreplayed_warnings=['-Wformat'])]):
                with self.assertRaises(ValueError):
                    mesa.nir_input(self.db, records, self.root)
            self.assertEqual(validate.call_count, 1)

    def test_incompatible_tls(self):
        changes = dict(missing=[], extra=[], changed=[], changed_tls_imports=['stats'])
        with mock.patch.object(mesa, 'symbol_diff', return_value=changes):
            with self.assertRaisesRegex(ValueError, 'TLS imports'):
                self.load()

    def test_missing_definition(self):
        with mock.patch.object(mesa, 'symbol_diff', return_value=dict(missing=['foo'], extra=[], changed=[])):
            with self.assertRaisesRegex(ValueError, 'external definitions'):
                self.load()


if __name__ == '__main__':
    main()
