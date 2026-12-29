#!/usr/bin/env python3
"""Inventory Linux Rust commands independently of compile_commands.json.

Use a clean build to avoid stale .cmd files. This inspects the recorded
commands and their products, including host crates and target metadata.
It neither runs commands nor infers final link membership.

Run on a trusted, quiescent object tree. Use --map OLD=NEW for each build
mount that moved. Only file reads use the mappings. Keep the local report
private as it contains recorded paths. After an independent reference build,
pass the first report as --baseline to compare commands, inputs and outputs.
Identical snapshots alone cannot establish that a rebuild occurred.

Exit 1 means Rust is unsupported, even for identical reference snapshots.
Exit 2 means the inventory is empty, invalid or incomplete.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import shlex

from arm64_parity import digest, is_arm_object


ASSIGN = re.compile(r'^(savedcmd|cmd|source|deps)_(.+?)[ \t]*:?=[ \t]*(.*)$', re.M)
RUSTC = re.compile(r'(?:rustc(?:-[0-9.]+)?|clippy-driver)')
COMPILER_TOKEN = re.compile(rf"""(?:^|[\s/'"]){RUSTC.pattern}(?=$|[\s'"])""")
RUST_SOURCE = re.compile(r"""\.rs(?:$|[\s'";])""")


def rust_record(output, fields):
    if any(s.endswith('.rs') for s in fields.get('source', [])):
        return True
    for command in fields.get('cmd', []):
        if COMPILER_TOKEN.search(command):
            return True
        if output.endswith(('.o', '.so', '.rlib')) and RUST_SOURCE.search(command):
            return True
    return False


def commands(root):
    """Read logical make assignments. Never evaluate shell or make expressions."""
    def fail(error):
        raise error

    for directory, _, files in os.walk(root, onerror=fail):
        for name in files:
            if not name.endswith('.cmd'):
                continue
            path = Path(directory) / name
            data = path.read_bytes()
            if all(marker not in data for marker in (b'rustc', b'.rs', b'clippy-driver')):
                continue
            text = data.decode(errors='surrogateescape').replace('\\\n', ' ')
            records = {}
            for key, output, value in ASSIGN.findall(text):
                if key == 'savedcmd':
                    key = 'cmd'
                records.setdefault(output, {}).setdefault(key, []).append(value.strip())
            for output, fields in records.items():
                if not rust_record(output, fields):
                    continue
                if 'cmd' not in fields or any(len(v) != 1 for v in fields.values()):
                    raise ValueError(f'missing or ambiguous Rust record in {path}')
                yield path.relative_to(root), output, {k: v[0] for k, v in fields.items()}, digest(data)


def rust_args(command, path):
    lexer = shlex.shlex(command, posix=True, punctuation_chars=';&|')
    lexer.whitespace_split = True
    lexer.commenters = ''
    args = list(lexer)
    compilers = [i for i, arg in enumerate(args) if '=' not in arg and RUSTC.fullmatch(Path(arg).name)]
    if len(compilers) != 1:
        raise ValueError(f'expected one rustc invocation in {path}')
    start = compilers[0]
    end = next((i for i in range(start, len(args)) if re.fullmatch('[;&|]+', args[i])), len(args))
    return args[start:end], end < len(args)


def values(args, option):
    for i, arg in enumerate(args):
        if arg == option:
            if i + 1 == len(args):
                raise ValueError(f'missing value of {option}')
            yield args[i + 1]
        elif arg.startswith(option + '='):
            yield arg[len(option) + 1:]


def single(args, option, default=None):
    found = list(values(args, option))
    if len(found) > 1:
        raise ValueError(f'ambiguous {option}')
    return found[0] if found else default


def products(args, emits, output, artifact):
    paths = {output}
    primary = set()
    explicit = single(args, '-o')
    if explicit:
        primary.add(artifact(explicit))
    for emit in emits:
        kind, sep, path = emit.partition('=')
        if not sep or kind == 'dep-info':
            continue
        path = artifact(path)
        if kind in ('obj', 'link'):
            primary.add(path)
        paths.add(path)
    if primary and output not in primary:
        raise ValueError(f'command output differs from {output}')
    return sorted(paths | primary)


def fingerprint(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def inventory(root, mappings=()):
    root = root.resolve(strict=True)
    config = (root / '.config').read_bytes()
    version = re.search(rb'^CONFIG_RUSTC_VERSION_TEXT="(.*)"$', config, re.M)
    mappings = sorted(mappings, key=lambda pair: -len(pair[0].parts))
    cache = {}

    def locate(name):
        path = Path(name)
        for old, new in mappings:
            if path.is_relative_to(old):
                return new / path.relative_to(old)
        return root / path

    def artifact(name):
        path = locate(name).resolve()
        if not path.is_relative_to(root) or path == root:
            raise ValueError(f'output outside object tree: {name}')
        return str(path.relative_to(root))

    def hash_file(name, errors):
        path = locate(name)
        if not path.is_file():
            errors.append(f'missing file: {name}')
            return None
        if path not in cache:
            cache[path] = fingerprint(path)
        return cache[path]

    rows = {}
    for path, name, fields, cmd_hash in commands(root):
        output = artifact(name)
        if output in rows:
            raise ValueError(f'duplicate Rust output: {output}')
        command = fields['cmd']
        args, postprocess = rust_args(command, path)
        sources = [a for a in args if not a.startswith('-') and a.endswith('.rs')]
        if len(sources) != 1 or ('source' in fields and locate(fields['source']) != locate(sources[0])):
            raise ValueError(f'inconsistent crate root in {path}')
        source = sources[0]
        target = single(args, '--target')
        role = 'host' if target is None else 'target'
        errors = []
        if target is not None and not target.startswith('aarch64-'):
            errors.append('other target')
        if output.endswith('.o') and not target:
            role = 'unknown'
            errors.append('no explicit target for object')

        emits = [e for value in values(args, '--emit') for e in value.split(',')]
        hashes = {p: hash_file(p, errors) for p in products(args, emits, output, artifact)}
        for product, sha in hashes.items():
            if sha == digest(b''):
                errors.append(f'empty product: {product}')
        if hashes[output] and output.endswith('.o'):
            with (root / output).open('rb') as obj:
                if not is_arm_object(obj.read(64)):
                    errors.append('other target or format')

        # Kbuild records CONFIG_* wildcards alongside literal dep-info files.
        # Hash the whole config and preserve the wildcard list in cmd_file_sha256.
        deps = re.sub(r'\$\(wildcard include/config/[^)]+\)', '', fields.get('deps', ''))
        if '$(' in deps:
            errors.append('unresolved make dependencies')
        inputs = set(shlex.split(deps))
        inputs.add(source)
        responses = [a[1:] for a in args if a.startswith('@')]
        inputs.update(responses)
        input_hashes = {p: hash_file(p, errors) for p in sorted(inputs)}
        rows[output] = dict(
            status='unsupported-language', language='rust', compiler=args[0], role=role,
            target=target, crate=single(args, '--crate-name', Path(source).stem.replace('-', '_')),
            crate_type=list(values(args, '--crate-type')), edition=single(args, '--edition'),
            extern=list(values(args, '--extern')), emit=emits, postprocess=postprocess,
            file=source, output=output, cmd_file=str(path), cmd_file_sha256=cmd_hash,
            command_sha256=digest(command.encode(errors='surrogateescape')),
            source_sha256=input_hashes[source], input_count=len(inputs),
            inputs_sha256=digest(json.dumps(input_hashes, sort_keys=True).encode()),
            response_sha256={p: input_hashes[p] for p in responses},
            reference_sha256=hashes[output], products_sha256=hashes, errors=errors)
    if not rows:
        raise ValueError('no Rust commands found')
    return dict(schema='kbuild-rust-v1', config_sha256=digest(config),
                version=version[1].decode() if version else None,
                units=[rows[key] for key in sorted(rows)])


def compare(report, baseline):
    if baseline['schema'] != report['schema']:
        raise ValueError('incompatible baseline')
    previous = {row['output']: row for row in baseline['units']}
    if (not previous or len(previous) != len(baseline['units']) or
            any(row['status'] != 'unsupported-language' for row in previous.values())):
        raise ValueError('empty, invalid or duplicate baseline')
    for row in report['units']:
        old = previous.pop(row['output'], None)
        if old is None:
            row['snapshot'] = 'added'
        elif row['errors'] or old['errors']:
            row['snapshot'] = 'incomplete'
        else:
            changed = [k for k in ('command_sha256', 'cmd_file_sha256', 'inputs_sha256',
                                    'products_sha256') if row[k] != old[k]]
            if report['config_sha256'] != baseline['config_sha256']:
                changed.append('config_sha256')
            row['changed_products'] = sorted(
                p for p in row['products_sha256'].keys() | old['products_sha256'].keys()
                if row['products_sha256'].get(p) != old['products_sha256'].get(p))
            row['changed'] = changed
            row['snapshot'] = 'changed' if changed else 'identical'
    report['removed'] = sorted(previous)


def mapping(value):
    old, sep, new = value.partition('=')
    if not sep or not Path(old).is_absolute() or not Path(new).is_absolute():
        raise argparse.ArgumentTypeError('expected OLD=NEW with absolute paths')
    return Path(old), Path(new)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('obj', type=Path)
    parser.add_argument('report', type=Path, help='new JSON report')
    parser.add_argument('--map', type=mapping, default=[], action='append', help='remap a recorded path prefix')
    parser.add_argument('--baseline', type=Path, help='previous reference inventory')
    options = parser.parse_args(argv)
    try:
        report = inventory(options.obj, options.map)
        if options.baseline:
            compare(report, json.loads(options.baseline.read_text()))
        rows = report['units']
        summary = dict(status=Counter(r['status'] for r in rows), roles=Counter(r['role'] for r in rows),
                       incomplete=sum(bool(r['errors']) for r in rows))
        if options.baseline:
            summary.update(snapshots=Counter(r['snapshot'] for r in rows), removed=len(report['removed']))
        report['summary'] = summary
        with options.report.open('x') as out:
            print(json.dumps(report, sort_keys=True, indent=2), file=out)
        print(json.dumps(summary, sort_keys=True))
        return 2 if summary['incomplete'] else 1
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    raise SystemExit(main())
