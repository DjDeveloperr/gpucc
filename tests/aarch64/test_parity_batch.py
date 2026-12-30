"""Check source batch scheduling, strict comparison and CUDA failure handling on CPU."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest import TestCase, main, mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_parity as parity


class BatchTest(TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.cwd = cwd = Path(work.name)
        self.opt = SimpleNamespace(root=cwd / 'input', report=cwd / 'report.jsonl',
                                   gpucc=cwd / 'gpucc', socket=None, repeat=3, max_bytes=None,
                                   match_elf=True, source_db=cwd / 'db.json',
                                   source_batch_size=4, objects=cwd / 'objects')
        self.opt.gpucc.write_bytes(b'driver')
        self.opt.root.mkdir()
        self.db, self.rows, self.refs, self.commands = [], [], {}, []
        self.add('alpha')
        self.add('beta')

    def add(self, name, extra=(), directory='src', opt='-O2', relative=False):
        i = len(self.db)
        file = f'{directory}/{name}.mod.c'
        path = self.cwd / file
        path.parent.mkdir(exist_ok=True)
        path.write_text(f'int {name} = COUNT;')
        output = file[:-1] + 'o'
        elf = b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x01\x00\xb7\x00' + bytes(44)
        self.refs[file] = elf + str(i).encode()
        (self.cwd / output).write_bytes(self.refs[file])
        args = ['clang', opt, '-I', 'headers', '-include', 'force.h', '-D__KERNEL__',
                '-D', 'MODULE', '-DCOUNT=0', '-DCOUNT=0', f'-DKBUILD_MODNAME="{name}"',
                '-D', f'COUNT={i + 1}', *extra, '-MF', 'untouched.d', '-c', file, '-o', output]
        if relative:
            args[args.index(file)] = str(path)
        entry = dict(directory=str(self.cwd), file=str(path) if relative else file, arguments=args)
        with mock.patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess(
                [], 0, b'preprocessed')), mock.patch.object(parity, 'reference_control',
                return_value={'status': 'same', 'hashes': [parity.digest(self.refs[file])] * 2}):
            row = parity.capture_one((i, entry), self.opt.root, {'clang': 'clang version test'},
                                     base=self.cwd if relative else None, verify=True)
        self.assertEqual(row['status'], 'ready')
        self.db.append(entry)
        self.rows.append(row)

    def check(self, expected, change=None):
        self.opt.source_db.write_text(json.dumps(self.db))
        (self.opt.root / 'count').write_text(str(len(self.db)))
        (self.opt.root / 'manifest.jsonl').write_text(''.join(json.dumps(r) + '\n' for r in self.rows))

        def compile_objects(cmd, cwd, **kwargs):
            self.assertEqual(cwd, self.cwd)
            self.assertEqual(cmd[0], str(self.opt.gpucc))
            self.assertIn('--elf-layout=llvm', cmd)
            self.assertNotIn('untouched.d', cmd)
            self.commands.append(cmd)
            inputs = [a for a in cmd if a.endswith('.c')]
            if '--outdir' in cmd:
                dest = Path(cmd[cmd.index('--outdir') + 1])
                self.assertFalse(list(dest.iterdir()))
                outputs = [dest / (Path(src).stem + '.o') for src in inputs]
                limit = getattr(self.opt, 'source_wave_size', len(inputs))
                self.assertEqual(int(cmd[cmd.index('--batch-size') + 1]), min(limit, len(inputs)))
            else:
                self.assertEqual(len(inputs), 1)
                outputs = [Path(cmd[cmd.index('-o') + 1])]
            for src, out in zip(inputs, outputs):
                self.assertFalse(out.exists())
                out.write_bytes(self.refs[src])
            result = subprocess.CompletedProcess(cmd, 0, b'', b'')
            if change:
                change(len(self.commands), result, outputs)
            return result

        with mock.patch.object(subprocess, 'run', side_effect=compile_objects):
            self.assertEqual(parity.check(self.opt), expected)
        rows = [json.loads(line) for line in self.opt.report.read_text().splitlines()]
        self.assertEqual(sorted(r['id'] for r in rows), list(range(len(self.rows))))
        return sorted(rows, key=lambda r: r['id'])

    def test_exact_with_distinct_definitions_and_controls(self):
        rows = self.check(0)
        self.assertEqual(len(self.commands), 3)
        for cmd in self.commands:
            self.assertEqual(cmd.count('-DCOUNT=0'), 2)
            self.assertIn('-D__KERNEL__', cmd)
            self.assertIn('-DMODULE', cmd)
            self.assertIn('force.h', cmd)
            self.assertEqual([a for a in cmd if a.startswith('--input-define=')],
                             ['--input-define=0:KBUILD_MODNAME="alpha"', '--input-define=0:COUNT=1',
                              '--input-define=1:KBUILD_MODNAME="beta"', '--input-define=1:COUNT=2'])
        for i, row in enumerate(rows):
            self.assertEqual(row['batch_ids'], [0, 1])
            self.assertEqual(row['candidate_hashes'], [row['candidate_sha256']] * 3)
            self.assertEqual(row['batch_index'], i)
            self.assertEqual(row['reference_control'], self.rows[i]['reference_control'])
            self.assertEqual(row['status'], 'exact')
            self.assertEqual(row['runs'], 3)
            self.assertEqual(row['mode'], 'source')
            self.assertEqual(row['source_sha256'], row['captured_source_sha256'])
            self.assertEqual((self.opt.objects / f'{i}.o').read_bytes(), self.refs[row['file']])

    def test_many_waves_share_request_and_keep_input_indices(self):
        for i in range(2, 64):
            self.add(f'unit{i}')
        self.opt.source_batch_size = 64
        self.opt.source_wave_size = 4
        rows = self.check(0)
        self.assertEqual(len(self.commands), 3)
        for cmd in self.commands:
            inputs = cmd[cmd.index('-c') + 1:cmd.index('--outdir')]
            self.assertEqual(len(inputs), 64)
            for index, src in enumerate(inputs):
                i = rows[0]['batch_ids'][index]
                self.assertEqual(src, rows[i]['file'])
                self.assertEqual(rows[i]['batch_index'], index)
                self.assertEqual(rows[i]['batch_wave_size'], 4)
                self.assertIn(f'--input-define={index}:COUNT={i + 1}', cmd)
        self.assertEqual(len(list(self.opt.objects.iterdir())), 64)

    def test_late_wave_failure_discards_earlier_outputs(self):
        self.add('gamma')
        self.opt.source_wave_size = 2

        def fail(i, result, outputs):
            outputs[-1].unlink()
            result.returncode = 1
            result.stderr = b'last input rejected'

        rows = self.check(1, fail)
        self.assertEqual([r['status'] for r in rows], ['batch-rejected'] * 3)
        self.assertEqual(len(self.commands), 1)
        self.assertFalse(list(self.opt.objects.iterdir()))

    def test_wave_limit_clamped_after_capture_change(self):
        self.add('gamma')
        self.opt.source_wave_size = 3
        (self.opt.root / '1/reference.o').write_bytes(b'bad')
        rows = self.check(1)
        self.assertEqual(rows[1]['status'], 'capture-changed')
        self.assertEqual(rows[0]['batch_ids'], [0, 2])
        self.assertEqual(rows[2]['batch_wave_size'], 2)
        self.assertIn('--input-define=1:COUNT=3', self.commands[0])

    def test_isolate_flags_and_duplicate_stems(self):
        self.add('alpha', directory='other')
        self.add('gamma', opt='-O3')
        self.add('delta', ['-fmacro-prefix-map=/work=src'])
        self.add('epsilon', ['-include', 'additional.h'])
        self.opt.repeat = 1
        self.check(0)
        self.assertEqual(len(self.commands), 5)
        self.assertEqual(sum('--outdir' in cmd for cmd in self.commands), 1)

    def test_generated_macro_maps_across_directories(self):
        common = self.cwd / 'inc'
        common.mkdir()
        nested = self.cwd / 'longer-include'
        nested.mkdir()
        for i in range(6):
            self.add(f'unit{i}', ['-I' + str(common), '-I' + str(nested)], directory=f'dir{i}', relative=True)
        self.opt.source_batch_size = 6
        self.opt.source_wave_size = 2
        rows = self.check(0)
        self.assertEqual(len(self.commands), 6)  # Two batches, three repeats each.
        commands = [c for c in self.commands if '-Iinc' in c]
        self.assertEqual(len(commands), 3)
        for cmd in commands:
            self.assertEqual([a for a in cmd if a.startswith('-fmacro-prefix-map=')],
                             [f'-fmacro-prefix-map={common}/=inc/'])
            inputs = cmd[cmd.index('-c') + 1:cmd.index('--outdir')]
            self.assertEqual(len(inputs), 6)
            for index, src in enumerate(inputs):
                directory = Path(src).parent
                prefix = f'--input-macro-prefix-map={index}:'
                # A common later map still takes precedence over a private map.
                self.assertEqual([a for a in cmd if a.startswith(prefix)],
                                 [f'{prefix}{self.cwd}/{directory}/={directory}/',
                                  f'{prefix}{nested}/=longer-include/'])
        self.assertTrue(all(r['batch_wave_size'] == 2 for r in rows[2:]))

    def test_generated_map_survives_singleton_after_capture_change(self):
        self.add('gamma', ['-fno-PIE'], directory='first', relative=True)
        self.add('delta', ['-fno-PIE'], directory='second', relative=True)
        (self.opt.root / '2/reference.o').write_bytes(b'bad')
        rows = self.check(1)
        self.assertEqual(rows[2]['status'], 'capture-changed')
        self.assertEqual(rows[3]['status'], 'exact')
        cmd = next(c for c in self.commands if 'second/delta.mod.c' in c)
        self.assertIn(f'-fmacro-prefix-map={self.cwd}/second/=second/', cmd)
        self.assertFalse(any(a.startswith('--input-macro-prefix-map=') for a in cmd))

    def test_limit_and_selection(self):
        self.add('gamma')
        self.add('delta')
        self.opt.repeat = 1
        self.opt.source_batch_size = 2
        self.opt.ids = [0, 2, 3]
        rows = self.check(1)
        self.assertEqual(len(self.commands), 2)
        self.assertEqual(rows[0]['batch_ids'], [0, 2])
        self.assertEqual(rows[1]['status'], 'not-run')
        self.assertIn('--input-define=1:COUNT=3', self.commands[0])

    def test_per_object_stability_and_missing_output(self):
        self.add('gamma')
        self.add('delta')

        def change(i, result, outputs):
            if i == 2:
                outputs[0].write_bytes(b'wrong format')
                outputs[1].unlink()
            outputs[2].write_bytes(self.refs['src/alpha.mod.c'])

        rows = self.check(1, change)
        self.assertEqual([r['status'] for r in rows], ['invalid-output', 'unstable', 'different', 'exact'])
        self.assertEqual(sorted(p.name for p in self.opt.objects.iterdir()), ['2.o', '3.o'])

    def test_drift_on_last_repeat(self):
        def drift(i, result, outputs):
            if i == 3:
                outputs[1].write_bytes(outputs[0].read_bytes())
        rows = self.check(1, drift)
        self.assertEqual([r['status'] for r in rows], ['exact', 'unstable'])
        self.assertNotEqual(rows[1]['first'], rows[1]['second'])
        self.assertEqual(rows[1]['candidate_hashes'], [rows[1]['first']] * 2 + [rows[1]['second']])

    def test_changed_capture(self):
        self.add('gamma')
        self.add('delta')
        self.db[0]['arguments'].append('-DNEW')
        (self.opt.root / '1/reference.o').write_bytes(b'bad')
        (self.cwd / self.db[2]['file']).write_bytes(b'changed')
        rows = self.check(1)
        self.assertEqual([r['status'] for r in rows], ['capture-changed'] * 3 + ['exact'])
        self.assertTrue(all('--outdir' not in cmd for cmd in self.commands))

    def test_input_changes_during_batch(self):
        def change(i, result, outputs):
            (self.cwd / self.db[1]['file']).write_bytes(b'changed')
        rows = self.check(1, change)
        self.assertEqual([r['status'] for r in rows], ['capture-changed'] * 2)
        self.assertEqual(len(self.commands), 1)
        self.assertFalse(list(self.opt.objects.iterdir()))

    def test_batch_rejection_is_not_retried_or_accepted(self):
        def fail(i, result, outputs):
            result.returncode = 1
            result.stderr = b'unsupported'
        rows = self.check(1, fail)
        self.assertEqual([r['status'] for r in rows], ['batch-rejected'] * 2)
        self.assertEqual(len(self.commands), 1)
        self.assertFalse(list(self.opt.objects.iterdir()))

    def test_late_rejection_survives_warnings_and_context(self):
        def fail(i, result, outputs):
            result.returncode = 1
            result.stderr = (b'warning: ignored attribute\n' * 90 +
                             b'gpucc: fatal error: unsupported expression\n' +
                             b'context\n' * 100 + b'in outer call\n')
        for row in self.check(1, fail):
            self.assertEqual(row['status'], 'batch-rejected')
            self.assertLessEqual(len(row['error']), 1024)
            self.assertIn('gpucc: fatal error: unsupported expression', row['error'])
            self.assertTrue(row['error'].endswith('in outer call\n'))

    def test_short_rejections_are_unchanged(self):
        log = 'warning\nerror: invalid input\n'
        self.assertEqual(parity.rejection_details(log), log)
        self.assertEqual(parity.rejection_details('a' * 1500 + 'end'), 'a' * 1021 + 'end')

    def test_cuda_failure_stops_even_on_zero_exit(self):
        def fail(i, result, outputs):
            result.stdout = b'[CUDA ERROR] unspecified launch failure (719)'
        with self.assertRaisesRegex(RuntimeError, 'GPU failure'):
            self.check(1, fail)
        self.assertEqual(len(self.commands), 1)
        self.assertFalse(list(self.opt.objects.iterdir()))

    def test_device_fault_on_later_repeat_aborts_batch(self):
        def fail(i, result, outputs):
            if i == 2:
                result.stderr = b'device-side assert triggered'
        with self.assertRaisesRegex(RuntimeError, 'GPU failure'):
            self.check(1, fail)
        self.assertEqual(len(self.commands), 2)
        self.assertFalse(list(self.opt.objects.iterdir()))

    def test_omitted_flags_and_controls_still_fail_gate(self):
        self.add('gamma', ['-ffuture'])
        self.rows[0]['reference_control']['status'] = 'unstable'
        rows = self.check(1)
        self.assertEqual(rows[0]['reference_control']['status'], 'unstable')
        self.assertEqual(rows[2]['unreplayed_flags'], ['-ffuture'])

    def test_invalid_wave_size(self):
        for size in (0, -1, 5):
            self.opt.source_wave_size = size
            with self.assertRaisesRegex(ValueError, 'source-wave-size'):
                self.check(1)
        self.assertFalse(self.commands)

    def test_invalid_options(self):
        for size in (0, -1):
            self.opt.source_batch_size = size
            with self.assertRaisesRegex(ValueError, 'positive'):
                self.check(1)
        self.opt.source_batch_size = 3
        self.opt.source_db = None
        with self.assertRaisesRegex(ValueError, '--source-db'):
            parity.check(self.opt)


if __name__ == '__main__':
    main()
