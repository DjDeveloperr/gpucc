#!/usr/bin/env python3
"""Relink one AArch64 test against C and C++ archives from trusted Mesa source reports."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess

import arm64_mesa as mesa
import arm64_parity as parity


def check_row(cwd, entry, row):
    """Supplement mesa.validated with capture, control and replay checks."""
    args = parity.command(entry)
    name = entry['file']
    if (Path(entry['directory']).resolve() != cwd or args.count('-o') != 1
            or name not in args or row['file'] != name
            or row['output'] != args[args.index('-o') + 1]
            or entry.get('output', row['output']) != row['output']
            or row['command_sha256'] != parity.digest(json.dumps(args).encode())):
        raise ValueError(f'inconsistent compile command for {name}')
    ref = cwd / row['output']
    if not mesa.archive_source(row, True):
        data = ref.read_bytes()
        if (row['status'] != 'unsupported-language' or not parity.is_arm_object(data)
                or parity.digest(data) != row['reference_sha256']):
            raise ValueError(f'invalid exclusion for {name}')
        return

    status = 'exact' if row['reference_sha256'] == row['candidate_sha256'] else 'different'
    if (row['status'] != status or type(row['runs']) is not int or row['runs'] < 2
            or row.get('mode') != 'source'
            or row.get('reference_control', {}).get('hashes') != [row['reference_sha256']] * 2
            or row.get('captured_source_sha256', row['source_sha256']) != row['source_sha256']
            or row['flags'] != parity.target_flags(args)):
        raise ValueError(f'inconsistent source report for {name}')
    args, _, _ = parity.relative_inputs(args, cwd, name, row.get('ccache_base_dir'))
    if (('effective_sha256' in row or row.get('ccache_base_dir'))
            and row.get('effective_sha256') != parity.digest(json.dumps(args).encode())):
        raise ValueError(f'changed effective command for {name}')
    diagnostics = [arg for arg in parity.source_flags(args) if parity.is_diagnostic(arg)]
    if (row['diagnostics'] != diagnostics or parity.unreplayed_flags(args)
            or parity.unreplayed_errors(args) or parity.unreplayed_warnings(args)):
        raise ValueError(f'incomplete replay for {name}')
    # Recheck generated headers and other includes, even if the main source is unchanged.
    pp = subprocess.check_output(parity.preprocess_args(args), cwd=cwd)
    if parity.digest(pp) != row['input_sha256']:
        raise ValueError(f'preprocessed input changed for {name}')


def prepare(opt, cwd, out, spec, drivers):
    original, database, report, objects = spec
    db = json.loads(database.read_text())
    report_data = report.read_bytes()
    rows = [json.loads(line) for line in report_data.splitlines()]
    if any(type(r['id']) is not int for r in rows):
        raise ValueError('invalid report index')
    rows.sort(key=lambda r: r['id'])
    if not db or [r['id'] for r in rows] != list(range(len(db))):
        raise ValueError('expected one row per archive member')
    members = [r for r in rows if mesa.archive_source(r, True)]
    for row in members:
        driver = row.get('driver_sha256')
        valid = isinstance(driver, str) and re.fullmatch('[0-9a-f]{64}', driver)
        if not valid and not (opt.allow_legacy_driver and 'driver_sha256' not in row):
            raise ValueError('missing or invalid driver_sha256')
        drivers.add(driver)
        if len(drivers) != 1:
            raise ValueError('mixed compiler identities')
        candidate = objects / f"{row['id']}.o"
        if candidate.is_symlink() or candidate.samefile(cwd / row['output']):
            raise ValueError(f'candidate aliases a reference object for {row["file"]}')

    # Reconstruct from the live build database, independent of the reported subset.
    out.mkdir()
    build = argparse.Namespace(database=cwd / 'compile_commands.json', ar=opt.ar, objects=objects)
    archives = mesa.build_archives(build, cwd, out, db, rows, original, include_cxx=True)
    for entry, row in zip(db, rows):
        check_row(cwd, entry, row)
    # Verify the bytes actually packed, including members never used by ld.
    for kind, archive in archives.items():
        key = 'candidate' if kind == 'gpu' else 'reference'
        data = subprocess.check_output([opt.ar, 'p', archive])
        start = 0
        for row in members:
            end = start + row[key + '_bytes']
            if end <= start or end > len(data) or parity.digest(data[start:end]) != row[key + '_sha256']:
                raise ValueError(f'packed object changed in {archive}: {row["file"]}')
            start = end
        if start != len(data):
            raise ValueError(f'unexpected trailing bytes in {archive}')
    names = {'reference': [Path(r['output']).name for r in members],
             'gpu': [f"{r['id']}.o" for r in members]}
    return dict(original=(cwd / original).resolve(), db=db, rows=rows, members=members,
                report_sha256=parity.digest(report_data),
                archives=archives, names=names)


def definitions(path):
    data = path.read_bytes()
    symbols = parity.external_symbols(data)
    if symbols is None:
        raise ValueError(f'invalid AArch64 object {path}')
    return parity.digest(data), {name for name, info in symbols.items() if info[0]}


def check_cpu_inputs(cwd, libraries, common, support, ar):
    """Even a renamed CPU copy or a definition in the harness can mask missing code."""
    reserved = set()
    hashes = set()
    for lib in libraries:
        for row in lib['rows']:
            sha, defined = definitions(cwd / row['output'])
            hashes.add(sha)
            if mesa.archive_source(row, True):
                reserved.update(defined)

    def check(path):
        sha, defined = definitions(path)
        overlap = reserved & defined
        if sha in hashes or overlap:
            raise ValueError(f'CPU fallback in {path}: {sorted(overlap)[:5]}')
        return sha

    tests = {str(path): check(path) for path in common}
    owners = {}
    for archive in support:
        with archive.open('rb') as source:
            if source.read(8) != b'!<thin>\n':
                raise ValueError(f'expected thin support archive {archive}')
        listing = subprocess.check_output([ar, 't', archive], text=True).splitlines()
        for item in listing:
            path = Path(item).resolve()
            if not Path(item).is_absolute() or path in owners:
                raise ValueError(f'ambiguous support member {item}')
            owners[path] = (archive, check(path))
    return tests, owners


# GNU static g++ startup files and runtime libraries, including glibc linker scripts.
RUNTIME = re.compile(r'(?:[rS]?crt(?:1|i|n|begin[ST]?|endS?)\.o|'
                     r'lib(?:stdc\+\+|gcc(?:_eh)?|atomic(?:_asneeded)?|m(?:-[0-9.]+|vec)?|pthread|c)\.a)')


def audit_map(mapping, cwd, libraries, kind, support, owners, common):
    """Use GNU ld's extraction table. LOAD alone does not imply extraction."""
    header = 'Archive member included to satisfy reference by file (symbol)\n\n'
    if not mapping.startswith(header) or '\n\n' not in mapping[len(header):]:
        raise ValueError('missing GNU ld archive extraction table')
    table = mapping[len(header):].split('\n\n', 1)[0]
    loaded = {(cwd / line[5:]).resolve() for line in mapping.splitlines()
              if line.startswith('LOAD ') and line != 'LOAD linker stubs'}
    chosen = {lib['archives'][kind]: lib for lib in libraries}
    forbidden = {lib['original'] for lib in libraries}
    forbidden.update(path for lib in libraries for side, path in lib['archives'].items() if side != kind)
    forbidden.update((cwd / row['output']).resolve() for lib in libraries for row in lib['rows'])
    expected = chosen.keys() | set(support) | set(common)
    implicit = loaded - expected
    unexpected = {path for path in implicit if not RUNTIME.fullmatch(path.name)}
    if unexpected:
        raise ValueError(f'undeclared link inputs: {sorted(unexpected)}')
    if loaded & forbidden or not expected <= loaded:
        raise ValueError('unexpected archive loads or CPU fallback')
    selected = {str(path): [] for path in chosen}
    cpu = {str(path): [] for path in support}
    runtime = set()
    for line in table.splitlines():
        if line.startswith((' ', '\t')):
            continue
        token = line.split()[0]
        filename, sep, member = token.partition('(')
        path = (cwd / filename).resolve()
        if path in forbidden:
            raise ValueError(f'CPU fallback in map: {token}')
        if path in chosen:
            lib = chosen[path]
            if not sep or not member.endswith(')') or member[:-1] not in lib['names'][kind]:
                raise ValueError(f'unknown archive member {token}')
            row = lib['members'][lib['names'][kind].index(member[:-1])]
            selected[str(path)].append(row['id'])
        elif path in owners and not sep:
            archive, sha = owners[path]
            cpu[str(archive)].append(dict(object=str(path), sha256=sha))
        elif sep and path in implicit:
            runtime.add(str(path))
        else:
            raise ValueError(f'unidentified archive extraction {token}')
    if any(not ids or len(ids) != len(set(ids)) for ids in selected.values()):
        raise ValueError('unused archive or duplicate extraction')
    for path, ids in selected.items():
        print(f'{kind}: extracted {len(ids)} C members from {path}')
    for path, objects in cpu.items():
        print(f'{kind}: extracted {len(objects)} CPU support members from {path}')
    return dict(selected=selected, cpu_support=cpu, runtime_archives=sorted(runtime))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('output', type=Path, help='new results directory')
    p.add_argument('--archive', required=True, action='append', type=Path, nargs=4,
                   metavar=('THIN', 'DATABASE', 'REPORT', 'OBJECTS'))
    p.add_argument('--support', action='append', type=Path, default=[], help='CPU thin archive (repeatable)')
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument('--tests', type=Path, nargs='+', help='prebuilt AArch64 test objects')
    group.add_argument('--nir-tests', type=Path, metavar='MESA', help='build NIR builder and core tests')
    p.add_argument('--gtest', type=Path, help='prebuilt GoogleTest objects for --nir-tests')
    p.add_argument('--ar', default='aarch64-linux-gnu-ar')
    p.add_argument('--cxx', default='aarch64-linux-gnu-g++')
    p.add_argument('--runner', default='qemu-aarch64-static')
    p.add_argument('--link-only', action='store_true')
    p.add_argument('--allow-legacy-driver', action='store_true',
                   help='accept reports uniformly missing driver hashes, with unknown compiler identity')
    opt = p.parse_args()
    if opt.gtest and not opt.nir_tests:
        p.error('--gtest requires --nir-tests')
    out = opt.output.resolve()
    out.mkdir()
    first = json.loads(opt.archive[0][1].read_text())
    if not first:
        p.error('empty archive database')
    cwd = Path(first[0]['directory']).resolve()
    drivers = set()
    libraries = [prepare(opt, cwd, out / str(i), spec, drivers) for i, spec in enumerate(opt.archive)]
    driver = drivers.pop()
    print('Reported GPU driver:', driver or 'UNKNOWN (legacy reports)', flush=True)
    support = [(cwd / path).resolve() for path in opt.support]
    paths = [lib['original'] for lib in libraries] + support
    if len(set(paths)) != len(paths):
        raise ValueError('duplicate archive or CPU fallback')
    if opt.nir_tests:
        nir = [lib for lib in libraries if lib['original'] == (cwd / 'src/compiler/nir/libnir.a').resolve()]
        if len(nir) != 1:
            p.error('--nir-tests requires libnir.a as a tested archive')
        lib = nir[0]
        evaluator = [r for r in lib['members'] if Path(r['file']).name == 'nir_constant_expressions.c']
        if len(evaluator) != 1:
            p.error('expected one NIR constant evaluator')
        command = parity.command(lib['db'][evaluator[0]['id']])
        flags = [a for a in command if a.startswith(('-I', '-D'))]
        src = opt.nir_tests.resolve() / 'src'
        common = mesa.compile_tests(opt, cwd, out, flags, src, src / 'compiler/nir/tests',
                                    ['builder_tests', 'core_tests'], 'nir-tests')
    else:
        common = [path.resolve() for path in opt.tests]
    tests, owners = check_cpu_inputs(cwd, libraries, common, support, opt.ar)
    summary = dict(driver_sha256=driver, cpu_tests=tests, archives=[], links={})
    for lib in libraries:
        keys = ('id', 'file', 'reference_sha256', 'candidate_sha256', 'status', 'runs',
                'command_sha256', 'source_sha256', 'input_sha256')
        summary['archives'].append(dict(
            original=str(lib['original']), report_sha256=lib['report_sha256'],
            members=[dict({k: r[k] for k in keys}, daemon=r.get('daemon')) for r in lib['members']],
            excluded=[r['file'] for r in lib['rows'] if not mesa.archive_source(r, True)]))
    for kind in ('reference', 'gpu'):
        mapping = out / (kind + '.map')
        archives = [lib['archives'][kind] for lib in libraries]
        subprocess.run([opt.cxx, '-static', '-pthread', '-Wl,--gc-sections',
                        '-Xlinker', '-Map', '-Xlinker', mapping, *common, '-Wl,--start-group',
                        *archives, *support, '-lm', '-Wl,--end-group', '-o', out / kind],
                       cwd=cwd, env=dict(os.environ, LC_ALL='C'), check=True)
        summary['links'][kind] = audit_map(mapping.read_text(), cwd, libraries, kind, support, owners, common)
    summary['tests_passed'] = None
    if not opt.link_only:
        args = ['--gtest_print_time=0'] if opt.nir_tests else []
        for kind in ('reference', 'gpu'):
            with (out / (kind + '.log')).open('wb') as log:
                subprocess.run([opt.runner, out / kind, *args], stdout=log, stderr=subprocess.STDOUT,
                               check=True, timeout=120)
        reference = (out / 'reference.log').read_bytes()
        if reference != (out / 'gpu.log').read_bytes():
            raise ValueError('test output differs')
        if opt.nir_tests and not re.search(rb'\[  PASSED  \] [1-9][0-9]* tests?\.', reference):
            raise ValueError('no passing GoogleTest cases')
        summary['tests_passed'] = True
        print('Both tests exited successfully with identical logs')
    (out / 'links.json').write_text(json.dumps(summary, indent=2) + '\n')


if __name__ == '__main__':
    main()
