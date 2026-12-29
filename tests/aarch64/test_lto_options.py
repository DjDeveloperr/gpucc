"""Compare independently generated GCC 16 option and format sections."""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from arm64_parity import gcc_lto_sections

GCC = os.environ.get('AARCH64_GCC', 'aarch64-linux-gnu-gcc')


class LtoOptionsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.writer = cls.root / 'options'
        subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++17', '-Wall', '-Wextra', '-Werror',
                        '-I', ROOT / 'src', ROOT / 'tests/aarch64/lto-options.cpp', '-o', cls.writer],
                       check=True)

    def test_bounds(self):
        subprocess.run([self.writer], check=True)

    def test_explicit_configuration(self):
        seed = "-frandom-seed=" + "a'b " * 256
        for pie, codec, fat in [('pie', 'zlib', True), ('no-pie', 'zstd', False)]:
            flags = ['-flto', seed, '-ffat-lto-objects' if fat else '-fno-fat-lto-objects']
            data = subprocess.check_output([self.writer, pie, codec, *flags])
            self.assertEqual(data[:8], bytes([16, 0, 0, 0, int(not fat), 0, int(codec == 'zstd'), 0]))
            self.assertEqual(data[-1], 0)
            words = shlex.split(data[8:-1].decode())
            self.assertEqual('-fPIE' in words, pie == 'pie')
            self.assertEqual(words[-len(flags):], flags)

    def test_gcc_sections(self):
        if not shutil.which(GCC) or subprocess.check_output([GCC, '-dumpversion']).split(b'.')[0].strip() != b'16':
            self.skipTest('reference test requires AArch64 GCC 16')
        # Compiler configuration is independent of the reference objects.
        config = subprocess.check_output([GCC, '-v'], stderr=subprocess.STDOUT, env=dict(os.environ, LC_ALL='C'))
        pie = 'pie' if b'--enable-default-pie' in config else 'no-pie'
        codec = 'zstd' if b'zstd' in config.split(b'Supported LTO compression algorithms:')[-1] else 'zlib'
        cases = [
            ['-flto'],
            ['-flto=6', '-ffat-lto-objects', '-fvisibility=hidden', '-frandom-seed=0x1234',
             '-fcommon', '-O3'],
            ['-fPIC', '-O1', '-flto=auto', '-g3', '-mabi=lp64', '-Werror', '-std=c11',
             '-Wall', '-Wextra', '-DCOUNT=3', '-fno-common', '-fno-fat-lto-objects',
             '-fdebug-prefix-map=/source=/project', '-ffile-prefix-map=/build=.'],
            ['-O2', '-fno-pie', '-mgeneral-regs-only', '-flto=1', '-ffreestanding',
             '-fno-builtin', '-mno-outline-atomics', '-fno-stack-protector', '-mstrict-align',
             '-fno-omit-frame-pointer', '-mno-omit-leaf-frame-pointer', '-fno-unwind-tables',
             '-fno-asynchronous-unwind-tables', '-fno-strict-aliasing', '-march=armv8-a+crc',
             '-mbranch-protection=none', '-mcmodel=large', '-fno-strict-overflow',
             '-Wa,--noexecstack,--fatal-warnings'],
            ['-fno-openmp', '-flto=2', '-fno-openacc', '-fcf-protection=none', '-fpie',
             '-g1', '-ffat-lto-objects', '-fno-plt', '-fno-exceptions', '-Os',
             '-frandom-seed=first', "-frandom-seed=a'' b'c\\path\tµ", '-flto-partition=one'],
            ['-O0', '-fcommon', '-flto', '-ffat-lto-objects', '-O3', '-g', '-fno-common',
             '-fno-fat-lto-objects', '-fPIC', '-Werror', '-Werror=return-type', '-Wno-error',
             '-fno-PIE', '-mstrict-align', '-mno-strict-align', '-g0', '-flto-compression-level=1'],
            ['-mtune=neoverse-n1', '-O2', '-ffunction-sections', '-fdata-sections', '-flto=4',
             '-march=armv8.2-a+crypto', '-mlittle-endian', '-falign-functions=16',
             '--param=inline-unit-growth=30', '-fno-inline', '-Wno-error=unused-variable'],
            ['-flto', '-flto=auto', '-fno-lto', '-flto=3', '-fopenmp', '-fopenacc',
             '-march=armv8-a', '-march=armv9-a', '-mtune=cortex-a53', '-mtune=neoverse-n1',
             '-mabi=lp64', '-mlittle-endian', '-mabi=lp64', '-mlittle-endian',
             '-fcf-protection=none', '-fcf-protection=none', '-DVALUE=', '-fdebug-prefix-map=/build=',
             '-frandom-seed=trailing=', '-g3', '-g2', '-Og'],
        ]
        for flags in cases:
            with self.subTest(flags=flags):
                generated = subprocess.check_output([self.writer, pie, codec, *flags])
                subprocess.run([GCC, *flags, '-x', 'c', '-c', '-', '-o', 'test.o'],
                               input=b'int inc(int x) { return x + 1; }\n', cwd=self.root, check=True)
                _, sections, _ = gcc_lto_sections((self.root / 'test.o').read_bytes())
                self.assertEqual(generated[:8], bytes(sections[b'.gnu.lto_.lto']))
                self.assertEqual(generated[8:], bytes(sections[b'.gnu.lto_.opts']))


if __name__ == '__main__':
    unittest.main()
