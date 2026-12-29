"""Exercise the parity gate without requiring CUDA or a cross compiler."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest import TestCase, main, mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_parity as parity


class ParityTest(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = root = Path(tmp.name)
        (root / '0').mkdir()
        self.ref = b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x01\x00\xb7\x00' + bytes(44)
        self.source = b'int f(void) {return 7;}'
        (root / '0/reference.o').write_bytes(self.ref)
        (root / '0/test.c').write_bytes(self.source)
        row = dict(id=0, file='src/test.c', compiler='clang', status='ready', flags=[],
                   size=len(self.source), reference_sha256=parity.digest(self.ref),
                   input_sha256=parity.digest(self.source))
        (root / 'manifest.jsonl').write_text(json.dumps(row) + '\n')
        (root / 'count').write_text('1')
        self.options = SimpleNamespace(root=root, report=root / 'results.jsonl',
                                       gpucc=root / 'gpucc', socket=None, repeat=2, max_bytes=None)

    def run_gate(self, expected, *outputs):
        queue = iter(outputs)

        def compile_object(cmd, **kwargs):
            self.assertEqual(cmd[0], str(self.options.gpucc))
            output = Path(cmd[cmd.index('-o') + 1])
            self.assertFalse(output.exists())
            data = next(queue)
            if data is not None:
                output.write_bytes(data)
            return subprocess.CompletedProcess(cmd, 0, b'', b'')

        with mock.patch.object(subprocess, 'run', side_effect=compile_object):
            self.assertEqual(parity.check(self.options), int(expected != 'exact'))
        self.assertEqual(json.loads(self.options.report.read_text())['status'], expected)

    def test_exact(self):
        self.run_gate('exact', self.ref, self.ref)

    def test_extra_bytes(self):
        self.run_gate('different', self.ref + b'x', self.ref + b'x')

    def test_second_run_differs(self):
        self.run_gate('unstable', self.ref, self.ref + b'x')

    def test_missing_second_output(self):
        self.run_gate('unstable', self.ref, None)

    def test_wrong_arch(self):
        self.run_gate('invalid-output', self.ref.replace(b'\xb7', b'\x3e'))

    def test_partial(self):
        self.options.max_bytes = 1
        self.run_gate('not-run')

    def test_changed_input(self):
        (self.root / '0/test.c').write_bytes(b'')
        self.run_gate('capture-changed')

    def test_incomplete_manifest(self):
        (self.root / 'count').write_text('2')
        with self.assertRaises(ValueError):
            parity.check(self.options)

    def test_commands(self):
        entry = dict(command="/usr/bin/ccache clang -Wp,-MMD,.k.d -c -o k.o '-DVALUE=1 2' k.c")
        self.assertEqual(parity.preprocess_args(parity.command(entry)),
                         ['clang', '-DVALUE=1 2', 'k.c', '-E', '-P', '-o', '-'])
        entry = dict(arguments='ccache gcc -O3 -MD -MQ src.o -MF src.o.d -o src.o -c src.c'.split())
        self.assertEqual(parity.preprocess_args(parity.command(entry)),
                         ['gcc', '-O3', 'src.c', '-E', '-P', '-o', '-'])


if __name__ == '__main__':
    main()
