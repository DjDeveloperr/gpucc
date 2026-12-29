#!/usr/bin/env python3
"""Capture trusted Kbuild/Meson inputs, then check native gpucc objects on a CUDA host."""
import argparse
from collections import Counter
import concurrent.futures
import hashlib
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


def digest(data):
    return hashlib.sha256(data).hexdigest()


def is_arm_object(data):
    # ELF64, little-endian, current version, ET_REL, EM_AARCH64.
    return len(data) >= 64 and data[:7] == b'\x7fELF\x02\x01\x01' and data[16:20] == b'\x01\x00\xb7\x00'


def command(entry):
    args = list(entry['arguments']) if 'arguments' in entry else shlex.split(entry['command'])
    if Path(args[0]).name == 'ccache':
        args.pop(0)
    return args


def preprocess_args(args):
    # Preserve the build's preprocessor, target, optimization macros and include
    # order. Don't let the original dependency or object paths receive writes.
    it = iter(args)
    result = []
    for arg in it:
        if arg in ('-o', '-MF', '-MT', '-MQ'):
            next(it)
        elif arg in ('-MD', '-MMD', '-MP', '-c') or arg.startswith(('-Wp,-MMD,', '-Wp,-MD,')):
            continue
        elif arg.startswith(('-MF', '-MT', '-MQ', '-o', '-save-temps', '-MJ', '@')):
            raise ValueError(f'unhandled output or response argument {arg}')
        else:
            result.append(arg)
    return result + ['-E', '-P', '-o', '-']


def target_flags(args):
    # Pass LTO through too: producing machine code alone cannot satisfy a
    # request for LTO objects. Unsupported values must be visible in the report.
    exact = {'-mgeneral-regs-only', '-funsigned-char', '-fsigned-char',
             '-fno-PIE', '-fno-pie', '-std=gnu11', '-std=c11', '-std=gnu17',
             '-std=c17', '-ffunction-sections', '-fno-function-sections', '-fdata-sections',
             '-fno-data-sections', '-fshort-wchar', '-fno-short-wchar',
             '-fstack-protector-strong', '-fno-stack-protector',
             '-fPIC', '-fpic', '-fpie', '-fPIE', '-ffreestanding', '-fhosted',
             '-fno-PIC', '-fno-pic', '-flto', '-fno-lto', '-ffat-lto-objects', '-fno-fat-lto-objects'}
    prefixes = ('-mstack-protector-', '-ftrivial-auto-var-init=', '-mbranch-protection=', '-falign-functions=', '-fvisibility=',
                '-fpatchable-function-entry=', '-flto=')
    return [a for a in args if a in exact or a.startswith(prefixes)]


def capture_one(item, root, versions):
    i, entry = item
    args = command(entry)
    cwd = Path(entry['directory'])
    name = entry['file']
    row = dict(id=i, file=name, compiler=args[0], version=versions[args[0]],
               command_sha256=digest(json.dumps(args).encode()), lto=any(
                   a == '-flto' or a.startswith('-flto=') for a in args))
    if '-o' not in args or '-c' not in args:
        return dict(row, status='unsupported-command')
    output = args[args.index('-o') + 1]
    row['output'] = output
    path = cwd / output
    if not path.is_file():
        return dict(row, status='missing-reference')
    ref = path.read_bytes()
    row['reference_sha256'] = digest(ref)
    if not is_arm_object(ref):
        return dict(row, status='other-target-or-format')
    if not name.endswith('.c'):
        return dict(row, status='unsupported-language')
    try:
        pp = subprocess.run(preprocess_args(args), cwd=cwd, capture_output=True, check=True)
    except (ValueError, StopIteration, OSError, subprocess.CalledProcessError) as error:
        msg = error.stderr.decode(errors='replace') if isinstance(error, subprocess.CalledProcessError) else str(error)
        return dict(row, status='preprocessing-failed', error=msg[:1024])
    folder = root / str(i)
    folder.mkdir()
    (folder / 'reference.o').write_bytes(ref)
    (folder / Path(name).name).write_bytes(pp.stdout)
    flags = target_flags(args)
    return dict(row, status='ready', size=len(pp.stdout), flags=flags,
                input_sha256=digest(pp.stdout))


def capture(options):
    db = json.loads(options.database.read_text())
    if not db:
        raise ValueError('empty database')
    versions = {}
    for entry in db:
        compiler = command(entry)[0]
        if compiler not in versions:
            versions[compiler] = subprocess.check_output(
                [compiler, '--version'], cwd=entry['directory'], text=True).splitlines()[0]
    root = options.root
    root.mkdir(parents=True)
    with concurrent.futures.ThreadPoolExecutor(options.jobs) as pool, (root / 'manifest.jsonl').open('x') as out:
        counts = Counter()
        for row in pool.map(lambda item: capture_one(item, root, versions), enumerate(db)):
            print(json.dumps(row), file=out, flush=True)
            counts[row['status']] += 1
    (root / 'count').write_text(str(len(db)))
    print(counts)


def compare_one(row, root, compiler, work, repeat):
    folder = root / str(row['id'])
    source = folder / Path(row['file']).name
    ref = (folder / 'reference.o').read_bytes()
    if (digest(ref) != row['reference_sha256'] or not is_arm_object(ref)
            or digest(source.read_bytes()) != row['input_sha256']):
        return dict(row, status='capture-changed')
    first = None
    for i in range(repeat):
        # A new output path per invocation makes stale success impossible.
        output = work / f"{row['id']}-{i}.o"
        cmd = [*compiler, '--target=aarch64-linux-gnu', *row['flags'],
               '-c', str(source), '-o', str(output)]
        result = subprocess.run(cmd, capture_output=True, timeout=90)
        if result.returncode or not output.is_file():
            log = (result.stderr + result.stdout).decode(errors='replace')
            if (result.returncode < 0 or 'cuda error' in log.lower()
                    or (result.returncode and not log.strip()) or 'cannot connect to daemon' in log):
                raise RuntimeError(f"GPU failure on {source}: {log[-1024:]}")
            return dict(row, status='rejected' if first is None else 'unstable',
                        exit=result.returncode, error=log[:1024])
        data = output.read_bytes()
        output.unlink()
        if not is_arm_object(data):
            return dict(row, status='invalid-output')
        if first is None:
            first = data
        elif data != first:
            return dict(row, status='unstable', first=digest(first), second=digest(data))
    return dict(row, status='exact' if first == ref else 'different',
                candidate_sha256=digest(first), reference_bytes=len(ref),
                candidate_bytes=len(first), runs=repeat)


def check(options):
    root = options.root.resolve()
    rows = [json.loads(line) for line in (root / 'manifest.jsonl').read_text().splitlines()]
    if not rows or [r['id'] for r in rows] != list(range(int((root / 'count').read_text()))):
        raise ValueError('empty, incomplete or reordered capture')
    if options.repeat < 1:
        raise ValueError('repeat must be positive')
    counts = Counter()
    compiler = [str(options.gpucc.resolve())]
    if options.socket:
        if not options.socket.is_socket():
            raise ValueError('expected an existing daemon socket')
        compiler += ['--client', '--daemon-sock', str(options.socket.resolve())]
    if any(r['status'] not in {'ready', 'unsupported-command', 'missing-reference',
                               'other-target-or-format', 'unsupported-language',
                               'preprocessing-failed'} for r in rows):
        raise ValueError('invalid capture status')
    with tempfile.TemporaryDirectory() as tmp, options.report.open('x') as out:
        for row in sorted(rows, key=lambda r: r.get('size', -1)):
            if row['status'] == 'ready':
                if options.max_bytes is not None and row['size'] > options.max_bytes:
                    row = dict(row, status='not-run')
                else:
                    row = compare_one(row, root, compiler, Path(tmp), options.repeat)
            print(json.dumps(row), file=out, flush=True)
            counts[row['compiler'], row['status']] += 1
    for (compiler, status), count in sorted(counts.items()):
        print(compiler, status, count)
    return int(any(status != 'exact' for _, status in counts))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(required=True)
    cap = sub.add_parser('capture', help='preprocess a trusted compilation database beside its built objects')
    cap.add_argument('database', type=Path)
    cap.add_argument('root', type=Path)
    cap.add_argument('-j', '--jobs', type=int, default=1)
    cap.set_defaults(func=capture)
    run = sub.add_parser('check', help='compare whole objects, returning nonzero for incomplete coverage')
    run.add_argument('root', type=Path)
    run.add_argument('report', type=Path)
    run.add_argument('--gpucc', type=Path, required=True)
    run.add_argument('--socket', type=Path, help='connect to a running gpucc daemon')
    run.add_argument('--repeat', type=int, default=2)
    run.add_argument('--max-bytes', type=int, help='record larger inputs as not-run')
    run.set_defaults(func=check)
    options = parser.parse_args()
    sys.exit(options.func(options))
