#!/usr/bin/env python3
"""Link and run selected Mesa tests against both sides of a source parity report."""
import argparse
import json
from pathlib import Path
import subprocess

from arm64_parity import archive_database, command, digest, external_symbols, is_arm_object, symbol_diff

SUITES = {
    'util': (['u_queue', 'u_thread', 'u_cpu_detect', 'u_math', 'ralloc', 'u_idalloc'],
             ['u_idalloc_test', 'u_idalloc_sparse_rollover_test', 'gc_alloc_tests', 'u_cpu_detect_test']),
    'math': (['float8', 'half_float', 'double', 'softfloat'], ['float8_test', 'half_float_test']),
    'containers': (['blob', 'dag', 'lut', 'rb_tree', 'set', 'sparse_array',
                    'string_buffer', 'u_dynarray', 'range_minimum_query', 'u_vector'],
                   ['blob_test', 'dag_test', 'lut_test', 'rb_tree_test', 'set_test',
                    'sparse_array_test', 'string_buffer_test', 'u_dynarray_test',
                    'range_minimum_query_test', 'vector_test']),
    'unpack': (['format/u_format_unpack_neon'], []),
    'division': (['fast_idiv_by_const'], ['fast_idiv_by_const_test', 'fast_urem_by_const_test']),
}


def inputs(db, records, objects, modules):
    """Require the same command, source and stable objects used in the comparison."""
    selected = []
    for name in modules:
        suffix = ('util', *Path(name + '.c').parts)
        found = [r for r in records if Path(r['file']).parts[-len(suffix):] == suffix
                 and r['status'] in ('exact', 'different')]
        if len(found) != 1:
            raise ValueError(f'expected one tested util/{name}.c, found {len(found)}')
        selected.append(found[0])
    return validated(db, selected, objects)


def validated(db, selected, objects):
    pairs = {'reference': [], 'gpu': []}
    cwd, flags = None, None
    for row in selected:
        name = row['file']
        i = row['id']
        if not isinstance(i, int) or not 0 <= i < len(db):
            raise ValueError('invalid database index')
        entry = db[i]
        args = command(entry)
        work = Path(entry['directory']).resolve()
        if (row.get('mode') != 'source' or row.get('runs', 0) < 2 or
                row.get('reference_control', {}).get('status') != 'same'):
            raise ValueError(f'need repeated source builds and stable reference controls for {name}')
        if (entry['file'] != row['file'] or digest(json.dumps(args).encode()) != row['command_sha256']
                or digest((work / entry['file']).read_bytes()) != row['source_sha256']
                or args[args.index('-o') + 1] != row['output']):
            raise ValueError(f'command or source changed for {name}')
        if cwd is None:
            cwd = work
            flags = [a for a in args if a.startswith(('-I', '-D'))]
        elif cwd != work:
            raise ValueError('mixed Mesa build directories')
        for kind, path, key in [('reference', work / row['output'], 'reference_sha256'),
                                ('gpu', objects / f'{i}.o', 'candidate_sha256')]:
            data = path.read_bytes()
            if not is_arm_object(data) or digest(data) != row[key]:
                raise ValueError(f'{kind} object changed for {name}')
            if kind == 'reference':
                reference = data
            else:
                changes = symbol_diff(reference, data)
                if changes is None or any(changes[k] for k in ('missing', 'extra', 'changed')):
                    raise ValueError(f'different external definitions for {name}')
                if changes['changed_tls_imports']:
                    raise ValueError(f'incompatible TLS imports for {name}')
            pairs[kind].append(path)
        print(f'{name}  {row["status"]}  {row["candidate_sha256"]}', flush=True)
    return cwd, flags, pairs


def archive_source(row, include_cxx=False):
    if row['file'].endswith('.c'):
        return True
    return (include_cxx and row['file'].endswith(('.cc', '.cpp', '.cxx', '.C'))
            and row['status'] != 'unsupported-language')


def c_members(db, records, include_cxx=False):
    if len(records) != len(db) or {r['id'] for r in records} != set(range(len(db))):
        raise ValueError('expected one report row per archive member')
    members = []
    for row in sorted(records, key=lambda r: r['id']):
        name = db[row['id']]['file']
        if name != row['file']:
            raise ValueError('archive member changed')
        if not archive_source(row, include_cxx):
            print(f'Excluding non-C member {name}', flush=True)
            continue
        if row['status'] not in ('exact', 'different'):
            raise ValueError(f'no stable GPU object for {name}')
        if any(row.get(key) != [] for key in ('unreplayed_errors', 'unreplayed_flags', 'unreplayed_warnings')):
            raise ValueError(f'incomplete flag replay for {name}')
        members.append(row)
    if not members:
        raise ValueError('no C members in archive')
    return members


def build_archives(opt, cwd, out, db, records, archive_path='src/util/libmesa_util.a', *, include_cxx=False):
    # Require the actual ordered membership of the selected thin archive.
    # A filtered compilation database could conceal missing C objects.
    manifest = out / 'archive.json'
    archive_database(argparse.Namespace(database=opt.database, ar=opt.ar, output=manifest,
                                        archive=cwd / archive_path))
    if json.loads(manifest.read_text()) != db:
        raise ValueError(f'use the complete ordered archive-db output for {archive_path}')
    _, _, pairs = validated(db, c_members(db, records, include_cxx), opt.objects.resolve())
    archives = {}
    for kind, members in pairs.items():
        names = [path.name for path in members]
        if len(set(names)) != len(names):
            raise ValueError('ambiguous archive member names')
        archive = out / (kind + '.a')
        subprocess.run([opt.ar, 'rcsD', archive, *members], check=True)
        if subprocess.check_output([opt.ar, 't', archive], text=True).splitlines() != names:
            raise ValueError(f'wrong membership in {archive}')
        archives[kind] = archive
    return archives


def nir_input(db, records, objects):
    selected = [r for r in records if Path(r['file']).parts[-3:] ==
                ('compiler', 'nir', 'nir_constant_expressions.c')]
    if len(selected) != 1 or selected[0]['status'] not in ('exact', 'different'):
        raise ValueError('expected a single tested NIR constant evaluator')
    if any(selected[0].get(key) != [] for key in
           ('unreplayed_errors', 'unreplayed_flags', 'unreplayed_warnings')):
        raise ValueError('incomplete flag replay for the NIR evaluator')
    return validated(db, selected, objects)


def run_nir(opt, db, records):
    if opt.c_archive:
        raise ValueError('--c-archive selects the utility archive only')
    cwd, flags, pairs = nir_input(db, records, opt.objects.resolve())
    out = opt.output.resolve()
    out.mkdir()
    ref = out / 'renamed.o'
    # Only the temporary reference copy gets a new entry point. Verify
    # both entry points before linking with libnir.a to prevent fallback.
    symbol = 'nir_eval_const_opcode'
    for kind, paths in pairs.items():
        symbols = external_symbols(paths[0].read_bytes())
        entry = symbols.get(symbol) if symbols else None
        if not entry or not entry[0] or entry[1] & 15 != 2:
            raise ValueError(f'missing {kind} evaluator function')
    subprocess.run([opt.objcopy, '--redefine-sym', symbol + '=reference_eval',
                    pairs['reference'][0], ref], check=True)
    harness = Path(__file__).resolve().parents[1] / 'tests/aarch64/mesa-nir.c'
    exe = out / 'compare'
    subprocess.run([opt.cc, *flags, '-std=gnu11', '-O2', '-static', '-pthread',
                    harness, ref, pairs['gpu'][0], '-Wl,--gc-sections,--start-group',
                    'src/compiler/nir/libnir.a', 'src/util/libmesa_util.a', '-lm',
                    '-Wl,--end-group', '-Xlinker', '-Map', '-Xlinker', out / 'compare.map',
                    '-o', exe], cwd=cwd, check=True)
    if not opt.link_only:
        subprocess.run([opt.runner, exe], check=True, timeout=60)


def compile_tests(opt, cwd, out, flags, src, test_dir, tests, suite):
    flags = flags + ['-I' + str(src / 'gtest/include'), '-I' + str(src / 'gtest')]
    common = []
    sources = []
    for unit in ('gtest-all', 'gtest_main'):
        if opt.gtest:
            common.append(opt.gtest.resolve() / (unit + '.o'))
        else:
            sources.append(src / 'gtest/src' / (unit + '.cc'))
    sources.extend(test_dir / (test + '.cpp') for test in tests)
    extra = {'util': 'mesa-queue.cpp', 'unpack': 'mesa-unpack.cpp'}
    if suite in extra:
        sources.append(Path(__file__).resolve().parents[1] / 'tests/aarch64' / extra[suite])
    for source in sources:
        obj = out / (source.stem + '.o')
        subprocess.run([opt.cxx, *flags, '-std=c++20', '-O1', '-c', source, '-o', obj], cwd=cwd, check=True)
        common.append(obj)
    return common


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('suite', choices=[*SUITES, 'nir', 'nir-tests'])
    p.add_argument('database', type=Path)
    p.add_argument('report', type=Path)
    p.add_argument('objects', type=Path)
    p.add_argument('output', type=Path, help='new directory for both executables and test objects')
    p.add_argument('--mesa', type=Path, help='Mesa source root for the GoogleTest suites')
    p.add_argument('--gtest', type=Path, help='directory with prebuilt ARM64 gtest-all.o and gtest_main.o')
    p.add_argument('--c-archive', action='store_true', help='rebuild separate C-only support archives')
    p.add_argument('--ar', default='ar')
    p.add_argument('--cc', default='aarch64-linux-gnu-gcc')
    p.add_argument('--objcopy', default='aarch64-linux-gnu-objcopy')
    p.add_argument('--cxx', default='aarch64-linux-gnu-g++')
    p.add_argument('--runner', default='qemu-aarch64-static')
    p.add_argument('--link-only', action='store_true', help='run the executables later on another host')
    opt = p.parse_args()
    records = [json.loads(line) for line in opt.report.read_text().splitlines()]
    db = json.loads(opt.database.read_text())
    if opt.suite == 'nir':
        return run_nir(opt, db, records)
    if not opt.mesa:
        p.error('--mesa is required for the GoogleTest suites')
    src = opt.mesa.resolve() / 'src'
    out = opt.output.resolve()
    nir_tests = opt.suite == 'nir-tests'
    if nir_tests:
        # Both executables must resolve NIR calls from their own archives.
        # The generated evaluator supplies the build's compiler include paths.
        cwd, flags, _ = nir_input(db, records, opt.objects.resolve())
        out.mkdir()
        archives = build_archives(opt, cwd, out, db, records, 'src/compiler/nir/libnir.a')
        pairs = {kind: [] for kind in archives}
        tests = ['builder_tests', 'core_tests']
        test_dir = src / 'compiler/nir/tests'
        support = ['src/compiler/libcompiler.a', 'src/util/libmesa_util.a', 'src/util/blake3/libblake3.a']
    else:
        modules, tests = SUITES[opt.suite]
        cwd, flags, pairs = inputs(db, records, opt.objects.resolve(), modules)
        out.mkdir()
        archives = (build_archives(opt, cwd, out, db, records) if opt.c_archive else
                    dict.fromkeys(pairs, cwd / 'src/util/libmesa_util.a'))
        test_dir = src / 'util/tests'
        support = []
    common = compile_tests(opt, cwd, out, flags, src, test_dir, tests, opt.suite)
    for kind, selected in pairs.items():
        exe = out / kind
        # Explicit objects precede the support archive. The archive must not
        # satisfy a missing definition from one of the selected modules.
        subprocess.run([opt.cxx, '-static', '-pthread', '-Wl,--gc-sections',
                        '-Xlinker', '-Map', '-Xlinker', out / (kind + '.map'), *common, *selected,
                        '-Wl,--start-group', archives[kind], *support, '-lm', '-Wl,--end-group',
                        '-o', exe], cwd=cwd, check=True)
        if not opt.link_only:
            subprocess.run([opt.runner, exe, '--gtest_print_time=0'], check=True, timeout=120)


if __name__ == '__main__':
    main()
