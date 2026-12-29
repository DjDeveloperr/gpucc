#!/usr/bin/env python3
"""Check a trusted Linux lib/math capture and gpucc source build together at EL1."""
import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from arm64_parity import digest, is_arm_object

MEMBERS = ('div64', 'gcd', 'lcm', 'int_log', 'int_pow', 'int_sqrt', 'reciprocal_div', 'rational')


def objects(capture, report, candidates):
    """Reject missing, repeated, stale or unstable members on either side."""
    rows = [json.loads(line) for line in report.read_text().splitlines()]
    if sorted(r['output'] for r in rows) != sorted(f'lib/math/{m}.o' for m in MEMBERS):
        raise ValueError('expected exactly the eight supported lib/math objects')
    if sorted(r['id'] for r in rows) != list(range(len(MEMBERS))):
        raise ValueError('invalid archive member indices')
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


def run(refs, candidates, work):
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
    image = work/'math.elf'
    subprocess.run(['aarch64-linux-gnu-gcc', '-ffreestanding', '-mgeneral-regs-only',
                    '-fno-stack-protector', '-O2', '-nostdlib', '-static', '-Wl,-Ttext=0x40080000',
                    '-Wl,--build-id=none', sources/'linux-math-start.S', sources/'linux-math.c',
                    renamed, *candidates, '-lgcc', '-o', image], check=True)
    result = subprocess.run(['qemu-system-aarch64', '-machine', 'virt', '-cpu', 'max',
                             '-nographic', '-nodefaults', '-no-reboot', '-semihosting-config',
                             'enable=on,target=native', '-kernel', image],
                            text=True, capture_output=True, timeout=30)
    output = (result.stdout + result.stderr).strip()
    if result.returncode or output != 'MATH_OK':
        raise SystemExit(f'EL1 math check failed ({result.returncode}): {output}')
    print('Linux ARM64 math passed for 65,536 input pairs across eight objects')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('report', type=Path)
    parser.add_argument('candidates', type=Path)
    args = parser.parse_args()
    with TemporaryDirectory() as tmp:
        run(*objects(args.capture.resolve(), args.report, args.candidates.resolve()), Path(tmp))
