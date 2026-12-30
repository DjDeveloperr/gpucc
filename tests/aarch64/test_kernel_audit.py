"""CPU-only tests with real thin archives and small synthetic ELF fixtures."""
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_kernel_audit as kernel


def obj(tag):
    # ELF64 AArch64 with a null symbol, an empty string table and trailing
    # distinguishing bytes. No target compiler or linker is needed.
    data = bytearray(b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x01\0\xb7\0' + bytes(76))
    struct.pack_into('<Q', data, 40, len(data))
    struct.pack_into('<HHH', data, 52, 64, 0, 0)
    struct.pack_into('<HHH', data, 58, 64, 3, 2)
    data.extend(bytes(64))
    data.extend(struct.pack('<IIQQQQIIQQ', 0, 2, 0, 0, 64, 24, 2, 1, 8, 24))
    data.extend(struct.pack('<IIQQQQIIQQ', 0, 3, 0, 0, 88, 1, 0, 0, 1, 0))
    return bytes(data) + tag.encode()


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def jsonl(path, rows):
    path.write_text(''.join(json.dumps(row) + '\n' for row in rows))


class KernelAuditTest(unittest.TestCase):
    names = ['a/item.o', 'b/item.o']
    driver = 'b' * 64

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.ref, self.tree = self.root / 'orig', self.root / 'tree'
        self.opt = SimpleNamespace(reference=self.ref, tree=self.tree, ar='ar', select=[], run=[],
                                   base=self.root, members=None, image=None, build_log=None, boot_log=[],
                                   before=None, prepare=None, require_full=False, marker='ARM64_INIT_OK')
        for root in [self.ref, self.tree]:
            write(root / '.config', b'CONFIG_ARM64=y\n')
            write(root / 'System.map', b'')
            write(root / '.vmlinux.o.cmd', b'savedcmd_vmlinux.o := ld -r -o vmlinux.o '
                  b'--whole-archive vmlinux.a --no-whole-archive\n')
            for name in ('vmlinux.unstripped', 'vmlinux', kernel.IMAGE):
                filename = Path(name).with_name('.' + Path(name).name + '.cmd')
                write(root / filename, f'savedcmd_{name} := tool {name}\n'.encode())
            for i, name in enumerate(self.names):
                source = name[:-2] + ('.c' if i == 0 else '.S')
                write(root / source, source.encode())
                write(root / name, obj(name))
                write(root / Path(name).with_name('.item.o.cmd'),
                      (f'savedcmd_{name} := cc -c -o {name} {source}\n\n'
                       f'source_{name} := {source}\n').encode())
            self.archive(root, self.names)

    def archive(self, root, names, flags='qcST'):
        (root / 'vmlinux.a').unlink(missing_ok=True)
        subprocess.run(['ar', flags, 'vmlinux.a', *names], cwd=root, check=True)

    def run_files(self, label, names):
        root = self.root / label
        rows, manifest = [], []
        for i, name in enumerate(names):
            source = name[:-2] + ('.c' if name == self.names[0] else '.S')
            src = (self.ref / source).read_bytes()
            ref = (self.ref / name).read_bytes()
            live = obj('gpu') if name == self.names[0] else ref
            write(self.tree / name, live)
            write(root / 'objects' / f'{i}.o', live)
            write(root / 'input' / str(i) / 'reference.o', ref)
            write(root / 'input' / str(i) / Path(source).name, src)
            sha = kernel.digest(ref)
            args = ['cc', '-c', '-o', name, source]
            record = dict(id=i, file=source, output=name, reference_sha256=sha, status='ready',
                          command_sha256=kernel.digest(json.dumps(args).encode()),
                          captured_source_sha256=kernel.digest(src), input_sha256=kernel.digest(src),
                          reference_control=dict(status='same', hashes=[sha, sha]), unreplayed_flags=[])
            manifest.append(record)
            rows.append(dict(record, mode='source', runs=3, source_sha256=kernel.digest(src),
                             driver_sha256=self.driver, daemon=False, unreplayed_errors=[],
                             unreplayed_warnings=[], candidate_sha256=kernel.digest(live),
                             status='exact' if live == ref else 'different'))
        (root / 'input/count').write_text(str(len(rows)))
        jsonl(root / 'input/manifest.jsonl', manifest)
        jsonl(root / 'report.jsonl', reversed(rows))
        self.opt.run.append((root, self.driver))
        return rows

    def select(self, *lines):
        file = self.root / f'list{len(self.opt.select)}'
        file.write_text('\n'.join(lines) + '\n')
        self.opt.select.append(file)

    def prepare(self):
        self.opt.prepare = self.root / 'before'
        result = kernel.audit(self.opt)
        self.opt.before, self.opt.prepare = self.opt.prepare, None
        return result['nonce']

    def link(self, nonce='old'):
        elf = bytearray(obj('linked'))
        write(self.tree / 'vmlinux.o', elf)
        elf[16] = 2
        for name in ['vmlinux.unstripped', 'vmlinux']:
            write(self.tree / name, elf)
        image = bytes(56) + b'ARM\x64' + bytes(4)
        write(self.tree / kernel.IMAGE, image)
        self.opt.image = self.root / 'Image'
        write(self.opt.image, image)
        self.opt.build_log = self.root / 'build.log'
        write(self.opt.build_log, b' LD vmlinux.o\n LD vmlinux.unstripped\n OBJCOPY arch/arm64/boot/Image\n')
        self.opt.boot_log = [self.root / 'boot.log']
        cmd = f'Kernel command line: gpucc_audit={nonce}.{kernel.digest(image)}\n'
        write(self.opt.boot_log[0], b'Linux version 1\n' + cmd.encode() + b'ARM64_INIT_OK\n')

    def test_legacy_selections_and_historical_logs(self):
        self.run_files('run', self.names)
        self.opt.run = []
        self.select('run/objects/0.o a/item.o')
        self.select('run/objects/1.o b/item.o')
        self.opt.members = self.root / 'members'
        self.opt.members.write_text(''.join(str(self.tree / n) + '\n' for n in self.names))
        self.link()
        result = kernel.audit(self.opt)
        self.assertFalse(result['link']['fresh_link'])
        self.assertFalse(result['link']['tagged_boot'])
        self.assertEqual(result['coverage']['counts']['all'],
                         dict(total=2, reference=0, selected=2, selected_exact=1, selected_only=2,
                              gpu=0, gpu_exact=0, changed=1))
        self.opt.members.write_text('')
        with self.assertRaisesRegex(ValueError, 'listing'):
            kernel.audit(self.opt)

    def test_mixed_verified_and_legacy(self):
        self.run_files('run', [self.names[0]])
        self.select('run/objects/0.o a/item.o')
        write(self.root / 'legacy.o', obj(self.names[1]))
        self.select('legacy.o b/item.o')
        coverage = kernel.audit(self.opt)['coverage']
        self.assertEqual(coverage['counts']['.c']['gpu'], 1)
        self.assertEqual(coverage['counts']['.S']['selected_only'], 1)
        self.assertFalse(coverage['single_run_complete'])

    def test_single_run_fresh_link_and_tagged_boot(self):
        self.run_files('run', self.names)
        self.link(self.prepare())
        self.opt.require_full = True
        result = kernel.audit(self.opt)
        self.assertTrue(result['link']['tagged_boot'])
        self.assertTrue(result['coverage']['single_run_complete'])
        self.assertEqual(result['coverage']['counts']['all']['gpu_exact'], 1)

    def test_mixed_reports_even_with_same_driver(self):
        for i, name in enumerate(self.names):
            self.run_files(str(i), [name])
        self.link(self.prepare())
        result = kernel.audit(self.opt)
        self.assertEqual(result['coverage']['counts']['all']['gpu'], 2)
        self.assertFalse(result['coverage']['single_run_complete'])
        self.opt.require_full = True
        with self.assertRaisesRegex(ValueError, 'one complete'):
            kernel.audit(self.opt)

    def test_incomplete_or_stale_reports(self):
        rows = self.run_files('run', self.names)
        report = self.root / 'run/report.jsonl'
        for change in [dict(id=1), dict(driver_sha256='d' * 64), dict(daemon=True), dict(status='exact'),
                       dict(status='rejected'), dict(mode='preprocessed'), dict(runs=1), dict(source_sha256=''),
                       dict(unreplayed_warnings=['-Wfoo']), dict(reference_control={}),
                       dict(candidate_hashes=[rows[0]['candidate_sha256']] * 2),
                       dict(candidate_hashes=[rows[0]['candidate_sha256']] * 2 + ['0' * 64]),
                       dict(candidate_sha256=''), dict(command_sha256=''), dict(output='b/item.o')]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                jsonl(report, [dict(rows[0], **change), rows[1]])
                kernel.audit(self.opt)
        jsonl(report, rows[:1])
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            kernel.audit(self.opt)

    def test_resident_report_requires_completed_matching_receipt(self):
        rows = self.run_files('run', self.names)
        report = self.root / 'run/report.jsonl'
        receipt = report.with_name('report.jsonl.resident.json')
        for row in rows:
            row.update(daemon=True, resident_pid=123)
        jsonl(report, rows)
        stamp = dict(pid=123, report_sha256=kernel.digest(report.read_bytes()), driver_sha256=self.driver)
        with self.assertRaises(ValueError):
            kernel.audit(self.opt)
        for change in (dict(pid=0), dict(pid=456), dict(driver_sha256='a'*64), dict(report_sha256='b'*64)):
            receipt.write_text(json.dumps(dict(stamp, **change)))
            with self.subTest(change=change), self.assertRaises(ValueError):
                kernel.audit(self.opt)
        receipt.write_text(json.dumps(stamp))
        self.assertEqual(kernel.audit(self.opt)['coverage']['counts']['all']['gpu'], 2)
        rows[1]['resident_pid'] = 456
        jsonl(report, rows)
        stamp['report_sha256'] = kernel.digest(report.read_bytes())
        receipt.write_text(json.dumps(stamp))
        with self.assertRaises(ValueError):
            kernel.audit(self.opt)

    def test_tampered_files(self):
        self.run_files('run', self.names)
        for path in ['run/input/0/reference.o', 'run/input/0/item.c', 'run/objects/0.o',
                     'tree/a/item.o', 'tree/a/item.c', 'tree/a/.item.o.cmd', 'orig/a/item.o', 'tree/.config']:
            file = self.root / path
            data = file.read_bytes()
            with self.subTest(path=path), self.assertRaises(ValueError):
                file.write_bytes(data + b'x')
                kernel.audit(self.opt)
            file.write_bytes(data)

    def test_bad_archive(self):
        self.run_files('run', self.names)
        for names, flags in [(self.names[:1], 'qcST'), (self.names[::-1], 'qcST'),
                             (self.names * 2, 'qcST'), (self.names, 'qcS'),
                             (['../orig/a/item.o', self.names[1]], 'qcST')]:
            with self.subTest(names=names, flags=flags), self.assertRaises(ValueError):
                self.archive(self.tree, names, flags)
                kernel.audit(self.opt)

    def test_rejected_nonmember_duplicate_and_alias(self):
        write(self.root / 'x.o', obj(self.names[0]))
        for lines in [('x.o a/item.o', 'x.o a/item.o'), ('x.o missing.o',), ('x.o ../a/item.o',),
                      ('tree/a/item.o a/item.o',), ('orig/a/item.o a/item.o',)]:
            self.opt.select = []
            self.select(*lines)
            with self.subTest(lines=lines), self.assertRaises(ValueError):
                kernel.audit(self.opt)

    def test_unlisted_change_and_replaced_equal_bytes(self):
        self.run_files('run', [self.names[0]])
        path = self.tree / self.names[1]
        write(path, obj('other'))
        with self.assertRaisesRegex(ValueError, 'unlisted'):
            kernel.audit(self.opt)
        write(path, obj(self.names[1]))
        nonce = self.prepare()
        path.unlink()
        write(path, obj(self.names[1]))
        self.link(nonce)
        with self.assertRaisesRegex(ValueError, 'after preparation'):
            kernel.audit(self.opt)

    def test_auxiliary_archive_and_link_command(self):
        self.run_files('run', self.names)
        for root in (self.tree, self.ref):
            write(root / 'extra.o', obj('extra'))
            subprocess.run(['ar', 'qcST', 'extra.a', 'extra.o'], cwd=root, check=True)
            cmd = root / '.vmlinux.o.cmd'
            cmd.write_text(cmd.read_text().rstrip() + ' --start-group extra.a --end-group\n')
        self.link()
        result = kernel.audit(self.opt)
        self.assertEqual(result['coverage']['counts']['all']['total'], 2)
        self.assertEqual(list(result['inputs']['auxiliary']), ['extra.o'])
        write(self.tree / 'extra.o', obj('new'))
        with self.assertRaisesRegex(ValueError, 'auxiliary'):
            kernel.audit(self.opt)
        for root in (self.tree, self.ref):
            cmd = root / '.vmlinux.o.cmd'
            cmd.write_text(cmd.read_text().replace('--whole-archive', ''))
        with self.assertRaisesRegex(ValueError, 'whole-archive'):
            kernel.audit(self.opt)

    def test_omitting_identical_member_after_preparation(self):
        self.run_files('run', self.names)
        nonce = self.prepare()
        self.select('run/objects/0.o a/item.o')
        self.link(nonce)
        with self.assertRaisesRegex(ValueError, 'after preparation'):
            kernel.audit(self.opt)

    def test_absolute_parent_source_path(self):
        folder = self.ref / 'b'
        src = folder / 'item.S'
        arg = folder / 'nested/../item.S'
        self.assertFalse(kernel.source_matches(src, arg))
        (folder / 'nested').mkdir()
        self.assertTrue(kernel.source_matches(src, arg))
        self.assertFalse(kernel.source_matches(self.tree / 'b/item.S', arg))
        (folder / 'nested').rmdir()
        (self.tree / 'b/subdir').mkdir()
        (folder / 'nested').symlink_to(self.tree / 'b/subdir')
        self.assertFalse(kernel.source_matches(src, arg))

    def test_wrong_target_and_wrong_architecture(self):
        self.run_files('run', self.names)
        self.select('run/objects/0.o a/item.o', 'run/objects/1.o other.o')
        with self.assertRaisesRegex(ValueError, 'report target'):
            kernel.audit(self.opt)
        self.opt.select.clear()
        write(self.tree / self.names[1], bytes(64))
        with self.assertRaisesRegex(ValueError, 'AArch64'):
            kernel.audit(self.opt)

    def test_cli_summary_and_exclusive_output(self):
        self.run_files('run', self.names)
        output = self.root / 'private.json'
        cmd = [sys.executable, '-B', kernel.__file__, self.ref, self.tree, '--run', self.root / 'run',
               self.driver, '--output', output]
        result = json.loads(subprocess.check_output(cmd))
        self.assertNotIn('inputs', result)
        self.assertEqual(json.loads(output.read_text())['coverage'], result['coverage'])
        self.assertNotEqual(subprocess.run(cmd, capture_output=True).returncode, 0)

    def test_wrong_or_stale_link_and_boot_evidence(self):
        self.run_files('run', self.names)
        nonce = self.prepare()
        self.link()
        with self.assertRaisesRegex(ValueError, 'token'):
            kernel.audit(self.opt)
        self.link(nonce)
        log = self.opt.boot_log[0]
        for data in [b'Linux version 1\n', log.read_bytes() + b'WARNING: failed']:
            with self.assertRaisesRegex(ValueError, 'boot log'):
                write(log, data)
                kernel.audit(self.opt)
        self.link(nonce)
        self.opt.boot_log *= 2
        with self.assertRaisesRegex(ValueError, 'duplicate boot'):
            kernel.audit(self.opt)
        self.link(nonce)
        self.opt.image.write_bytes(b'other Image')
        with self.assertRaisesRegex(ValueError, 'saved Image'):
            kernel.audit(self.opt)
        self.link(nonce)
        self.opt.build_log.write_bytes(b' LD vmlinux.o\n')
        with self.assertRaisesRegex(ValueError, 'Kbuild'):
            kernel.audit(self.opt)
        self.link(nonce)
        os.utime(self.tree / 'vmlinux.o', ns=(1, 1))
        with self.assertRaisesRegex(ValueError, 'stale vmlinux.o'):
            kernel.audit(self.opt)


if __name__ == '__main__':
    unittest.main()
