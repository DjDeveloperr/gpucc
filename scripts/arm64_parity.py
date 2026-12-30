#!/usr/bin/env python3
"""Capture trusted Kbuild/Meson inputs, then check native gpucc objects on a CUDA host."""
import argparse
from collections import Counter
import concurrent.futures
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import stat
import struct
import subprocess
import sys
import tempfile
import time
from typing import Optional


def digest(data):
    return hashlib.sha256(data).hexdigest()


def plain_diagnostics(data):
    return re.sub(r'\x1b\[[0-9;]*m', '', data.decode(errors='replace'))


def rejection_details(log):
    """Keep actionable diagnostics even after a long run of warnings."""
    if len(log) <= 1024:
        return log
    match = re.search(r'\b(?:fatal(?: error)?|error|unsupported)\b', log, re.I)
    if not match:
        return log[-1024:]
    start = max(log.rfind('\n', 0, match.start()) + 1, match.start() - 128)
    if len(log) - start <= 1024:
        return log[-1024:]
    return log[start:start + 768] + '\n...\n' + log[-251:]


def is_arm_object(data):
    # ELF64, little-endian, current version, ET_REL, EM_AARCH64.
    return len(data) >= 64 and data[:7] == b'\x7fELF\x02\x01\x01' and data[16:20] == b'\x01\x00\xb7\x00'


def payloads(data):
    """Group nonempty allocated sections, retaining repeated names in order."""
    if len(data) < 64:
        return None
    offset, = struct.unpack_from('<Q', data, 40)
    stride, count, names = struct.unpack_from('<HHH', data, 58)
    if stride != 64 or not 0 < names < count or offset + stride * count > len(data):
        return None  # no section table or extended numbering

    def header(i):
        return struct.unpack_from('<IIQQQQ', data, offset + i * stride)

    _, kind, _, _, start, length = header(names)
    if kind != 3 or start + length > len(data):
        return None
    strings = data[start:start + length]
    groups = {'code': {}, 'readonly': {}, 'writable': {}, 'bss': {}}
    for i in range(1, count):
        index, kind, flags, _, start, length = header(i)
        if not length or not flags & 2 or kind not in (1, 8):
            continue
        end = strings.find(b'\0', index)
        if end < 0 or (kind != 8 and start + length > len(data)):
            return None
        group = 'bss' if kind == 8 else 'code' if flags & 4 else 'writable' if flags & 1 else 'readonly'
        payload = length if kind == 8 else data[start:start + length]
        groups[group].setdefault(bytes(strings[index:end]), []).append(payload)
    return groups


def payload_diff(reference, candidate):
    # Diagnostic only. Relocations, symbol bindings and section metadata
    # still participate in the separate, strict whole-object comparison.
    ref, got = payloads(reference), payloads(candidate)
    if ref is None or got is None:
        return None
    return {kind: 'same' if ref[kind] == got[kind] else 'different'
            for kind in ref if ref[kind] or got[kind]}


def external_symbols(data):
    """Read global and weak ELF64 symbols, including undefined references."""
    if not is_arm_object(data):
        return None
    offset, = struct.unpack_from('<Q', data, 40)
    stride, count = struct.unpack_from('<HH', data, 58)
    if stride != 64 or not count or offset + count * stride > len(data):
        return None

    def section(index):
        return struct.unpack_from('<IIQQQQIIQQ', data, offset + index * stride)

    symbols = {}
    found = False
    for i in range(1, count):
        _, kind, _, _, start, size, link, _, _, width = section(i)
        if kind != 2:  # SHT_SYMTAB
            continue
        if width != 24 or not size or size % width or start + size > len(data) or link >= count:
            return None
        _, table, _, _, names, length, *_ = section(link)
        if table != 3 or names + length > len(data):
            return None
        found = True
        for pos in range(start, start + size, width):
            name, info, other, index, _, nbytes = struct.unpack_from('<IBBHQQ', data, pos)
            if info >> 4 not in (1, 2):  # STB_GLOBAL, STB_WEAK
                continue
            if not 0 < name < length or index == 0xffff:
                return None
            end = data.find(b'\0', names + name, names + length)
            if end <= names + name:
                return None
            key = data[names + name:end].decode('utf-8', 'surrogateescape')
            if key in symbols:
                return None
            # Function sizes vary with instruction selection. Object and TLS
            # sizes affect callers that allocate or address shared storage.
            size_key = nbytes if index and info & 15 in (1, 6) else None
            symbols[key] = (bool(index), info, other & 3, size_key)
    return symbols if found else None


def symbol_diff(reference, candidate):
    ref, got = external_symbols(reference), external_symbols(candidate)
    if ref is None or got is None:
        return None
    def names(symbols, defined):
        return {key for key, value in symbols.items() if value[0] == defined}
    defined, actual = names(ref, True), names(got, True)
    needed, imports = names(ref, False), names(got, False)
    return dict(missing=sorted(defined - actual), extra=sorted(actual - defined),
                changed=sorted(key for key in defined & actual if ref[key] != got[key]),
                added_undefined=sorted(imports - needed), removed_undefined=sorted(needed - imports),
                # An ordinary undefined symbol and a thread-local one with
                # the same name use incompatible relocation models.
                changed_tls_imports=sorted(key for key in needed & imports
                                           if (ref[key][1] & 15 == 6) != (got[key][1] & 15 == 6)))


def command(entry):
    args = list(entry['arguments']) if 'arguments' in entry else shlex.split(entry['command'])
    if Path(args[0]).name == 'ccache':
        args.pop(0)
    return args


def archive_database(options):
    """Select every thin archive member by its full output path, in link order."""
    archive = options.archive.resolve()
    with archive.open('rb') as f:
        if f.read(8) != b'!<thin>\n':
            raise ValueError('expected a thin archive with paths to the original objects')
    listing = subprocess.check_output([options.ar, 't', str(archive)], text=True)
    # GNU ar resolves paths against the archive directory when given
    # an absolute archive path. Do not guess from ambiguous basenames.
    members = [Path(name) for name in listing.splitlines()]
    if not members or any(not member.is_absolute() for member in members):
        raise ValueError('expected absolute paths from ar t on a nonempty thin archive')
    members = [member.resolve() for member in members]
    if len(set(members)) != len(members):
        raise ValueError('duplicate archive member path')
    by_output = dict.fromkeys(members)
    for entry in json.loads(options.database.read_text()):
        args = command(entry)
        if '-o' not in args or '-c' not in args:
            continue
        index = args.index('-o') + 1
        if index >= len(args):
            raise ValueError('missing output after -o')
        path = (Path(entry['directory']) / args[index]).resolve()
        if path in by_output:
            if by_output[path] is not None:
                raise ValueError(f'multiple commands for {path}')
            by_output[path] = entry
    missing = [str(path) for path, entry in by_output.items() if entry is None]
    if missing:
        raise ValueError(f'{len(missing)} archive members lack compile commands, first {missing[0]}')
    with options.output.open('x') as out:
        json.dump(list(by_output.values()), out, indent=2)
        out.write('\n')
    print(f'{len(members)} archive members selected')


def input_args(args):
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
    return result


def preprocess_args(args):
    return input_args(args) + ['-E', '-P', '-o', '-']


def gcc_lto_sections(data):
    """Index unlinked, single-unit GCC sections. Never strip a function ordinal."""
    if not is_arm_object(data):
        return None
    offset, = struct.unpack_from('<Q', data, 40)
    stride, count, names = struct.unpack_from('<HHH', data, 58)
    if stride != 64 or not 0 < names < count or offset + stride * count > len(data):
        return None

    def header(i):
        return struct.unpack_from('<IIQQQQIIQQ', data, offset + i * stride)

    _, kind, _, _, base, size, *_ = header(names)
    if kind != 3 or base + size > len(data):
        return None
    sections, positions, unit = {}, [], None
    for i in range(1, count):
        index, kind, flags, _, start, length, _, _, align, _ = header(i)
        end = data.find(b'\0', base + index, base + size)
        if end < 0:
            return None
        name = bytes(data[base + index:end])
        if not name.startswith(b'.gnu.lto_'):
            continue
        # SHT_PROGBITS, SHF_EXCLUDE, byte alignment.
        if (kind, flags, align) != (1, 0x80000000, 1) or start + length > len(data):
            return None
        if name != b'.gnu.lto_.opts':
            name, _, suffix = name.rpartition(b'.')
            if (not name.startswith(b'.gnu.lto_') or not re.fullmatch(rb'[0-9a-f]{1,16}', suffix)
                    or unit is not None and unit != suffix):
                return None
            unit = suffix
            positions.append(end - len(unit))
        if name in sections:
            return None
        sections[name] = memoryview(data)[start:start + length]
    required = {b'.gnu.lto_.' + key for key in (b'lto', b'decls', b'symtab', b'ext_symtab', b'opts')}
    if not unit or not required.issubset(sections):
        return None
    return unit, sections, sorted(positions)


def gcc_lto_diff(first, second):
    """Compare payloads by section and separately test for ID-only drift."""
    left, right = gcc_lto_sections(first), gcc_lto_sections(second)
    if left is None or right is None:
        return None
    a, old, positions = left
    b, new, other = right
    changed = sorted(name.decode('utf-8', 'surrogateescape') for name in old.keys() | new.keys()
                     if old.get(name) != new.get(name))
    # A positive result covers every byte including headers, padding and
    # native code. Different-width IDs can change layout, so fail closed.
    only_id = a != b and len(a) == len(b) and positions == other and not changed
    if only_id:
        start = 0
        for end in positions:
            if first[start:end] != second[start:end]:
                only_id = False
                break
            start = end + len(a)
        only_id = only_id and first[start:] == second[start:]
    return dict(units=[a.decode(), b.decode()], id_only=only_id,
                changed_count=len(changed), changed=changed[:16])


def reference_control(args, cwd, reference, lto_reference=None):
    """Run the original compiler twice, never writing to the build tree.

    A ccache link in PATH must run the compiler. A stored object, possibly made
    with another -frandom-seed, says nothing about reproducibility.
    """
    env = dict(os.environ, CCACHE_DISABLE='1')
    hashes = []
    diagnostics = {}
    with tempfile.TemporaryDirectory() as tmp:
        inputs = input_args(args)
        for run in range(2):
            output = Path(tmp) / f'control-{run}.o'
            subprocess.run([*inputs, '-c', '-o', str(output)], cwd=cwd, env=env, capture_output=True, check=True)
            data = output.read_bytes()
            hashes.append(digest(data))
            if lto_reference is not None:
                if run == 0:
                    diagnostics['lto_vs_reference'] = gcc_lto_diff(lto_reference, data)
                    first = data
                else:
                    diagnostics['lto_repeat'] = gcc_lto_diff(first, data)
    status = ('unstable' if hashes[0] != hashes[1] else
              'same' if hashes[0] == reference else 'different')
    return dict(status=status, hashes=hashes, **diagnostics)


def target_flags(args):
    # Pass LTO through too: producing machine code alone cannot satisfy a
    # request for LTO objects. Unsupported values must be visible in the report.
    exact = {'-pthread', '-pipe', '--no-default-config', '-ffp-exception-behavior=maytrap', '-O0', '-O1', '-O2', '-O3', '-Os', '-mcmodel=tiny', '-mcmodel=small',
             '-fno-math-errno', '-fmath-errno', '-fno-trapping-math', '-ftrapping-math',
             '-fexperimental-late-parse-attributes', '-fstrict-flex-arrays=3',
             '-march=armv8-a+crypto', '-march=armv8-a', '-march=armv8.2-a', '-march=armv8.2-a+crypto',
             '-mtune=cortex-x3', '-mtune=generic', '-fcf-protection=none', '-fuse-ld=lld',
             '-g', '-g0', '-gdwarf-4',
             '-Wa,-march=armv8.5-a', '-Wa,-march=armv8-a', '-fintegrated-as', '-mstrict-align', '-mno-strict-align', '-fms-anonymous-structs',
             '-ffixed-x18', '-mlittle-endian', '-fno-common', '-fno-omit-frame-pointer',
             '-fno-ipa-icf', '-fno-ipa-icf-functions', '-fipa-icf-functions',
             '-foptimize-sibling-calls', '-fno-optimize-sibling-calls', '-fasynchronous-unwind-tables', '-funwind-tables',
             '-fno-asynchronous-unwind-tables', '-fno-unwind-tables',
             '-fno-strict-aliasing', '-fno-strict-overflow', '-fno-delete-null-pointer-checks',
             '-fno-stack-check', '-fno-stack-clash-protection', '-fno-addrsig',
             '-fno-builtin-memcpy', '-fno-builtin-memset', '-fno-builtin-memmove',
             '-fno-builtin-wcslen', '-fno-builtin', '-fzero-init-padding-bits=unions',
             '-mgeneral-regs-only', '-funsigned-char', '-fsigned-char',
             '-fno-PIE', '-fno-pie', '-std=gnu11', '-std=c11', '-std=gnu17',
             '-std=c++17', '-std=gnu++17', '-flifetime-dse=1',
             '-std=c17', '-ffunction-sections', '-fno-function-sections', '-fdata-sections',
             '-fno-data-sections', '-fshort-wchar', '-fno-short-wchar',
             '-fstack-protector-strong', '-fno-stack-protector',
             '-fPIC', '-fpic', '-fpie', '-fPIE', '-ffreestanding', '-fhosted',
             '-fno-PIC', '-fno-pic', '-flto', '-fno-lto', '-ffat-lto-objects', '-fno-fat-lto-objects'}
    prefixes = ('-mstack-protector-', '-ftrivial-auto-var-init=', '-mbranch-protection=', '-falign-functions=', '-fvisibility=',
                '-fpatchable-function-entry=', '-flto=')
    result = []
    it = iter(args)
    for a in it:
        if a == '-mllvm':
            value = next(it, None)
            if value == '-max-store-memset=4294967294':
                result.extend((a, value))
        elif a in exact or a.startswith(prefixes):
            result.append(a)
    return result


def unreplayed_flags(args):
    """Identify code generation and language flags missing from the GPU invocation."""
    replayed = Counter(target_flags(args))
    # File macros were expanded during preprocessing. Known diagnostic
    # options are replayed alongside warnings in source mode.
    excluded = ('-fmacro-prefix-map=', '-ffile-prefix-map=')
    missing = []
    for a in args:
        if replayed[a]:
            replayed[a] -= 1
        elif (a.startswith(('-O', '-f', '-m', '-std=', '-g', '-Wa,', '-Xassembler',
                            '--warning-suppression-mappings', '-Xclang'))
              and not a.startswith(excluded) and not is_diagnostic(a)):
            missing.append(a)
    return missing


def relative_inputs(args, cwd, source, base):
    """Reproduce ccache base_dir path spelling for source and header inputs."""
    if not base:
        return args, source, []
    base = Path(base)
    if not base.is_absolute() or not cwd.is_absolute():
        raise ValueError('ccache base and working directory must be absolute')
    maps = {}

    def rewrite(name):
        path = Path(name)
        if not path.is_absolute() or not path.is_relative_to(base):
            return name
        rel = os.path.relpath(path, cwd)
        if rel.startswith(('-', '@')):
            rel = './' + rel
        # gpucc's VFS uses absolute keys even for relative includes.
        # Translate only macro spellings, leaving the actual keys intact.
        parent = path if path.is_dir() else path.parent
        prefix = os.path.relpath(parent, cwd)
        maps[str(parent).rstrip('/') + '/'] = '' if prefix == '.' else prefix + '/'
        return rel

    result = [args[0]]
    it = iter(args[1:])
    for arg in it:
        if arg in ('-include', '-imacros', '-I', '-isystem', '-iquote', '-idirafter'):
            result.extend((arg, rewrite(next(it))))
        elif arg in ('-o', '-MF', '-MQ', '-MT', '-D', '-U', '-mllvm'):
            result.extend((arg, next(it)))
        elif arg == source:
            result.append(rewrite(arg))
        elif arg.startswith(('-I/', '-isystem/')):
            index = arg.index('/')
            result.append(arg[:index] + rewrite(arg[index:]))
        else:
            result.append(arg)
    source = rewrite(source)
    return result, source, [f'-fmacro-prefix-map={key}={maps[key]}' for key in sorted(maps, key=len)]


def incbin_directives(assembly):
    """Accept one literal path and, optionally, both decimal slice operands."""
    directives = []
    pattern = re.compile(rb'\.incbin[ \t]+"([^"\\\x00-\x1f\x7f]{1,1023})"'
                         rb'(?:[ \t]*,[ \t]*(0|[1-9][0-9]{0,7})'
                         rb'[ \t]*,[ \t]*(0|[1-9][0-9]{0,7}))?')
    for number, line in enumerate(assembly.split(b'\n'), 1):
        line = line.strip(b' \t\r')
        if line.startswith((b'#', b'//')) or b'.incbin' not in line.lower():
            continue
        match = pattern.fullmatch(line)
        if not match:
            raise ValueError(f'unsupported .incbin at preprocessed line {number}')
        name = match[1].decode('utf-8')
        if '..' in Path(name).parts or name.endswith(('/', '/.')):
            raise ValueError(f'unsafe .incbin path at preprocessed line {number}')
        offset, length = (None, None) if match[2] is None else (int(match[2]), int(match[3]))
        directives.append((name, offset, length))
        if len(directives) > 16:
            raise ValueError('too many .incbin inputs')
    return directives


def incbin_paths(assembly):
    return [name for name, _, _ in incbin_directives(assembly)]


def incbin_dirs(cwd, args):
    # Match the driver's opt.inc_dirs order, including separated operands.
    user, system = [], []
    flags = iter(source_flags(args))
    for flag in flags:
        if flag in ('-D', '-include', '-imacros'):
            next(flags)
        elif flag.startswith('-I'):
            user.append(cwd / (flag[2:] or next(flags)))
        elif flag.startswith('-isystem'):
            system.append(cwd / (flag[8:] or next(flags)))
    return [cwd, *user, *system]


def locate_incbin(name, dirs):
    for directory in dirs:
        try:
            base = directory.resolve(strict=True)
            path = base / name
            if not path.is_relative_to(base):
                continue
            info = path.stat()
        except FileNotFoundError:
            continue
        except RuntimeError as error:  # Path.resolve on symlink loops before Python 3.13
            raise ValueError(f'invalid .incbin search directory {directory}') from error
        if not stat.S_ISREG(info.st_mode) or path.resolve(strict=True) != path:
            raise ValueError(f'unsafe .incbin input {name!r}')
        return path, info
    raise ValueError(f'missing or out-of-tree .incbin input {name!r}')


def incbin_inputs(assembly, cwd, args):
    """Resolve again on every check so a new, higher-priority file is visible."""
    directives = incbin_directives(assembly)
    if not directives:
        return []
    dirs = incbin_dirs(cwd, args)
    remaining = 64 << 20
    inputs = []

    def identity(info):
        return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns

    for name, offset, length in directives:
        path, info = locate_incbin(name, dirs)
        if info.st_size > remaining:
            raise ValueError(f'oversized .incbin input {name!r}')
        if offset is not None and (offset > info.st_size or length > info.st_size - offset):
            raise ValueError(f'out-of-bounds .incbin slice {name!r}')
        # Bound the read even if a file is replaced between stat and open.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, 'rb') as stream:
            if identity(info) != identity(os.fstat(fd)):
                raise ValueError(f'replaced .incbin input {name!r}')
            h = hashlib.sha256()
            selected = hashlib.sha256() if offset is not None else None
            pos = 0
            while pos < info.st_size:
                block = stream.read(min(info.st_size - pos, 1 << 20))
                if not block:
                    raise ValueError(f'short .incbin input {name!r}')
                h.update(block)
                if selected is not None:
                    lo, hi = max(pos, offset), min(pos + len(block), offset + length)
                    if lo < hi:
                        selected.update(memoryview(block)[lo - pos:hi - pos])
                pos += len(block)
            if stream.read(1):
                raise ValueError(f'.incbin input grew while reading {name!r}')
            current, state = locate_incbin(name, dirs)
            if (current != path or identity(state) != identity(info)
                    or identity(os.fstat(fd)) != identity(info)):
                raise ValueError(f'changed .incbin input {name!r}')
        remaining -= info.st_size
        record = dict(name=name, path=str(path), sha256=h.hexdigest())
        if selected is not None:
            record.update(offset=offset, length=length, slice_sha256=selected.hexdigest())
        inputs.append(record)
    return inputs


def capture_one(item, root, versions, base=None, verify=False, probe_seed=False):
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
    if not name.endswith(('.c', '.S', '.cc', '.cpp', '.cxx', '.C')):
        return dict(row, status='unsupported-language')
    try:
        row['captured_source_sha256'] = digest((cwd / name).read_bytes())
        if base:
            args, _, _ = relative_inputs(args, cwd, name, base)
            row['ccache_base_dir'] = str(base)
            row['effective_sha256'] = digest(json.dumps(args).encode())
        assembly = name.endswith('.S')
        if assembly:
            pp = subprocess.run(preprocess_args(args), cwd=cwd, capture_output=True, check=True)
            row['incbin_inputs'] = incbin_inputs(pp.stdout, cwd, args)
        if verify or probe_seed:
            controls = [('reference_control', args)]
            # A separate experiment only. Never replace the acceptance
            # reference, modify the recorded flags or feed a seed to gpucc.
            if (probe_seed and row['lto'] and Path(args[0]).name.split('-')[-1] == 'gcc'
                    and not any(a.startswith('-frandom-seed') for a in args)):
                seed = digest(str(path).encode())[:16]
                row['probe_seed'] = seed
                controls.append(('seeded_control', [*args, '-frandom-seed=' + seed]))
            for key, invocation in controls:
                try:
                    row[key] = reference_control(invocation, cwd, row['reference_sha256'],
                                                 lto_reference=ref if row['lto'] else None)
                except (OSError, subprocess.CalledProcessError) as error:
                    msg = error.stderr.decode(errors='replace') if isinstance(error, subprocess.CalledProcessError) else str(error)
                    row[key] = dict(status='failed', error=msg[:1024])
            if assembly and incbin_inputs(pp.stdout, cwd, args) != row['incbin_inputs']:
                raise ValueError('.incbin inputs changed during capture')
        if not assembly:
            pp = subprocess.run(preprocess_args(args), cwd=cwd, capture_output=True, check=True)
        if digest((cwd / name).read_bytes()) != row['captured_source_sha256']:
            raise ValueError('source changed during capture')
    except (ValueError, StopIteration, OSError, subprocess.CalledProcessError) as error:
        msg = error.stderr.decode(errors='replace') if isinstance(error, subprocess.CalledProcessError) else str(error)
        return dict(row, status='preprocessing-failed', error=msg[:1024])
    folder = root / str(i)
    folder.mkdir()
    (folder / 'reference.o').write_bytes(ref)
    (folder / Path(name).name).write_bytes(pp.stdout)
    flags = target_flags(args)
    return dict(row, status='ready', size=len(pp.stdout), flags=flags,
                unreplayed_flags=unreplayed_flags(args),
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
        def process(item):
            return capture_one(item, root, versions, options.ccache_base_dir, options.verify_reference,
                               getattr(options, 'probe_lto_seed', False))
        for row in pool.map(process, enumerate(db)):
            print(json.dumps(row), file=out, flush=True)
            counts[row['status']] += 1
    (root / 'count').write_text(str(len(db)))
    print(counts)


DIAGNOSTIC_FORMAT = {'-fdiagnostics-color', '-fno-diagnostics-color',
                     '-fdiagnostics-color=auto', '-fdiagnostics-color=always',
                     '-fdiagnostics-color=never', '-fdiagnostics-show-inlining-chain',
                     '-fno-diagnostics-show-inlining-chain'}
WARNING_OPTIONS = {'thread-safety', 'thread-safety-pointer', 'thread-safety-beta',
                   'psabi', 'enum-enum-conversion',
                   'enum-compare-conditional',
                   'frame-address',
                   'address-of-packed-member',
                   'default-const-init-unsafe',
                   'gnu',
                   'format-truncation-non-kprintf',
                   'format-overflow-non-kprintf',
                   'missing-format-attribute',
                   'unused-const-variable',
                   'microsoft-anon-tag',
                   'absolute-value', 'microsoft-enum-forward-reference',
                   'strict-prototypes', 'empty-body', 'ignored-qualifiers', 'vla', 'pointer-arith',
                   'declaration-after-statement', 'init-self', 'logical-op', 'shift-overflow',
                   'unused-but-set-parameter', 'write-strings', 'packed-not-aligned',
                   'unaligned-access',
                   'trigraphs',
                   'all', 'extra', 'unused', 'missing-field-initializers', 'sign-compare',
                   'type-limits', 'tautological-constant-out-of-range-compare',
                   'shift-negative-value', 'unterminated-string-initialization',
                   'format-truncation', 'format-overflow', 'nonnull-compare', 'maybe-uninitialized',
                   'override-init', 'c2x-extensions', 'pointer-to-enum-cast', 'unknown-pragmas', 'invalid-pch', 'missing-prototypes', 'missing-declarations', 'implicit-fallthrough',
                   'format', 'format-security', 'format-nonliteral', 'missing-include-dirs', 'undef',
                   'misleading-indentation', 'old-style-definition', 'unused-function',
                   'enum-conversion', 'cast-function-type', 'pointer-sign',
                   'unused-variable', 'unused-but-set-variable', 'unused-parameter'}
ERROR_OPTIONS = WARNING_OPTIONS | {'implicit-function-declaration', 'return-type',
                 'vla', 'date-time', 'strict-prototypes', 'empty-body', 'pointer-arith',
                 'sizeof-array-div', 'int-conversion', 'incompatible-pointer-types', 'implicit-int', 'ignored-qualifiers',
                 'unknown-warning-option', 'unused-command-line-argument', 'option-ignored',
                 'ignored-optimization-argument'}
DIAGNOSTICS = {prefix + name for name in ERROR_OPTIONS
               for prefix in ('-Werror=', '-Wno-error=', '-Wno-')}
DIAGNOSTICS.update('-W' + name for name in WARNING_OPTIONS)
DIAGNOSTICS.update(prefix + name + '=' + level for prefix in ('-W', '-Werror=')
                   for name in ('shift-overflow', 'unused-const-variable', 'format') for level in ('1', '2'))
DIAGNOSTICS.update({'-Wno-non-virtual-dtor', '-Wno-error', '-Wno-frame-larger-than', '-Wno-error=frame-larger-than'})


def is_diagnostic(arg):
    if arg.startswith('--warning-suppression-mappings='):
        return bool(arg.partition('=')[2])
    if arg in DIAGNOSTICS or arg in DIAGNOSTIC_FORMAT:
        return True
    if arg.startswith(('-Wframe-larger-than=', '-Werror=frame-larger-than=')):
        limit = arg.partition('frame-larger-than=')[2]
        return (limit.isascii() and limit.isdecimal() and
                len(limit.lstrip('0')) <= 10 and int(limit.lstrip('0') or '0') <= 0xffffffff)
    return False


def unreplayed_errors(args):
    return [a for a in args if (a == '-Werror' or a.startswith('-Werror=')) and not is_diagnostic(a)]


def unreplayed_warnings(args):
    """Do not mistake assembler, preprocessor or linker switches for warnings."""
    return [a for a in args if a.startswith('-W') and not is_diagnostic(a)
            and not a.startswith(('-Wa,', '-Wp,', '-Wl,', '-Werror=')) and a != '-Werror']


def source_flags(args):
    """Recover preprocessor inputs without replaying output paths or plugin options."""
    it = iter(args[1:])
    result = []
    for arg in it:
        if is_diagnostic(arg):
            result.append(arg)
        elif arg in ('-I', '-isystem', '-include', '-imacros', '-D'):
            value = next(it, None)
            if value is None or value.startswith(('-', '@')):
                raise ValueError(f'unsafe or missing argument to {arg}')
            result.extend((arg, value))
        elif arg in ('-o', '-MT', '-MQ', '-MF', '-mllvm'):
            next(it, None)
        elif arg.startswith(('-I', '-D', '-isystem', '-fmacro-prefix-map=', '-ffile-prefix-map=')) or arg in ('-nostdinc', '-nostdinc++'):
            result.append(arg)
        elif arg.startswith(('-U', '-iquote', '-idirafter', '-isysroot', '--sysroot', '-x', '@')):
            raise ValueError(f'unsupported source option {arg}')
        elif arg.startswith('-Wp,') and not arg.startswith(('-Wp,-MMD,', '-Wp,-MD,')):
            raise ValueError(f'unsupported preprocessor option {arg}')
    return result


def elf_profile(row):
    """Select metadata from the captured toolchain version, independent of ELF bytes."""
    version = row.get('version', '')
    if version.startswith('clang version '):
        return 'llvm', version
    driver, _, release = version.partition(' ')
    if driver.split('-')[-1] in ('gcc', 'g++') and release.startswith('('):
        # Unbranded GCC reports (GCC) on the command line and (GNU)
        # in .ident. Preserve distribution release strings verbatim.
        if release.startswith('(GCC) '):
            release = '(GNU) ' + release[6:]
        return 'gnu', 'GCC: ' + release
    raise ValueError(f'unknown ELF producer format: {version!r}')


def assembly_error(row, assembly, cwd, args):
    # Derive even the empty list from the hash-checked preprocessor output.
    # Never open paths supplied by the manifest's dependency records.
    if 'incbin_inputs' not in row or 'captured_source_sha256' not in row:
        return 'recapture assembly with .incbin evidence'
    try:
        recorded = row['incbin_inputs']
        if incbin_inputs(assembly, cwd, args) != recorded:
            return '.incbin inputs changed'
        # JSON booleans and floats can compare equal to integer offsets.
        for item in recorded:
            if 'offset' in item and (type(item['offset']) is not int or type(item['length']) is not int):
                return 'invalid .incbin slice evidence'
    except (ValueError, OSError) as error:
        return f'cannot verify .incbin inputs: {error}'
    return None


@dataclass
class Replay:
    row: dict
    compiler: list
    source: Path
    flags: list
    cwd: Optional[Path]
    args: Optional[list]
    generated_maps: tuple = ()

    def changed(self, assembly):
        if self.cwd is None:
            return None
        path = self.cwd / self.source
        if not path.is_file() or digest(path.read_bytes()) != self.row['source_sha256']:
            return 'source changed'
        if assembly is not None:
            return assembly_error(self.row, assembly, self.cwd, self.args)
        return None


def plan_replay(row, root, compiler, entry):
    """Schedule compatible commands without buffering entire captures in RAM."""
    source = root / str(row['id']) / Path(row['file']).name
    if entry is None and row['file'].endswith('.S'):
        return dict(row, status='unsupported-command', error='assembly requires --source-db')
    args = None
    cwd = None
    flags = row['flags']
    maps = []
    if entry is not None:
        args = command(entry)
        if (digest(json.dumps(args).encode()) != row['command_sha256'] or entry['file'] != row['file']
                or target_flags(args) != flags):
            return dict(row, status='capture-changed')
        cwd = Path(entry['directory']).resolve()
        args, source, maps = relative_inputs(args, cwd, row['file'], row.get('ccache_base_dir'))
        if 'effective_sha256' in row and digest(json.dumps(args).encode()) != row['effective_sha256']:
            return dict(row, status='capture-changed')
        source = Path(source)
        if str(source).startswith(('-', '@')):
            return dict(row, status='unsupported-command', error='unsafe source path')
        if not (cwd / source).is_file():
            return dict(row, status='source-unavailable')
        try:
            flags = flags + source_flags(args)
        except ValueError as error:
            return dict(row, status='unsupported-command', error=str(error))
        row = dict(row, diagnostics=[a for a in flags if is_diagnostic(a)],
                   unreplayed_flags=unreplayed_flags(args),
                   unreplayed_errors=unreplayed_errors(args),
                   unreplayed_warnings=unreplayed_warnings(args))
    return Replay(row, compiler, source, flags, cwd, args, tuple(maps))


def load_replay(unit, root):
    row = unit.row
    folder = root / str(row['id'])
    ref = (folder / 'reference.o').read_bytes()
    if digest(ref) != row['reference_sha256'] or not is_arm_object(ref):
        return dict(row, status='capture-changed')
    pp = (folder / Path(row['file']).name).read_bytes()
    if digest(pp) != row['input_sha256']:
        return dict(row, status='capture-changed')
    assembly = pp if row['file'].endswith('.S') else None
    if unit.cwd is not None:
        path = unit.cwd / unit.source
        if not path.is_file():
            return dict(row, status='source-unavailable')
        source_hash = digest(path.read_bytes())
        if row.get('captured_source_sha256', source_hash) != source_hash:
            return dict(row, status='capture-changed')
        row['source_sha256'] = source_hash
        if assembly is not None and (error := assembly_error(row, assembly, unit.cwd, unit.args)):
            return dict(row, status='capture-changed', error=error)
    return ref, assembly


def split_defines(flags):
    """Only an ordered suffix of object-like -D options may vary across inputs."""
    shared, defines = [], []
    it = iter(flags)
    for arg in it:
        if arg in ('-I', '-isystem', '-include', '-imacros', '-mllvm'):
            shared.extend((arg, next(it)))
        elif arg.startswith('-D'):
            value = next(it) if arg == '-D' else arg[2:]
            name = value.partition('=')[0]
            if name == '__KERNEL__' or not re.fullmatch(r'[a-zA-Z_][a-zA-Z_0-9]*', name):
                # __KERNEL__ also configures the VFS and language defaults.
                shared.extend('-D' + d for d in defines)
                shared.append('-D' + value)
                defines.clear()
            else:
                defines.append(value)
        else:
            shared.append(arg)
    return tuple(shared), defines


def common_prefix_length(sequences):
    length = 0
    for values in zip(*sequences):
        if len(set(values)) != 1:
            break
        length += 1
    return length


def batch_command(units, wave_size):
    first = units[0]
    shared, _ = split_defines(first.flags)
    defines = [split_defines(unit.flags)[1] for unit in units]
    common = common_prefix_length(defines)
    # Preserve repeated definitions and the order of overrides. Forced headers
    # see both the common prefix and each input's own definitions.
    flags = [*shared, *('-D' + value for value in defines[0][:common])]
    for index, values in enumerate(defines):
        flags.extend(f'--input-define={index}:{value}' for value in values[common:])
    # Only ccache spelling maps generated by relative_inputs may vary.
    # Explicit maps remain in the compatibility key. A union of the suffixes
    # could change __FILE__ in a header reached from another input.
    maps = [unit.generated_maps for unit in units]
    common_maps = common_prefix_length(maps)
    flags.extend(maps[0][:common_maps])
    for index, values in enumerate(maps):
        flags.extend(f'--input-macro-prefix-map={index}:{value.partition("=")[2]}'
                     for value in values[common_maps:])
    return [*first.compiler, '--target=aarch64-linux-gnu', *flags, '--batch-size', str(wave_size),
            '-c', *(str(unit.source) for unit in units)]


def finish_candidate(row, ref, first, hashes, objects):
    if objects is not None:
        with (objects / f"{row['id']}.o").open('xb') as out:
            out.write(first)
    return dict(row, status='exact' if first == ref else 'different',
                candidate_sha256=hashes[0], candidate_hashes=hashes, reference_bytes=len(ref),
                candidate_bytes=len(first), runs=len(hashes),
                payloads=payload_diff(ref, first), symbols=symbol_diff(ref, first))


def compare_group(group, root, work, repeat, objects, wave_size=None):
    units, refs, assemblies = [], [], []
    for unit in group:
        loaded = load_replay(unit, root)
        if isinstance(loaded, dict):
            yield loaded
            continue
        ref, assembly = loaded
        units.append(unit)
        refs.append(ref)
        assemblies.append(assembly)
    if not units:
        return
    head = units[0]
    ids = [unit.row['id'] for unit in units]
    batched = len(units) > 1
    if batched:
        # One VFS and directive scan serve all waves. Index definitions and
        # outputs by the full request, even when the driver reorders waves.
        wave_size = min(len(units), wave_size or len(units))
        cmd = batch_command(units, wave_size)
        for index, unit in enumerate(units):
            unit.row.update(batch_ids=ids, batch_index=index, batch_wave_size=wave_size)
    else:
        cmd = [*head.compiler, '--target=aarch64-linux-gnu', *head.flags, *head.generated_maps,
               '-c', str(head.source)]
    first = [None] * len(units)
    hashes = [[] for _ in units]
    failed = {}
    for i in range(repeat):
        # Isolate every invocation so earlier runs cannot supply missing files.
        dest = work / f'{ids[0]}-{i}'
        if batched:
            dest.mkdir()
            outputs = [dest / (unit.source.stem + '.o') for unit in units]
            output_args = ['--outdir', str(dest)]
        else:
            outputs = [dest.with_suffix('.o')]
            output_args = ['-o', str(outputs[0])]
        result = subprocess.run(cmd + output_args, cwd=head.cwd, capture_output=True, timeout=90)
        log = plain_diagnostics(result.stderr + result.stdout)
        # A daemon or wrapper can return success even after a CUDA fault.
        fault = re.search(r'cuda[ _]?(?:driver )?(?:error|failure)|launch failure|GPU failure|'
                          r'illegal memory access|misaligned address|device-side assert|'
                          r'segmentation fault|core dumped', log, re.I)
        if (fault or result.returncode < 0 or (result.returncode and not log.strip())
                or 'cannot connect to daemon' in log):
            details = log[fault.start():fault.start() + 1024] if fault else log[-1024:]
            raise RuntimeError(f"GPU failure on inputs {ids} (exit {result.returncode}): {details}")
        if result.returncode:
            # A batch rejection is not proof that any particular member failed.
            status = 'unstable' if i else 'batch-rejected' if batched else 'rejected'
            for unit in units:
                yield dict(unit.row, status=status, exit=result.returncode, error=rejection_details(log))
            return
        for unit, assembly in zip(units, assemblies):
            if error := unit.changed(assembly):
                # Results of a shared invocation cannot survive an input race.
                for member in units:
                    yield dict(member.row, status='capture-changed', error=error)
                return
        if i == 0 and result.stderr:
            warnings = [line for line in plain_diagnostics(result.stderr).splitlines()
                        if line.startswith('gpucc: AArch64: warning:')]
            if warnings:
                prefix = 'batch_' if batched else ''
                for unit in units:
                    unit.row[prefix + 'warning_count'] = len(warnings)
                    unit.row[prefix + 'warnings'] = warnings[:16]
        for j, (unit, output) in enumerate(zip(units, outputs)):
            if j in failed:
                continue
            if not output.is_file():
                failed[j] = dict(unit.row, status='unstable' if i else 'rejected',
                                 exit=0, error=f'missing {output.name}')
                continue
            data = output.read_bytes()
            output.unlink()
            hashes[j].append(digest(data))
            if not is_arm_object(data):
                failed[j] = dict(unit.row, status='invalid-output')
            elif i == 0:
                first[j] = data
            elif data != first[j]:
                failed[j] = dict(unit.row, status='unstable', first=hashes[j][0],
                                 second=hashes[j][-1], candidate_hashes=hashes[j])
        if len(failed) == len(units):
            break
    for j, unit in enumerate(units):
        yield failed[j] if j in failed else finish_candidate(unit.row, refs[j], first[j], hashes[j], objects)


def compare_one(row, root, compiler, work, repeat, entry=None, objects=None):
    unit = plan_replay(row, root, compiler, entry)
    if isinstance(unit, dict):
        return unit
    return next(compare_group([unit], root, work, repeat, objects))


def compare_rows(rows, root, compiler, work, options, db, selected, objects, batch_size, wave_size):
    pending = {}
    for row in sorted(rows, key=lambda r: r.get('size', -1)):
        if row['status'] != 'ready':
            yield row
            continue
        row['mode'] = 'source' if db is not None else 'preprocessed'
        if ((selected and row['id'] not in selected) or
                (options.max_bytes is not None and row['size'] > options.max_bytes)):
            yield dict(row, status='not-run')
            continue
        invocation = compiler
        if getattr(options, 'match_elf', False):
            layout, ident = elf_profile(row)
            invocation = compiler + [f'--elf-layout={layout}', f'--elf-ident={ident}']
            row = dict(row, elf_layout=layout, elf_ident=ident)
        entry = db[row['id']] if db is not None else None
        if batch_size == 1 or not row['file'].endswith('.c'):
            yield compare_one(row, root, invocation, work, options.repeat, entry, objects)
            continue
        unit = plan_replay(row, root, invocation, entry)
        if isinstance(unit, dict):
            yield unit
            continue
        key = (unit.cwd, row['compiler'], row.get('version'), tuple(invocation), split_defines(unit.flags)[0])
        group = pending.setdefault(key, [])
        # Avoid aliasing VFS inputs and gpucc's duplicate-stem output numbering.
        if any(other.source.stem == unit.source.stem or
               (unit.cwd / unit.source).samefile(unit.cwd / other.source) for other in group):
            yield from compare_group(group, root, work, options.repeat, objects, wave_size)
            group.clear()
        group.append(unit)
        if len(group) == batch_size:
            yield from compare_group(group, root, work, options.repeat, objects, wave_size)
            del pending[key]
    for group in pending.values():
        yield from compare_group(group, root, work, options.repeat, objects, wave_size)


def resident_check(options):
    """One private driver instance for the entire database, including repeats."""
    driver = options.gpucc.resolve()
    fingerprint = digest(driver.read_bytes())
    pin = getattr(options, 'pin_resident', False)
    if pin:
        receipt = Path(str(options.report) + '.resident.json')
        if receipt.exists():
            raise FileExistsError(receipt)
    started = time.monotonic()
    with tempfile.TemporaryDirectory() as tmp:
        sock = Path(tmp) / 'gpucc.sock'
        server = subprocess.Popen([driver, '--daemon', '--daemon-sock', sock])
        try:
            deadline = started + 30
            while not sock.is_socket():
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError('gpucc daemon did not start')
                time.sleep(0.02)
            if digest(driver.read_bytes()) != fingerprint:
                raise RuntimeError('gpucc driver changed during startup')
            client = argparse.Namespace(**vars(options))
            client.socket = sock
            client.resident = False
            if pin:
                executable = Path(f'/proc/{server.pid}/exe')
                if digest(executable.read_bytes()) != fingerprint:
                    raise RuntimeError('resident executable differs from driver')
                client.expected_pid = server.pid
            result = check(client)
            if server.poll() is not None:
                raise RuntimeError('gpucc daemon stopped during replay')
            stop = [driver, '--daemon-stop', '--daemon-sock', sock]
            if pin:
                if digest(executable.read_bytes()) != fingerprint or digest(driver.read_bytes()) != fingerprint:
                    raise RuntimeError('resident executable changed during replay')
                stop.append(f'--daemon-pid={server.pid}')
            subprocess.run(stop, check=True, timeout=10)
            if server.wait(timeout=10):
                raise RuntimeError('gpucc daemon failed at shutdown')
            if pin:
                record = dict(driver_sha256=fingerprint, pid=server.pid,
                              report_sha256=digest(options.report.read_bytes()))
                with receipt.open('x') as stream:
                    print(json.dumps(record), file=stream)
            print(f'gpucc resident replay {time.monotonic() - started:.3f}s including startup and shutdown')
            return result
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()


def check(options):
    if getattr(options, 'resident', False):
        return resident_check(options)
    if getattr(options, 'pin_resident', False) and not getattr(options, 'expected_pid', None):
        raise ValueError('--pin-resident requires --resident')
    root = options.root.resolve()
    rows = [json.loads(line) for line in (root / 'manifest.jsonl').read_text().splitlines()]
    if not rows or [r['id'] for r in rows] != list(range(int((root / 'count').read_text()))):
        raise ValueError('empty, incomplete or reordered capture')
    if options.repeat < 1:
        raise ValueError('repeat must be positive')
    counts = Counter()
    omitted = Counter()
    controls = Counter()
    driver = options.gpucc.resolve()
    driver_hash = digest(driver.read_bytes())
    compiler = [str(driver)]
    if options.socket:
        if not options.socket.is_socket():
            raise ValueError('expected an existing daemon socket')
        compiler += ['--client', '--daemon-sock', str(options.socket.resolve())]
        if getattr(options, 'expected_pid', None):
            compiler.append(f'--daemon-pid={options.expected_pid}')
    if any(r['status'] not in {'ready', 'unsupported-command', 'missing-reference',
                               'other-target-or-format', 'unsupported-language',
                               'preprocessing-failed'} for r in rows):
        raise ValueError('invalid capture status')
    source_db = getattr(options, 'source_db', None)
    db = json.loads(source_db.read_text()) if source_db else None
    batch_size = getattr(options, 'source_batch_size', 1)
    if batch_size < 1 or (batch_size > 1 and db is None):
        raise ValueError('--source-batch-size must be positive and batching requires --source-db')
    wave_size = getattr(options, 'source_wave_size', None)
    if wave_size is not None and (db is None or not 1 <= wave_size <= batch_size):
        raise ValueError('--source-wave-size requires --source-db and a value from 1 to --source-batch-size')
    if db is not None and len(db) != len(rows):
        raise ValueError('source database size differs from capture')
    selected = set(getattr(options, 'ids', None) or [])
    if not selected.issubset(range(len(rows))):
        raise ValueError('unknown input id')
    objects = getattr(options, 'objects', None)
    if objects is not None:
        objects.mkdir()
    with tempfile.TemporaryDirectory() as tmp, options.report.open('x') as out:
        for row in compare_rows(rows, root, compiler, Path(tmp), options, db, selected, objects,
                                batch_size, wave_size):
            row['driver_sha256'] = driver_hash
            row['daemon'] = bool(options.socket)
            if getattr(options, 'expected_pid', None):
                row['resident_pid'] = options.expected_pid
            print(json.dumps(row), file=out, flush=True)
            counts[row['compiler'], row['status']] += 1
            if 'reference_control' in row:
                controls[row['compiler'], row['reference_control']['status']] += 1
            for key in ('unreplayed_flags', 'unreplayed_errors', 'unreplayed_warnings'):
                omitted.update((row['compiler'], flag) for flag in set(row.get(key, [])))
    if digest(driver.read_bytes()) != driver_hash:
        raise RuntimeError('gpucc driver changed during comparison')
    for (compiler, flag), count in sorted(omitted.items()):
        print(compiler, 'unreplayed', flag, count)
    for (compiler, status), count in sorted(counts.items()):
        print(compiler, status, count)
    for (compiler, status), count in sorted(controls.items()):
        print(compiler, 'reference control', status, count)
    return int(bool(omitted) or any(status != 'exact' for _, status in counts)
               or any(status != 'same' for _, status in controls))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(required=True)
    select = sub.add_parser('archive-db', help='select all commands for a thin archive in link order')
    select.add_argument('database', type=Path)
    select.add_argument('archive', type=Path)
    select.add_argument('output', type=Path, help='new compilation database')
    select.add_argument('--ar', default='ar', help='GNU ar executable')
    select.set_defaults(func=archive_database)
    cap = sub.add_parser('capture', help='preprocess a trusted compilation database beside its built objects')
    cap.add_argument('database', type=Path)
    cap.add_argument('root', type=Path)
    cap.add_argument('-j', '--jobs', type=int, default=1)
    cap.add_argument('--ccache-base-dir', type=Path, help='rewrite absolute source and include paths under this base')
    cap.add_argument('--verify-reference', action='store_true', help='check two clean reference recompilations against the build')
    cap.add_argument('--probe-lto-seed', action='store_true',
                     help='also test GCC LTO repeatability with a fixed per-output seed, implies --verify-reference')
    cap.set_defaults(func=capture)
    run = sub.add_parser('check', help='compare whole objects, returning nonzero for incomplete coverage')
    run.add_argument('root', type=Path)
    run.add_argument('report', type=Path)
    run.add_argument('--gpucc', type=Path, required=True)
    mode = run.add_mutually_exclusive_group()
    run.add_argument('--pin-resident', action='store_true',
                     help='verify private daemon executable and PID and save a kernel audit receipt')
    mode.add_argument('--resident', action='store_true', help='start a private gpucc daemon for this replay')
    mode.add_argument('--socket', type=Path, help='connect to a running gpucc daemon')
    run.add_argument('--match-elf', action='store_true', help='use experimental ELF layout and .comment from compiler version')
    run.add_argument('--repeat', type=int, default=2)
    run.add_argument('--max-bytes', type=int, help='record larger inputs as not-run')
    run.add_argument('--source-db', type=Path, help='run gpucc on original sources in a trusted build tree')
    run.add_argument('--source-batch-size', type=int, default=1, metavar='N',
                     help='compile up to N compatible original C files together per invocation')
    run.add_argument('--source-wave-size', type=int, metavar='N',
                     help='limit concurrent inputs within a source batch to N (default: whole batch)')
    run.add_argument('--ids', nargs='+', type=int, help='test these database indices and mark other inputs not-run')
    run.add_argument('--objects', type=Path, help='retain repeat-consistent GPU objects by database index in a new directory')
    run.set_defaults(func=check)
    options = parser.parse_args()
    sys.exit(options.func(options))
