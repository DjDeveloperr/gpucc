#!/usr/bin/env python3
"""Check trusted Linux library captures and gpucc source build together at EL1."""
import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from arm64_parity import digest, is_arm_object

MEMBERS = ('div64', 'gcd', 'lcm', 'int_log', 'int_pow', 'int_sqrt', 'reciprocal_div', 'rational')


SUITES = {
    'math': [f'lib/math/{m}.o' for m in MEMBERS],
    'fdt': [f'lib/fdt{suffix}.o' for suffix in
            ('', '_addresses', '_empty_tree', '_ro', '_rw', '_strerror', '_sw', '_wip')],
    'crc': [f'lib/crc/{m}.o' for m in ('crc7', 'crc8', 'crc16', 'crc-itu-t')],
    'lzo': [f'lib/lzo/{m}.o' for m in ('lzo1x_compress', 'lzo1x_compress_safe', 'lzo1x_decompress_safe')],
    'lz4': ['lib/lz4/lz4_compress.o', 'lib/lz4/lz4_decompress.o'],
    'zlib': ['lib/zlib_inflate/inffast.o', 'lib/zlib_inflate/inflate.o', 'lib/zlib_inflate/inftrees.o',
             'lib/zlib_deflate/deflate.o', 'lib/zlib_deflate/deftree.o'],
}


def objects(capture, report, candidates, suite='math'):
    """Reject missing, repeated, stale or unstable members on either side."""
    rows = [json.loads(line) for line in report.read_text().splitlines()]
    if sorted(r['id'] for r in rows) != list(range(len(rows))):
        raise ValueError('invalid archive member indices')
    required = SUITES[suite]
    if suite != 'math':
        # Captures can include other libraries and assembly.
        rows = [r for r in rows if r['output'] in required]
    if sorted(r['output'] for r in rows) != sorted(required):
        raise ValueError(f'expected one of each required {suite} object')
    result = []
    for row in rows:
        if (row['status'] not in ('different', 'exact') or row.get('mode') != 'source'
                or row.get('runs', 0) < 2 or row.get('reference_control', {}).get('status') != 'same'
                or any(row.get(key) != [] for key in ('unreplayed_flags', 'unreplayed_errors', 'unreplayed_warnings'))):
            raise ValueError(f"missing stable source build or reference control for {row['output']}")
        for flag in row['flags']:
            if flag.startswith('-mstack-protector-guard-offset=') and not 0 <= int(flag.split('=')[1]) <= 4088:
                raise ValueError('stack guard outside the test task page')
        idx = str(row['id'])
        ref, gpu = capture/idx/'reference.o', candidates/(idx + '.o')
        for path, kind in ((ref, 'reference'), (gpu, 'candidate')):
            data = path.read_bytes()
            if digest(data) != row[kind + '_sha256'] or not is_arm_object(data):
                raise ValueError(f'changed or invalid object {path}')
        result.append((ref, gpu))
    return zip(*result)


def run(refs, candidates, work, suite='math'):
    sources = Path(__file__).resolve().parents[1]/'tests'/'aarch64'
    # Rename only the definitions in a temporary reference link. Calls
    # between library members (e.g. lcm -> gcd) stay on the same side.
    plain = work/'reference.o'
    subprocess.run(['aarch64-linux-gnu-ld', '-r', *refs, '-o', plain], check=True)
    names = subprocess.check_output(['aarch64-linux-gnu-nm', '-g', '--defined-only', plain], text=True)
    definitions = [line.split()[2] for line in names.splitlines() if line.strip()]
    mapping = work/'rename'
    mapping.write_text(''.join(f'{name} ref_{name}\n' for name in definitions))
    renamed = work/'renamed.o'
    subprocess.run(['aarch64-linux-gnu-objcopy', '--redefine-syms', mapping, plain, renamed], check=True)
    image = work/f'{suite}.elf'
    harness = ([f'-DTEST_{suite.upper()}', sources/'linux-block.c'] if suite in ('lzo', 'lz4')
               else [sources/f'linux-{suite}.c'])
    subprocess.run(['aarch64-linux-gnu-gcc', '-ffreestanding', '-mgeneral-regs-only',
                    '-fno-stack-protector', '-O2', '-nostdlib', '-static', '-Wl,-Ttext=0x40080000',
                    '-Wl,--build-id=none', sources/'linux-math-start.S', *harness,
                    renamed, *candidates, '-lgcc', '-o', image], check=True)
    result = subprocess.run(['qemu-system-aarch64', '-machine', 'virt', '-cpu', 'max',
                             '-nographic', '-nodefaults', '-no-reboot', '-semihosting-config',
                             'enable=on,target=native', '-kernel', image],
                            text=True, capture_output=True, timeout=30)
    output = (result.stdout + result.stderr).strip()
    if result.returncode or output != 'LIB_OK':
        raise SystemExit(f'EL1 {suite} check failed ({result.returncode}): {output}')
    cases = {'math': '65,536 input pairs across eight objects',
             'fdt': '128 device tree round trips across eight objects',
             'crc': '512 CRC8 tables and 16,384 inputs across four checksum functions',
             'lzo': '168 LZO and LZO-RLE compression and decompression cases',
             'lz4': '168 LZ4 compression and decompression cases',
             'zlib': '24 compression and decompression cases'}
    print(f'Linux ARM64 {suite} passed for {cases[suite]}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('report', type=Path)
    parser.add_argument('candidates', type=Path)
    parser.add_argument('--suite', choices=SUITES, default='math')
    args = parser.parse_args()
    with TemporaryDirectory() as tmp:
        run(*objects(args.capture.resolve(), args.report, args.candidates.resolve(), args.suite), Path(tmp), args.suite)
