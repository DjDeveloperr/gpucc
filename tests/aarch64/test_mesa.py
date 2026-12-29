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
        with mock.patch.object(mesa, 'symbol_diff', return_value=dict(missing=[], extra=[], changed=[])):
            cwd, flags, pairs = self.load()
        self.assertEqual(cwd, self.root)
        self.assertEqual(flags, ['-Iinc', '-DTEST'])
        self.assertEqual(pairs, {'reference': [self.root / 'foo.o'], 'gpu': [self.root / '0.o']})

    def test_stale_or_unverified(self):
        for changes in (dict(runs=1), dict(status='unstable'), dict(mode='preprocessed'),
                        dict(reference_control=dict(status='different')), dict(command_sha256='bad'),
                        dict(source_sha256='bad'), dict(reference_sha256='bad'), dict(candidate_sha256='bad')):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.load(**changes)

    def test_missing_definition(self):
        with mock.patch.object(mesa, 'symbol_diff', return_value=dict(missing=['foo'], extra=[], changed=[])):
            with self.assertRaisesRegex(ValueError, 'external definitions'):
                self.load()


if __name__ == '__main__':
    main()
