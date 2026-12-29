"""Read-only Kbuild Rust inventory tests. No compiler or external build required."""
from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import sys
import tempfile
from unittest import TestCase, main

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_linux_rust as rust


class RustInventoryTest(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.obj = self.root / 'obj'
        self.src = self.root / 'src'
        self.src.mkdir()
        (self.obj / 'drivers').mkdir(parents=True)
        (self.obj / 'rust').mkdir()
        (self.obj / '.config').write_text('CONFIG_RUSTC_VERSION_TEXT="rustc test"\n')
        (self.src / 'device.rs').write_text('mod helper;')
        (self.src / 'helper.rs').write_text('')
        (self.obj / 'cfg').write_text('--cfg=CONFIG_TEST\n')
        self.object = self.obj / 'drivers/device.o'
        self.object.write_bytes(b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x01\x00\xb7\x00' + bytes(44))
        (self.obj / 'rust/libdevice.rmeta').write_bytes(b'metadata')
        self.target = self.obj / 'drivers/.device.o.cmd'
        self.target.write_text(
            'savedcmd_drivers/device.o := OBJTREE=/build/obj RUST_MODFILE=drivers/device '
            'cache /tools/rustc --target=aarch64-unknown-none-softfloat --cfg=\'feature="x y"\' '
            '--extern kernel @./cfg --edition=2021 \\\n'
            ' --crate-type rlib --emit=dep-info=drivers/.device.o.d '
            '--emit obj=drivers/device.o,metadata=rust/libdevice.rmeta '
            '/build/src/device.rs ;llvm-objcopy -W symbol drivers/device.o\n'
            'source_drivers/device.o := /build/src/device.rs\n'
            'deps_drivers/device.o := \\\n'
            '  $(wildcard include/config/TEST) \\\n'
            '  /build/src/helper.rs \\\n\n'
            'drivers/device.o: $(deps_drivers/device.o)\n')
        self.host = self.obj / 'rust/.libmac.so.cmd'
        self.host.write_text('cmd_rust/libmac.so := rustc --crate-type=proc-macro --crate-name mac '
                             '-o rust/libmac.so /build/src/device.rs\n')
        (self.obj / 'rust/libmac.so').write_bytes(b'host')
        self.maps = [(Path('/build/src'), self.src)]

    def inventory(self):
        return rust.inventory(self.obj, self.maps)

    def cli(self, output, *args):
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            return rust.main([str(self.obj), str(self.root/output), '--map', f'/build/src={self.src}', *args])

    def test_inventory_and_exit(self):
        (self.obj / '.rsa.o.cmd').write_text('cmd_rsa.o := cc -MF .rsa.o.d -c rsa.c\n')
        (self.obj / '.bindings.rs.cmd').write_text('savedcmd_bindings.rs := bindgen -o bindings.rs\n')
        (self.obj / '.asm.rs.cmd').write_text('savedcmd_asm.rs := cc -E asm.rs.S >asm.rs\n')
        self.assertEqual(self.cli('a'), 1)
        self.assertEqual(self.cli('b'), 1)
        self.assertEqual((self.root/'a').read_bytes(), (self.root/'b').read_bytes())
        report = json.loads((self.root/'a').read_text())
        self.assertEqual(report['summary']['status'], {'unsupported-language': 2})
        self.assertEqual(report['summary']['roles'], {'host': 1, 'target': 1})
        self.assertEqual(report['version'], 'rustc test')
        target, host = report['units']
        self.assertEqual(target['output'], 'drivers/device.o')
        self.assertEqual(target['crate'], 'device')
        self.assertEqual(target['input_count'], 3)
        self.assertEqual(target['extern'], ['kernel'])
        self.assertTrue(target['postprocess'])
        self.assertEqual(target['reference_sha256'], rust.digest(self.object.read_bytes()))
        self.assertEqual(target['products_sha256']['rust/libdevice.rmeta'], rust.digest(b'metadata'))
        self.assertEqual(host['crate'], 'mac')
        self.assertIsNone(host['target'])
        self.assertEqual(self.cli('c', '--baseline', str(self.root/'a')), 1)
        summary = json.loads((self.root/'c').read_text())['summary']
        self.assertEqual(summary['snapshots'], {'identical': 2})
        self.assertEqual(summary['status'], {'unsupported-language': 2})
        with self.assertRaises(SystemExit):
            self.cli('c')

    def test_drift(self):
        for path, key in [(self.src/'helper.rs', 'inputs_sha256'), (self.obj/'cfg', 'inputs_sha256'),
                          (self.object, 'products_sha256'), (self.obj/'rust/libdevice.rmeta', 'products_sha256'),
                          (self.obj/'.config', 'config_sha256'), (self.target, 'command_sha256')]:
            with self.subTest(path=path):
                previous = self.inventory()
                if path == self.target:
                    path.write_text(path.read_text().replace('-W symbol', '-W another'))
                else:
                    path.write_bytes(path.read_bytes() + b'x')
                report = self.inventory()
                rust.compare(report, previous)
                row = report['units'][0]
                self.assertEqual(row['snapshot'], 'changed')
                self.assertIn(key, row['changed'])
                self.assertEqual(row['status'], 'unsupported-language')
                if key == 'products_sha256':
                    self.assertEqual(row['changed_products'], [str(path.relative_to(self.obj))])

    def test_membership(self):
        both = self.inventory()
        self.host.unlink()
        one = self.inventory()
        rust.compare(one, both)
        self.assertEqual(one['removed'], ['rust/libmac.so'])
        rust.compare(both, one)
        self.assertEqual(both['units'][1]['snapshot'], 'added')

    def test_missing_and_invalid_inputs_never_match(self):
        (self.src/'helper.rs').unlink()
        (self.obj/'cfg').unlink()
        self.object.write_bytes(b'wrong architecture')
        (self.obj/'rust/libmac.so').unlink()
        self.assertEqual(self.cli('incomplete'), 2)
        report = self.inventory()
        rust.compare(report, self.inventory())
        target, host = report['units']
        self.assertEqual(len(target['errors']), 3)
        self.assertIsNone(host['reference_sha256'])
        for row in report['units']:
            self.assertEqual(row['snapshot'], 'incomplete')
            self.assertEqual(row['status'], 'unsupported-language')

    def test_reject_bad_baseline(self):
        report = self.inventory()
        baseline = self.inventory()
        baseline['units'].append(baseline['units'][0])
        with self.assertRaises(ValueError):
            rust.compare(report, baseline)
        baseline = self.inventory()
        baseline['units'][0]['status'] = 'exact'
        with self.assertRaises(ValueError):
            rust.compare(report, baseline)

    def test_target_and_path_validation(self):
        original = self.target.read_text()
        flag = '--target=aarch64-unknown-none-softfloat'
        for replacement in ('--target x86_64-unknown-linux-gnu', ''):
            self.target.write_text(original.replace(flag, replacement))
            row = self.inventory()['units'][0]
            self.assertTrue(row['errors'])
            self.assertEqual(row['status'], 'unsupported-language')
        self.target.write_text(original.replace('metadata=rust/libdevice.rmeta', 'metadata=../escape'))
        with self.assertRaisesRegex(ValueError, 'outside object tree'):
            self.inventory()

    def test_reject_ambiguous_or_empty_inventory(self):
        self.host.write_bytes(self.target.read_bytes())
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            self.inventory()
        self.host.unlink()
        original = self.target.read_text()
        for bad in (original.replace('obj=drivers/device.o', 'obj=other.o'),
                    original.replace('rustc', 'unknown'), original.replace('kernel', '"kernel'),
                    original.replace('source_drivers/device.o := /build/src/device.rs',
                                     'source_drivers/device.o := /build/src/helper.rs'),
                    original + original, ''):
            with self.assertRaises(ValueError):
                self.target.write_text(bad)
                self.inventory()


if __name__ == '__main__':
    main()
