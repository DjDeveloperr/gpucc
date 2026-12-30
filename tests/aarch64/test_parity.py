"""Exercise the parity gate without requiring CUDA or a cross compiler."""
from pathlib import Path
import json
import os
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest import TestCase, main, mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_parity as parity
import arm64_linux_math as linux_math


class ArchiveDatabaseTest(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        d = Path(tmp.name)
        self.opt = SimpleNamespace(ar='ar', archive=d/'utils.a', database=d/'db.json',
                                   output=d/'selected.json')
        self.opt.archive.write_bytes(b'!<thin>\n')
        self.rows = [dict(directory=str(d), file=name, arguments=['cc', '-c', name, '-o', obj])
                     for name, obj in [('one.c', 'a/item.o'), ('two.cpp', 'b/item.o'), ('other.c', 'other.o')]]
        self.members = [str(d/'b/item.o'), str(d/'a/item.o')]

    def select(self):
        self.opt.database.write_text(json.dumps(self.rows))
        with mock.patch.object(subprocess, 'check_output', return_value='\n'.join(self.members)):
            parity.archive_database(self.opt)

    def test_order_and_languages(self):
        self.select()
        self.assertEqual(json.loads(self.opt.output.read_text()), [self.rows[1], self.rows[0]])
        with self.assertRaises(FileExistsError):
            self.select()

    def test_incomplete_or_ambiguous(self):
        for listing in [[], ['item.o'], [*self.members, self.members[0]], ['/unknown.o']]:
            with self.subTest(listing=listing), mock.patch.object(self, 'members', listing):
                with self.assertRaises(ValueError):
                    self.select()
                self.assertFalse(self.opt.output.exists())
        self.rows.append(self.rows[0])
        with self.assertRaisesRegex(ValueError, 'multiple commands'):
            self.select()

    def test_regular_archive(self):
        self.opt.archive.write_bytes(b'!<arch>\n')
        with self.assertRaisesRegex(ValueError, 'thin archive'):
            self.select()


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
        self.options.gpucc.write_bytes(b'test compiler')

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

    def test_assembly_requires_original_build_directory(self):
        manifest = self.root / 'manifest.jsonl'
        row = json.loads(manifest.read_text())
        (self.root / '0/test.c').rename(self.root / '0/test.S')
        manifest.write_text(json.dumps(dict(row, file='src/test.S')) + '\n')
        self.run_gate('unsupported-command')
        self.assertIn('--source-db', json.loads(self.options.report.read_text())['error'])

    def capture_assembly(self, pp, *flags, verify=False):
        build = self.root / 'build'
        build.mkdir(exist_ok=True)
        (build / 'src').mkdir(exist_ok=True)
        (build / 'src/test.S').write_bytes(
            b'#ifdef ACTIVE\n.incbin FILE\n#else\n.incbin "inactive"\n#endif\n')
        (build / 'test.o').write_bytes(self.ref)
        args = ['clang', '-DACTIVE', '-D', 'FILE="payload one"', *flags,
                '-c', 'src/test.S', '-o', 'test.o']
        self.entry = dict(directory=str(build), file='src/test.S', arguments=args)
        with mock.patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess(
                [], 0, pp, b'')) as run:
            row = parity.capture_one((1, self.entry), self.root, {'clang': 'clang'}, verify=verify)
        run.assert_called_once_with(parity.preprocess_args(args), cwd=build,
                                    capture_output=True, check=True)
        return row

    def replay_assembly(self, row, change=None):
        def compile_object(cmd, **kwargs):
            self.assertEqual(cmd[0], 'gpucc')
            self.assertEqual(kwargs['cwd'], self.root / 'build')
            self.assertEqual(cmd[cmd.index('-c') + 1], 'src/test.S')
            Path(cmd[-1]).write_bytes(self.ref)
            if change:
                change()
            return subprocess.CompletedProcess(cmd, 0, b'', b'')
        with mock.patch.object(subprocess, 'run', side_effect=compile_object) as run:
            result = parity.compare_one(row, self.root, ['gpucc'], self.root, 2, self.entry)
        return result['status'], run.call_count

    def test_assembly_captures_expanded_inputs_in_order(self):
        build = self.root / 'build'
        build.mkdir()
        payload = build / 'payload one'
        empty = build / 'zero'
        payload.write_bytes(b'\x00\xff')
        empty.touch()
        pp = (b'.section .rodata,"a"\n\t.incbin\t"payload one" \r\n'
              b'.incbin "zero"\n.incbin "payload one"')
        row = self.capture_assembly(pp)
        self.assertEqual(row['status'], 'ready')
        blob = dict(name=payload.name, path=str(payload), sha256=parity.digest(b'\x00\xff'))
        zero = dict(name=empty.name, path=str(empty), sha256=parity.digest(b''))
        self.assertEqual(row['incbin_inputs'], [blob, zero, blob])
        self.assertEqual(self.replay_assembly(row), ('exact', 2))
        empty.write_bytes(b'x')
        self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))
        empty.write_bytes(b'')
        payload.write_bytes(b'\xff\x00')
        self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))
        payload.unlink()
        self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))

    def test_assembly_records_ranges_and_complete_files_in_order(self):
        build = self.root / 'build'
        build.mkdir()
        blob = build / 'payload one'
        data = b'\xff' * ((1 << 20) - 2) + b'123456'
        blob.write_bytes(data)
        pp = (b'.incbin "payload one" ,\t1048574, 5\r\n'
              b'.incbin "payload one"\n.incbin "payload one",1048580,0\n'
              b'.incbin "payload one", 0, 1')
        row = self.capture_assembly(pp)
        self.assertEqual(row['status'], 'ready')
        record = dict(name=blob.name, path=str(blob), sha256=parity.digest(data))
        self.assertEqual(parity.incbin_paths(pp), [blob.name] * 4)
        self.assertEqual(row['incbin_inputs'], [
            dict(record, offset=1048574, length=5, slice_sha256=parity.digest(b'12345')),
            record,
            dict(record, offset=len(data), length=0, slice_sha256=parity.digest(b'')),
            dict(record, offset=0, length=1, slice_sha256=parity.digest(b'\xff'))])
        self.assertEqual(self.replay_assembly(row), ('exact', 2))

    def test_assembly_rechecks_slice_and_backing_file(self):
        build = self.root / 'build'
        (build / 'user').mkdir(parents=True)
        blob = build / 'user/blob'
        blob.write_bytes(b'abcde')
        row = self.capture_assembly(b'.incbin "blob", 1, 2', '-Iuser')
        self.assertEqual(row['status'], 'ready')
        item, = row['incbin_inputs']
        for change in [dict(offset=0), dict(length=1), dict(offset=True), dict(length=2.0),
                       dict(slice_sha256=parity.digest(b'cd')), dict(sha256=parity.digest(b'bc'))]:
            with self.subTest(change=change):
                changed = dict(row, incbin_inputs=[dict(item, **change)])
                self.assertEqual(self.replay_assembly(changed), ('capture-changed', 0))
        for key in ('offset', 'length', 'slice_sha256'):
            bad = item.copy()
            del bad[key]
            self.assertEqual(self.replay_assembly(dict(row, incbin_inputs=[bad])), ('capture-changed', 0))
        # A new search hit with identical content still changes the dependency.
        (build / 'blob').write_bytes(b'abcde')
        self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))
        (build / 'blob').unlink()
        for mutated in (b'ab', b'aBCde', b'abcdf'):
            blob.write_bytes(mutated)
            self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))
        blob.write_bytes(b'abcde')
        self.assertEqual(self.replay_assembly(row, lambda: blob.write_bytes(b'abcdf')),
                         ('capture-changed', 1))

    def test_assembly_rejects_invalid_slices(self):
        build = self.root / 'build'
        build.mkdir()
        (build / 'blob').write_bytes(b'abc')
        (build / 'link').symlink_to(build / 'blob')
        with (build / 'big').open('wb') as stream:
            stream.truncate((64 << 20) + 1)
        for spec in [b'"blob",1', b'"blob",1,', b'"blob",,2', b'"blob",0,1,2',
                     b'"blob",0x1,2', b'"blob",01,1', b'"blob",1,02', b'"blob",-1,1',
                     b'"blob",0,-1', b'"blob",4,0', b'"blob",3,1', b'"blob",1,3',
                     b'"blob",0,9999999999999999999', b'"blob",0,1 junk', b'"blob",0,1; nop',
                     b'"link",0,1', b'"../gpucc",0,1', b'"big",0,1']:
            with self.subTest(spec=spec):
                row = self.capture_assembly(b'.incbin ' + spec)
                self.assertEqual(row['status'], 'preprocessing-failed')
        self.assertFalse((self.root / '1').exists())

    def test_assembly_rejects_replacement_during_slice_read(self):
        build = self.root / 'build'
        build.mkdir()
        blob = build / 'blob'
        blob.write_bytes(b'abcd')
        original = parity.locate_incbin

        def replace(name, dirs):
            if lookup.call_count == 2:
                new = build / 'new'
                new.write_bytes(b'abcd')
                new.replace(blob)
            return original(name, dirs)

        with mock.patch.object(parity, 'locate_incbin', side_effect=replace) as lookup:
            row = self.capture_assembly(b'.incbin "blob",1,2')
        self.assertEqual(row['status'], 'preprocessing-failed')
        self.assertIn('changed .incbin', row['error'])

    def test_assembly_checks_after_each_repeat(self):
        (self.root / 'build').mkdir()
        blob = self.root / 'build/payload one'
        blob.write_bytes(b'x')
        row = self.capture_assembly(b'.incbin "payload one"')
        self.assertEqual(self.replay_assembly(row, blob.unlink), ('capture-changed', 1))
        blob.write_bytes(b'x')
        changes = iter([b'x', b'y'])
        self.assertEqual(self.replay_assembly(row, lambda: blob.write_bytes(next(changes))),
                         ('capture-changed', 2))

    def test_assembly_changed_during_reference_controls(self):
        (self.root / 'build').mkdir()
        blob = self.root / 'build/payload one'
        blob.write_bytes(b'x')

        def control(*args, **kwargs):
            blob.write_bytes(b'y')
            return dict(status='same')

        with mock.patch.object(parity, 'reference_control', side_effect=control):
            row = self.capture_assembly(b'.incbin "payload one"', verify=True)
        self.assertEqual(row['status'], 'preprocessing-failed')

    def test_assembly_empty_dependency_list_and_old_capture(self):
        row = self.capture_assembly(b'.text\nret\n')
        self.assertEqual(row['incbin_inputs'], [])
        self.assertEqual(self.replay_assembly(row), ('exact', 2))
        del row['incbin_inputs']
        self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))

    def test_assembly_checks_search_order_and_manifest(self):
        build = self.root / 'build'
        for folder in ['user', 'system']:
            (build / folder).mkdir(parents=True)
            (build / folder / 'blob').write_bytes(b'x')
        (build / 'system/extra').touch()
        row = self.capture_assembly(b'.incbin "blob"\n.incbin "extra"',
                                    '-isystemsystem', '-I', 'user')
        inputs = row['incbin_inputs']
        self.assertEqual([item['path'] for item in inputs],
                         [str(build / 'user/blob'), str(build / 'system/extra')])
        for bogus in [None, [], inputs[::-1], inputs[:1], inputs * 2,
                      [dict(inputs[0], path='unrelated'), inputs[1]]]:
            with self.subTest(bogus=bogus):
                self.assertEqual(self.replay_assembly(dict(row, incbin_inputs=bogus)),
                                 ('capture-changed', 0))
        (build / 'blob').write_bytes(b'x')
        self.assertEqual(self.replay_assembly(row), ('capture-changed', 0))

    def test_assembly_rejects_unsafe_or_ambiguous_inputs(self):
        build = self.root / 'build'
        build.mkdir()
        (build / 'blob').touch()
        (build / 'link').symlink_to(build / 'blob')
        os.mkfifo(build / 'pipe')
        with (build / 'big').open('wb') as stream:
            stream.truncate((64 << 20) + 1)
        for stmt in [b'.incbin', b'.incbin FILE', b'.incbin ""', b'.incbin "blob",1',
                     b'.incbin "blob" junk', b'.incbin "blob"; .incbin "blob"',
                     b'label: .incbin "blob"', b'.INCBIN "blob"', b'.incbin "bl\\ob"',
                     b'.incbin "b\x00lob"', b'.incbin "\xff"', b'.incbin "missing"',
                     b'.incbin "../gpucc"', b'.incbin "' + bytes(self.options.gpucc) + b'"',
                     b'.incbin "link"', b'.incbin "pipe"', b'.incbin "src"', b'.incbin "big"',
                     b'.incbin "blob"\n' * 17]:
            with self.subTest(stmt=stmt):
                self.assertEqual(self.capture_assembly(stmt)['status'], 'preprocessing-failed')
        self.assertFalse((self.root / '1').exists())

    def test_assembly_literal_paths_are_not_commands(self):
        build = self.root / 'build'
        build.mkdir()
        literal = build / '$(touch marker)'
        literal.write_bytes(b'x')
        row = self.capture_assembly(b'.incbin "$(touch marker)"')
        self.assertEqual(row['incbin_inputs'][0]['path'], str(literal))
        self.assertEqual(self.replay_assembly(row), ('exact', 2))
        self.assertFalse((build / 'marker').exists())

    def test_incbin_scan_is_assembly_only(self):
        pp = b'const char *s = ".incbin";'
        (self.root / 'test.o').write_bytes(self.ref)
        for index, name in enumerate(['test.c', 'test.cpp'], 1):
            (self.root / name).write_bytes(pp)
            entry = dict(directory=str(self.root), file=name,
                         arguments=['clang', '-c', name, '-o', 'test.o'])
            with mock.patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess(
                    [], 0, pp, b'')):
                row = parity.capture_one((index, entry), self.root, {'clang': 'clang'})
            self.assertEqual(row['status'], 'ready')
            self.assertNotIn('incbin_inputs', row)

    def test_linux_math_requires_complete_verified_pairs(self):
        rows = []
        for i, name in enumerate(linux_math.MEMBERS):
            (self.root/str(i)).mkdir(exist_ok=True)
            (self.root/str(i)/'reference.o').write_bytes(self.ref)
            (self.root/f'{i}.o').write_bytes(self.ref + b'x')
            rows.append(dict(id=i, output=f'lib/math/{name}.o', flags=[], mode='source',
                             status='different', runs=3, reference_control={'status': 'same'},
                             reference_sha256=parity.digest(self.ref), candidate_sha256=parity.digest(self.ref+b'x'),
                             unreplayed_flags=[], unreplayed_errors=[], unreplayed_warnings=[]))

        def select(data, suite='math'):
            self.options.report.write_text(''.join(json.dumps(r) + '\n' for r in data))
            return list(linux_math.objects(self.root, self.options.report, self.root, suite))

        self.assertEqual([len(side) for side in select(rows[::-1])], [8, 8])
        with self.assertRaises(ValueError):
            select(rows[1:])
        for change in (dict(output=rows[1]['output']), dict(id=1), dict(mode='preprocessed'),
                       dict(status='unstable'), dict(runs=1), dict(unreplayed_errors=['-Werror']),
                       dict(reference_control={'status': 'unstable'}), dict(candidate_sha256='wrong'),
                       dict(flags=['-mstack-protector-guard-offset=4096'])):
            with self.subTest(change=change), self.assertRaises(ValueError):
                select([dict(rows[0], **change), *rows[1:]])

        for suite in ('crc', 'zlib', 'lzo', 'lz4', 'fdt'):
            files = linux_math.SUITES[suite]
            subset = [dict(r, output=path) for r, path in zip(rows, files)]
            other = dict(rows[0], id=len(files), status='unsupported-language')
            self.assertEqual([len(side) for side in select([*subset, other], suite)], [len(files)] * 2)
            for change in (dict(output=files[1]), dict(mode='preprocessed'), dict(id=1),
                           dict(status='rejected'), dict(candidate_sha256='stale')):
                with self.subTest(suite=suite, change=change), self.assertRaises(ValueError):
                    select([other, dict(subset[0], **change), *subset[1:]], suite)

    def test_section_diagnostics(self):
        names = b'\0.text\0.bss\0'
        headers = b''.join(struct.pack('<IIQQQQ24x', index, kind, flags, 0, offset, length)
                           for index, kind, flags, offset, length in [
                               (0, 0, 0, 0, 0), (0, 3, 0, 64, len(names)),
                               (1, 1, 6, 80, 4), (1, 1, 6, 84, 4), (7, 8, 3, 88, 64)])
        data = bytearray((self.ref + names).ljust(80, b'\0') + b'aaaaBBBB' + headers)
        struct.pack_into('<Q', data, 40, 88)
        struct.pack_into('<HHH', data, 58, 64, 5, 1)
        self.assertEqual(parity.payload_diff(bytes(data), bytes(data)), {'code': 'same', 'bss': 'same'})
        data = bytes(data)
        changed = data[:80] + b'cccc' + data[84:]
        self.assertEqual(parity.payload_diff(data, changed), {'code': 'different', 'bss': 'same'})
        self.assertIsNone(parity.payload_diff(data, data[:-1]))

    def test_symbol_diagnostics(self):
        def elf(symbols):
            names = bytearray(b'\0')
            entries = bytearray(24)
            for name, info, index, size in symbols:
                entries.extend(struct.pack('<IBBHQQ', len(names), info, 0, index, 0, size))
                names.extend(name.encode() + b'\0')
            data = bytearray(self.ref + entries + names)
            start = len(data)
            struct.pack_into('<Q', data, 40, start)
            struct.pack_into('<HH', data, 58, 64, 3)
            data.extend(bytes(64))
            data.extend(struct.pack('<IIQQQQIIQQ', 0, 2, 0, 0, 64, len(entries), 2, 1, 8, 24))
            data.extend(struct.pack('<IIQQQQIIQQ', 0, 3, 0, 0, 64 + len(entries), len(names), 0, 0, 1, 0))
            return bytes(data)

        ref = elf([('table', 17, 1, 16), ('fn', 18, 1, 32), ('weak', 34, 1, 4),
                   ('old', 16, 0, 0), ('data', 17, 1, 8), ('local', 2, 1, 8)])
        got = elf([('table', 16, 0, 0), ('fn', 18, 1, 48), ('weak', 18, 1, 4),
                   ('extra', 17, 1, 4), ('assertion', 16, 0, 0), ('data', 17, 1, 4)])
        self.assertEqual(parity.symbol_diff(ref, got), dict(
            missing=['table'], extra=['extra'], changed=['data', 'weak'],
            added_undefined=['assertion', 'table'], removed_undefined=['old'], changed_tls_imports=[]))
        normal = elf([('stats', 16, 0, 0)])
        tls = elf([('stats', 22, 0, 0)])
        for a, b in ((normal, tls), (tls, normal)):
            self.assertEqual(parity.symbol_diff(a, b)['changed_tls_imports'], ['stats'])
        self.assertEqual(parity.symbol_diff(tls, tls)['changed_tls_imports'], [])
        self.assertIsNone(parity.symbol_diff(ref, got[:-1]))
        self.assertIsNone(parity.symbol_diff(ref, self.ref))

    def test_exact(self):
        self.run_gate('exact', self.ref, self.ref)
        row = json.loads(self.options.report.read_text())
        self.assertEqual(row['driver_sha256'], parity.digest(b'test compiler'))
        self.assertFalse(row['daemon'])

    def test_changed_driver(self):
        def replace_driver(row, *args):
            self.options.gpucc.write_bytes(b'new compiler')
            return dict(row, status='exact')
        with mock.patch.object(parity, 'compare_one', side_effect=replace_driver):
            with self.assertRaisesRegex(RuntimeError, 'driver changed'):
                parity.check(self.options)

    def test_elf_profile(self):
        self.assertEqual(parity.elf_profile({'version': 'clang version 23.1.5'}),
                         ('llvm', 'clang version 23.1.5'))
        self.assertEqual(parity.elf_profile({'version': 'aarch64-linux-gnu-gcc (Debian 16.2.0-3) 16.2.0'}),
                         ('gnu', 'GCC: (Debian 16.2.0-3) 16.2.0'))
        self.assertEqual(parity.elf_profile({'version': 'aarch64-linux-gnu-gcc (GCC) 16.2.0'}),
                         ('gnu', 'GCC: (GNU) 16.2.0'))
        with self.assertRaises(ValueError):
            parity.elf_profile({'version': 'unknown'})

    def test_elf_metadata_does_not_relax_gate(self):
        self.options.match_elf = True
        path = self.root / 'manifest.jsonl'
        row = dict(json.loads(path.read_text()), version='clang version 23.1.5')
        path.write_text(json.dumps(row) + '\n')
        self.run_gate('different', self.ref + b'x', self.ref + b'x')
        result = json.loads(self.options.report.read_text())
        self.assertEqual(result['elf_layout'], 'llvm')
        self.assertEqual(result['elf_ident'], row['version'])

    def test_extra_bytes(self):
        self.run_gate('different', self.ref + b'x', self.ref + b'x')

    def test_preserve_candidate(self):
        self.options.objects = self.root / 'candidates'
        self.run_gate('different', self.ref + b'x', self.ref + b'x')
        self.assertEqual((self.options.objects / '0.o').read_bytes(), self.ref + b'x')
        self.options.report.unlink()
        with self.assertRaises(FileExistsError):
            parity.check(self.options)

    def test_second_run_differs(self):
        self.options.objects = self.root / 'candidates'
        self.run_gate('unstable', self.ref, self.ref + b'x')
        self.assertFalse(list(self.options.objects.iterdir()))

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

    def test_flag_order_and_omissions(self):
        args = ['clang', '-O2', '-fno-PIE', '-fpie', '-Os', '-fshort-wchar',
                '-fmacro-prefix-map=/src/=', '-ffuture-feature', '-mfuture-feature']
        self.assertEqual(parity.target_flags(args), args[1:6])
        self.assertEqual(parity.unreplayed_flags(args), args[-2:])

    def test_arm_crypto_target(self):
        args = ['clang', '-march=armv8-a+crypto', '-march=armv8-a', '-march=armv9-a+sve']
        self.assertEqual(parity.target_flags(args), args[1:3])
        self.assertEqual(parity.unreplayed_flags(args), args[3:])

    def test_arm_architecture_and_tuning_order(self):
        args = ['gcc', '-march=armv8.2-a', '-mtune=cortex-x3', '-falign-functions=16',
                '-fno-optimize-sibling-calls', '-foptimize-sibling-calls',
                '-march=armv8.2-a+crypto', '-mtune=generic', '-marm64x']
        self.assertEqual(parity.target_flags(args), args[1:-1])
        self.assertEqual(parity.unreplayed_flags(args), ['-marm64x'])

    def test_ipa_folding_order(self):
        args = ['gcc', '-fno-ipa-icf', '-O3', '-foptimize-sibling-calls',
                '-fipa-icf-functions', '-fno-ipa-icf-functions', '-fipa-icf-variables']
        self.assertEqual(parity.target_flags(args), args[1:-1])
        self.assertEqual(parity.unreplayed_flags(args), args[-1:])

    def test_debug_and_linker_flags(self):
        args = ['gcc', '-g0', '-gdwarf-4', '-g', '-fcf-protection=none', '-fuse-ld=lld',
                '-gdwarf-5', '-fasync-exceptions']
        self.assertEqual(parity.target_flags(args), args[1:-2])
        self.assertEqual(parity.unreplayed_flags(args), args[-2:])

    def test_assembler_options(self):
        args = ['clang', '-Wa,-march=armv8.5-a', '-Wa,-march=armv8-a',
                '-Wa,-unknown', '-Xassembler', 'future']
        self.assertEqual(parity.target_flags(args), args[1:3])
        self.assertEqual(parity.unreplayed_flags(args), args[3:5])

    def test_memory_builtin_flags(self):
        args = ['clang', '-fno-builtin-memset', '-fno-builtin-memcpy',
                '-fno-builtin-memmove', '-fno-builtin-other']
        self.assertEqual(parity.target_flags(args), args[1:4])
        self.assertEqual(parity.unreplayed_flags(args), args[4:])

    def test_paired_options(self):
        args = ['clang', '-mllvm', '-max-store-memset=4294967294',
                '-mllvm', '-future-llvm-option']
        self.assertEqual(parity.target_flags(args), args[1:3])
        self.assertEqual(parity.unreplayed_flags(args), args[3:])

    def test_unreplayed_flag_blocks_acceptance(self):
        manifest = self.root / 'manifest.jsonl'
        row = json.loads(manifest.read_text())
        row['unreplayed_flags'] = ['-mfuture-feature']
        manifest.write_text(json.dumps(row))
        with mock.patch.object(parity, 'compare_one', return_value=dict(row, status='exact')):
            self.assertEqual(parity.check(self.options), 1)

    def test_source_mode(self):
        args = ['clang', '-nostdinc', '-Iinc', '-include', 'force.h', '-DDEBUG=1',
                '-std=gnu11', '-fexperimental-late-parse-attributes', '-fstrict-flex-arrays=3',
                '-fno-asynchronous-unwind-tables', '-fasynchronous-unwind-tables', '-pthread',
                '-Wp,-MMD,.k.d', '-MF', 'original.d', '-c', 'src/test.c', '-o', 'original.o']
        self.assertEqual(parity.source_flags(args), args[1:6])
        self.assertEqual(parity.target_flags(args), args[6:12])
        self.assertEqual(parity.unreplayed_flags(args), [])
        db = self.root / 'db.json'
        db.write_text(json.dumps([dict(arguments=args, file='src/test.c', directory=str(self.root))]))
        self.options.source_db = db
        manifest = self.root / 'manifest.jsonl'
        row = json.loads(manifest.read_text())
        row.update(command_sha256=parity.digest(json.dumps(args).encode()), flags=args[6:12])
        manifest.write_text(json.dumps(row) + '\n')
        (self.root / 'src').mkdir()
        (self.root / 'src/test.c').write_text('#include "input.h"\n')
        calls = []

        def compile_source(cmd, **kwargs):
            self.assertEqual(kwargs['cwd'], self.root)
            self.assertEqual(cmd[cmd.index('-c') + 1], 'src/test.c')
            self.assertNotIn('original.d', cmd)
            self.assertNotIn('original.o', cmd)
            self.assertNotIn('-Wp,-MMD,.k.d', cmd)
            self.assertIn('force.h', cmd)
            calls.append(cmd)
            Path(cmd[-1]).write_bytes(self.ref)
            return subprocess.CompletedProcess(cmd, 0, b'', b'')

        with mock.patch.object(subprocess, 'run', side_effect=compile_source):
            self.assertEqual(parity.check(self.options), 0)
        self.assertEqual(len(calls), 2)
        self.assertEqual(json.loads(self.options.report.read_text())['mode'], 'source')
        self.options.report.unlink()
        args.insert(1, '-DCHANGED')
        db.write_text(json.dumps([dict(arguments=args, file='src/test.c', directory=str(self.root))]))
        with mock.patch.object(subprocess, 'run') as run:
            self.assertEqual(parity.check(self.options), 1)
            run.assert_not_called()

    def test_capture_records_original_source(self):
        driver = 'clang'
        (self.root / 'test.c').write_bytes(self.source)
        (self.root / 'test.o').write_bytes(self.ref)
        entry = dict(directory=str(self.root), file='test.c',
                     arguments=[driver, '-c', 'test.c', '-o', 'test.o'])
        db = self.root / 'db.json'
        db.write_text(json.dumps([entry]))
        dest = self.root / 'inputs'
        with mock.patch.object(subprocess, 'check_output', return_value='clang version test'), \
                mock.patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, b'pp')):
            parity.capture(SimpleNamespace(root=dest, jobs=1, database=db,
                                           ccache_base_dir=None, verify_reference=False))
        row = json.loads((dest / 'manifest.jsonl').read_text())
        self.assertEqual(row['status'], 'ready')
        self.assertEqual(row['captured_source_sha256'], parity.digest(self.source))
        self.assertEqual(row['input_sha256'], parity.digest(b'pp'))
        self.assertNotIn('driver_sha256', row)

    def test_source_change_before_or_during_check(self):
        path = self.root / 'test.c'
        path.write_bytes(self.source)
        args = ['clang', '-c', 'test.c', '-o', 'test.o']
        entry = dict(directory=str(self.root), file='test.c', arguments=args)
        row = dict(json.loads((self.root / 'manifest.jsonl').read_text()), file='test.c',
                   command_sha256=parity.digest(json.dumps(args).encode()),
                   captured_source_sha256=parity.digest(self.source))
        def compile_then_change(cmd, **kwargs):
            path.write_bytes(b'int other;')
            Path(cmd[-1]).write_bytes(self.ref)
            return subprocess.CompletedProcess(cmd, 0, b'', b'')
        with mock.patch.object(subprocess, 'run', side_effect=compile_then_change) as run:
            for _ in range(2):
                result = parity.compare_one(row, self.root, ['gpucc'], self.root, 2, entry)
                self.assertEqual(result['status'], 'capture-changed')
            run.assert_called_once()

    def test_source_diagnostics(self):
        options = ['-Werror=vla', '-Wno-error=vla', '-Werror=date-time',
                   '-Werror=implicit-function-declaration', '-Werror=return-type',
                   '-Werror=missing-prototypes', '-Wno-return-type',
                   '-Werror=pointer-arith', '-Werror=empty-body', '-Werror=strict-prototypes',
                   '-Werror=incompatible-pointer-types', '-Werror=int-conversion',
                   '-Werror=implicit-int', '-Werror=ignored-qualifiers', '-Werror=format',
                   '-Werror=sizeof-array-div', '-Werror=implicit-fallthrough',
                   '-Werror=unknown-warning-option', '-Werror=unused-command-line-argument',
                   '-Werror=option-ignored', '-Werror=ignored-optimization-argument']
        args = ['gcc', *options, '-Werror=other', '-Werror']
        self.assertEqual(parity.source_flags(args), options)
        self.assertEqual(parity.unreplayed_errors(args), args[-2:])

    def test_warning_replay(self):
        options = ['-Wall', '-Wextra', '-Wunused', '-Wno-error', '-Wno-missing-field-initializers',
                   '-Wno-type-limits', '-Wno-tautological-constant-out-of-range-compare',
                   '-Wno-shift-negative-value', '-Wno-unterminated-string-initialization',
                   '-Wno-format-truncation', '-Wformat-overflow', '-Wno-error=maybe-uninitialized',
                   '-Wno-nonnull-compare', '-Wno-override-init', '-Wno-c2x-extensions',
                   '-Wno-sign-compare', '-Wno-pointer-to-enum-cast', '-Wno-unknown-pragmas',
                   '-Winvalid-pch', '-Wno-error=unused', '-Wunused-variable', '-Wno-unused-but-set-variable', '-Wno-unused-parameter',
                   '-Wenum-conversion', '-Wcast-function-type', '-Wno-pointer-sign',
                   '-Wmisleading-indentation', '-Wno-misleading-indentation',
                   '-Wno-unused-function', '-Wold-style-definition', '-Wundef', '-Werror=undef', '-Wno-undef', '-Wimplicit-fallthrough', '-Wformat', '-Wformat-security',
                   '-Wno-format-security', '-Wmissing-include-dirs', '-Wmissing-prototypes',
                   '-Wmissing-declarations', '-Werror=missing-declarations',
                   '-Wframe-larger-than=2048', '-Werror=frame-larger-than=0',
                   '-Wno-error=frame-larger-than', '-Wno-frame-larger-than']
        invalid = ['-Wframe-larger-than=', '-Wframe-larger-than=-1',
                   '-Wframe-larger-than=4294967296', '-Wframe-larger-than=1x']
        args = ['gcc', *options, *invalid]
        self.assertEqual(parity.source_flags(args), options)
        self.assertEqual(parity.unreplayed_warnings(args), invalid)
        self.assertEqual(parity.unreplayed_errors(args), [])

    def test_clang_exception_and_warning_flags(self):
        options = ['--no-default-config', '-fno-trapping-math', '-ffp-exception-behavior=maytrap']
        diagnostics = ['-Wabsolute-value', '-Wno-microsoft-enum-forward-reference']
        args = ['clang', *options, *diagnostics, '-fasync-exceptions']
        self.assertEqual(parity.target_flags(args), options)
        self.assertEqual(parity.source_flags(args), diagnostics)
        self.assertEqual(parity.unreplayed_warnings(args), [])
        self.assertEqual(parity.unreplayed_flags(args), ['-fasync-exceptions'])

    def test_gcc_warning_levels(self):
        options = ['-Wdeclaration-after-statement', '-Wempty-body', '-Wignored-qualifiers',
                   '-Winit-self', '-Wlogical-op', '-Wno-packed-not-aligned', '-Wpointer-arith',
                   '-Wformat=2', '-Wno-format-nonliteral', '-Werror=format=1', '-Werror=format-nonliteral',
                   '-Wshift-overflow=2', '-Wstrict-prototypes', '-Wunused-but-set-parameter',
                   '-Wunused-const-variable=1', '-Werror=unused-const-variable=2',
                   '-Wvla', '-Wwrite-strings', '-Werror=shift-overflow=1', '-Wno-error=shift-overflow']
        self.assertEqual(parity.target_flags(['gcc', '-pipe', '-O2']), ['-pipe', '-O2'])
        args = ['gcc', *options, '-Wshift-overflow=3']
        self.assertEqual(parity.source_flags(args), options)
        self.assertEqual(parity.unreplayed_warnings(args), ['-Wshift-overflow=3'])
        self.assertEqual(parity.unreplayed_errors(args), [])

    def test_diagnostic_options(self):
        args = ['clang', '-fdiagnostics-show-inlining-chain', '-fdiagnostics-color=always',
                '-fno-diagnostics-show-inlining-chain', '-fdiagnostics-color=never',
                '-fdiagnostics-color=unexpected', '-fdiagnostics-future',
                '--warning-suppression-mappings=/build/path.txt', '-Xclang']
        self.assertEqual(parity.source_flags(args), args[1:5] + [args[7]])
        self.assertEqual(parity.unreplayed_flags(args), args[5:7] + [args[8]])
        self.assertEqual(parity.unreplayed_flags(['cc', '--warning-suppression-mappings=']),
                         ['--warning-suppression-mappings='])

    def test_warning_report(self):
        line = b'gpucc: AArch64: warning: no previous prototype in f (TU 0) [-Wmissing-prototypes]'
        def compile_object(cmd, **kwargs):
            Path(cmd[cmd.index('-o') + 1]).write_bytes(self.ref)
            colored = line.replace(b'warning', b'\033[1;35mwarning\033[0m')
            return subprocess.CompletedProcess(cmd, 0, b'', (colored + b'\n') * 20)
        with mock.patch.object(subprocess, 'run', side_effect=compile_object):
            self.assertEqual(parity.check(self.options), 0)
        row = json.loads(self.options.report.read_text())
        self.assertEqual(row['warning_count'], 20)
        self.assertEqual(row['warnings'], [line.decode()] * 16)

    def test_warning_audit(self):
        args = ['gcc', '-Wunhandled', '-Wthread-safety', '-Wno-future', '-Werror=other',
                '-Werror=vla', '-Wa,-march=armv8-a', '-Wp,-MD,file.d', '-Wl,-z,now']
        self.assertEqual(parity.unreplayed_warnings(args), [args[1], args[3]])
        self.assertIn('-Wthread-safety', parity.source_flags(args))
        row = dict(id=0, compiler='gcc', status='exact', unreplayed_warnings=['-Wunhandled'])
        with mock.patch.object(parity, 'compare_one', return_value=row):
            self.assertEqual(parity.check(self.options), 1)

    def test_unreplayed_errors_block_acceptance(self):
        row = dict(id=0, compiler='clang', status='exact', unreplayed_errors=['-Werror=other'])
        with mock.patch.object(parity, 'compare_one', return_value=row):
            self.assertEqual(parity.check(self.options), 1)

    def test_source_options(self):
        for flag in ('-UDEBUG', '-Wp,-DMSG', '--sysroot=/other', '@extra.rsp'):
            with self.assertRaises(ValueError):
                parity.source_flags(['cc', flag, 'file.c'])

    def test_cxx_capture_and_rejection(self):
        driver = 'aarch64-linux-gnu-g++'
        version = driver + ' (GCC) 14.1.0'
        flags = ['-std=c++17', '-flifetime-dse=1', '-Wno-non-virtual-dtor']
        args = [driver, *flags, '-c', 'wrapper.cpp', '-o', 'wrapper.o']
        entry = dict(directory=str(self.root), file='wrapper.cpp', arguments=args)
        (self.root / 'wrapper.o').write_bytes(self.ref)
        (self.root / 'wrapper.cpp').write_bytes(b'namespace unsupported {}')
        pp = subprocess.CompletedProcess([], 0, b'namespace unsupported {}')
        with mock.patch.object(subprocess, 'run', return_value=pp):
            row = parity.capture_one((7, entry), self.root, {driver: version})
        self.assertEqual(row['status'], 'ready')
        self.assertEqual(row['flags'], flags[:2])
        self.assertEqual(row['unreplayed_flags'], [])
        self.assertEqual(parity.elf_profile(row), ('gnu', 'GCC: (GNU) 14.1.0'))
        failure = subprocess.CompletedProcess([], 1, b'', b'unsupported C++17 syntax')
        with mock.patch.object(subprocess, 'run', return_value=failure) as run:
            result = parity.compare_one(row, self.root, ['gpucc'], self.root, 1, entry)
        self.assertEqual(result['status'], 'rejected')
        self.assertEqual(result['unreplayed_warnings'], [])
        self.assertEqual(run.call_args.args[0][2:-2], [*flags, '-c', 'wrapper.cpp'])
        self.assertEqual(parity.unreplayed_flags([driver, '-std=c++20']), ['-std=c++20'])

    def test_reference_control(self):
        args = ['clang', '-MD', '-MF', 'original.d', '-o', 'original.o', '-c', 'unit.c']
        seen = set()

        def fake_compiler(cmd, **kwargs):
            self.assertEqual(kwargs['cwd'], self.root)
            self.assertEqual(cmd[:-1], ['clang', 'unit.c', '-c', '-o'])
            path = Path(cmd[-1])
            self.assertNotIn(path, seen)
            seen.add(path)
            path.write_bytes(next(outputs))

        for second, expected in [(b'a', 'same'), (b'b', 'unstable'), (b'c', 'different')]:
            outputs = iter((b'c' if expected == 'different' else b'a', second))
            with mock.patch.object(subprocess, 'run', side_effect=fake_compiler):
                result = parity.reference_control(args, self.root, parity.digest(b'a'))
            self.assertEqual(result['status'], expected)
            self.assertEqual(len(result['hashes']), 2)
        self.assertTrue(all(not path.exists() for path in seen))

    def test_lto_seed_does_not_replace_reference(self):
        driver = 'aarch64-linux-gnu-gcc'
        args = [driver, '-flto=6', '-ffat-lto-objects', '-c', 'lto.c', '-o', 'lto.o']
        entry = dict(directory=str(self.root), file='lto.c', arguments=args)
        (self.root / 'lto.o').write_bytes(self.ref)
        (self.root / 'lto.c').write_bytes(self.source)
        controls = [dict(status='unstable'), dict(status='different')]
        with mock.patch.object(parity, 'reference_control', side_effect=controls) as probe, \
                mock.patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, b'input')) as pp:
            row = parity.capture_one((5, entry), self.root, {driver: 'gcc'}, probe_seed=True)
        self.assertEqual(probe.call_args_list[0].args[0], args)
        self.assertEqual(probe.call_args_list[1].args[0], args + ['-frandom-seed=' + row['probe_seed']])
        self.assertEqual(row['captured_source_sha256'], parity.digest(self.source))
        self.assertEqual(row['reference_control'], controls[0])
        self.assertEqual(row['seeded_control'], controls[1])
        self.assertEqual(row['flags'], args[1:3])
        self.assertEqual(pp.call_args.args[0], parity.preprocess_args(args))
        self.assertEqual((self.root / '5/reference.o').read_bytes(), self.ref)

    def test_reference_control_runs_the_compiler_behind_a_cache(self):
        # Stands in for a ccache link in PATH that always has a stored object.
        links = self.root / 'links'
        links.mkdir()
        fake = links / 'cached-cc'
        fake.write_text('#!/bin/sh\n'
                        'for o do :; done\n'
                        'if [ -n "$CCACHE_DISABLE" ]; then printf fresh; else printf stored; fi >"$o"\n')
        fake.chmod(0o755)
        args = ['cached-cc', '-c', 'test.c', '-o', 'test.o']
        path = str(links) + os.pathsep + os.environ['PATH']
        with mock.patch.dict(os.environ, PATH=path):
            os.environ.pop('CCACHE_DISABLE', None)
            fresh = parity.reference_control(args, self.root, parity.digest(b'fresh'))
            stored = parity.reference_control(args, self.root, parity.digest(b'stored'))
            self.assertNotIn('CCACHE_DISABLE', os.environ)
        self.assertEqual(fresh['status'], 'same')
        self.assertEqual(stored['status'], 'different')

    def test_reference_control_blocks_acceptance(self):
        manifest = self.root / 'manifest.jsonl'
        row = json.loads(manifest.read_text())
        row['reference_control'] = dict(status='unstable')
        manifest.write_text(json.dumps(row))
        with mock.patch.object(parity, 'compare_one', return_value=dict(row, status='exact')):
            self.assertEqual(parity.check(self.options), 1)

    def test_relative_inputs(self):
        base = self.root
        cwd = base / 'lane/obj'
        inc = base / 'lane/src/include'
        inc.mkdir(parents=True)
        src = str(base / 'lane/src/test.c')
        args = ['clang', '-I' + str(inc), '-include', str(inc / 'input.h'),
                '-isystem', '/usr/include', '-DNAME=' + src, '-o', str(base / 'original.o'), src]
        effective, name, maps = parity.relative_inputs(args, cwd, src, base)
        self.assertEqual(name, '../src/test.c')
        self.assertEqual(effective[1:4], ['-I../src/include', '-include', '../src/include/input.h'])
        self.assertEqual(effective[4:-1], args[4:-1])
        self.assertIn(f'-fmacro-prefix-map={base}/lane/src/=../src/', maps)
        self.assertEqual(parity.relative_inputs(args, cwd, src, None), (args, src, []))
        with self.assertRaises(ValueError):
            parity.relative_inputs(args, cwd, src, 'relative')

    def test_commands(self):
        entry = dict(command="/usr/bin/ccache clang -Wp,-MMD,.k.d -c -o k.o '-DVALUE=1 2' k.c")
        self.assertEqual(parity.preprocess_args(parity.command(entry)),
                         ['clang', '-DVALUE=1 2', 'k.c', '-E', '-P', '-o', '-'])
        entry = dict(arguments='ccache gcc -O3 -MD -MQ src.o -MF src.o.d -o src.o -c src.c'.split())
        self.assertEqual(parity.preprocess_args(parity.command(entry)),
                         ['gcc', '-O3', 'src.c', '-E', '-P', '-o', '-'])


if __name__ == '__main__':
    main()
