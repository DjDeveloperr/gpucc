#!/usr/bin/env python3
"""Link and run selected Mesa utility tests against both sides of a source parity report."""
import argparse
import json
from pathlib import Path
import subprocess

from arm64_parity import command, digest, is_arm_object, symbol_diff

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
    pairs = {'reference': [], 'gpu': []}
    cwd, flags = None, None
    for name in modules:
        suffix = ('util', *Path(name + '.c').parts)
        found = [r for r in records if Path(r['file']).parts[-len(suffix):] == suffix
                 and r['status'] in ('exact', 'different')]
        if len(found) != 1:
            raise ValueError(f'expected one tested util/{name}.c, found {len(found)}')
        row = found[0]
        i = row['id']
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
            pairs[kind].append(path)
        print(f'{name}.c  {row["status"]}  {row["candidate_sha256"]}', flush=True)
    return cwd, flags, pairs


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('suite', choices=SUITES)
    p.add_argument('database', type=Path)
    p.add_argument('report', type=Path)
    p.add_argument('objects', type=Path)
    p.add_argument('output', type=Path, help='new directory for both executables and test objects')
    p.add_argument('--mesa', type=Path, required=True, help='Mesa source root')
    p.add_argument('--gtest', type=Path, help='directory with prebuilt ARM64 gtest-all.o and gtest_main.o')
    p.add_argument('--cxx', default='aarch64-linux-gnu-g++')
    p.add_argument('--runner', default='qemu-aarch64-static')
    p.add_argument('--link-only', action='store_true', help='run the executables later on another host')
    opt = p.parse_args()
    modules, tests = SUITES[opt.suite]
    records = [json.loads(line) for line in opt.report.read_text().splitlines()]
    cwd, flags, pairs = inputs(json.loads(opt.database.read_text()), records, opt.objects.resolve(), modules)
    src = opt.mesa.resolve() / 'src'
    out = opt.output.resolve()
    out.mkdir()
    flags += ['-I' + str(src / 'gtest/include'), '-I' + str(src / 'gtest')]
    common = []
    sources = []
    for unit in ('gtest-all', 'gtest_main'):
        if opt.gtest:
            common.append(opt.gtest.resolve() / (unit + '.o'))
        else:
            sources.append(src / 'gtest/src' / (unit + '.cc'))
    sources.extend(src / 'util/tests' / (test + '.cpp') for test in tests)
    extra = {'util': 'mesa-queue.cpp', 'unpack': 'mesa-unpack.cpp'}
    if opt.suite in extra:
        sources.append(Path(__file__).resolve().parents[1] / 'tests/aarch64' / extra[opt.suite])
    for source in sources:
        obj = out / (source.stem + '.o')
        subprocess.run([opt.cxx, *flags, '-std=c++20', '-O1', '-c', source, '-o', obj], cwd=cwd, check=True)
        common.append(obj)
    for kind, selected in pairs.items():
        exe = out / kind
        # Explicit objects precede the support archive. The archive must not
        # satisfy a missing definition from one of the selected modules.
        subprocess.run([opt.cxx, '-static', '-pthread', '-Wl,--gc-sections',
                        '-Xlinker', '-Map', '-Xlinker', out / (kind + '.map'), *common, *selected,
                        'src/util/libmesa_util.a', '-lm', '-o', exe], cwd=cwd, check=True)
        if not opt.link_only:
            subprocess.run([opt.runner, exe, '--gtest_print_time=0'], check=True, timeout=120)


if __name__ == '__main__':
    main()
