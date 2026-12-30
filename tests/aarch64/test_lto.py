"""Small CPU-only tests of the LTO serializer and GCC reference diagnostics."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import arm64_parity as parity

GCC = os.environ.get('AARCH64_GCC', 'aarch64-linux-gnu-gcc')
SOURCE = """
extern int import(int);
extern int weak_import __attribute__((weak));
extern int storage;
int tentative[3];
int bss __attribute__((nocommon));
int initialized = 7;
int weak_object __attribute__((weak));
int protected __attribute__((visibility("protected"))) = 1;
int internal __attribute__((visibility("internal"))) = 2;
__attribute__((weak)) int weak(int x) { return x+weak_import; }
int entry(int x) { return import(x)+storage; }
"""


class LtoTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.writer = cls.root / 'test-writer'
        subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++17', '-Wall', '-Wextra', '-Werror',
                        '-I', ROOT / 'src', ROOT / 'tests/aarch64/lto-symbols.cpp', '-o', cls.writer],
                       check=True)
        (cls.root / 'test.c').write_text(SOURCE)

    def test_writer(self):
        subprocess.run([self.writer], check=True)

    def reference(self):
        if not shutil.which(GCC) or subprocess.check_output([GCC, '-dumpversion']).strip().split(b'.')[0] != b'16':
            self.skipTest('reference test requires AArch64 GCC 16')
        self.args = [GCC, '-flto=6', '-ffat-lto-objects', '-fvisibility=hidden',
                     '-frandom-seed=0x1234', '-fcommon', '-O3', '-c', 'test.c', '-o', 'test.o']
        subprocess.run(self.args, cwd=self.root, env=dict(os.environ, CCACHE_DISABLE='1'), check=True)
        return (self.root / 'test.o').read_bytes()

    def test_plugin_tables(self):
        data = self.reference()
        unit, sections, _ = parity.gcc_lto_sections(data)
        self.assertEqual(unit, b'1234')
        # Ask GCC's linker plugin for the tree slots. The writer receives no
        # object data, names, symbol attributes or pre-encoded records.
        subprocess.run([GCC, '-flto=1', '-nostdlib', '-r', '-save-temps', 'test.o', '-o', 'partial.o'],
                       cwd=self.root, check=True)
        lines = (self.root / 'partial.o.res').read_text().splitlines()
        self.assertEqual(lines[:2], ['1', 'test.o 11'])
        slots = {}
        for line in lines[2:]:
            slot, identifier, _, name = line.split()
            self.assertEqual(identifier, unit.decode())
            slots[name] = slot
        names = ('weak', 'entry', 'internal', 'protected', 'weak_object', 'initialized',
                 'bss', 'tentative', 'weak_import', 'storage', 'import')
        generated = subprocess.check_output([self.writer, *(slots[name] for name in names)])
        table = sections[b'.gnu.lto_.symtab']
        self.assertEqual(generated[:len(table)], table)
        self.assertEqual(generated[len(table):], sections[b'.gnu.lto_.ext_symtab'])

    def test_id_only_requires_every_other_byte_to_match(self):
        data = self.reference()
        unit, sections, positions = parity.gcc_lto_sections(data)
        self.assertIn(b'.gnu.lto_entry.7', sections)
        self.assertFalse(parity.gcc_lto_diff(data, data)['id_only'])
        changed = bytearray(data)
        for start in positions:
            changed[start:start + len(unit)] = b'abcd'
        self.assertTrue(parity.gcc_lto_diff(data, changed)['id_only'])
        changed[48] ^= 1  # ELF flags outside the LTO streams
        diff = parity.gcc_lto_diff(data, changed)
        self.assertFalse(diff['id_only'])
        self.assertEqual(diff['changed_count'], 0)
        changed[48] ^= 1
        changed[data.index(sections[b'.gnu.lto_.symtab'])] ^= 1
        diff = parity.gcc_lto_diff(data, changed)
        self.assertFalse(diff['id_only'])
        self.assertEqual(diff['changed'], ['.gnu.lto_.symtab'])
        changed[positions[0]] = ord('0')
        self.assertIsNone(parity.gcc_lto_diff(data, changed))  # inconsistent IDs
        self.assertIsNone(parity.gcc_lto_diff(data, data[:-1]))

    def test_seeded_controls_preserve_original_verdict(self):
        original = self.reference()
        args = ['-frandom-seed=0x5678' if a.startswith('-frandom-seed=') else a for a in self.args]
        result = parity.reference_control(args, self.root, parity.digest(original), original)
        self.assertEqual(result['status'], 'different')
        self.assertEqual(result['lto_repeat']['changed_count'], 0)
        self.assertEqual(result['lto_vs_reference']['units'], ['1234', '5678'])
        self.assertIn('.gnu.lto_.opts', result['lto_vs_reference']['changed'])
        self.assertFalse(result['lto_vs_reference']['id_only'])


if __name__ == '__main__':
    unittest.main()
