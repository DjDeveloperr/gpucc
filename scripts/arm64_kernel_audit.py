#!/usr/bin/env python3
"""Audit staged ARM64 vmlinux.a inputs and optional Kbuild link and boot evidence."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import subprocess
import time

from arm64_parity import command, digest, is_arm_object, symbol_diff

IMAGE = 'arch/arm64/boot/Image'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def fingerprint(value):
    return digest(json.dumps(value, sort_keys=True).encode())


def local(root, name):
    path = root / name
    require(path.is_relative_to(root) and '..' not in path.parts and path.resolve() == path
            and path.is_file(), f'unsafe or missing input {name}')
    return path


def members(root, archive, ar):
    path = local(root, archive)
    with path.open('rb') as stream:
        require(stream.read(8) == b'!<thin>\n', f'expected a thin archive: {archive}')
    listing = subprocess.check_output([ar, 't', path], text=True).splitlines()
    result = []
    for line in listing:
        # GNU and LLVM ar resolve thin member names against the absolute archive.
        obj = Path(line)
        require(obj.is_absolute() and obj.suffix == '.o', f'invalid archive member {line}')
        name = obj.relative_to(root)
        local(root, name)
        result.append(str(name))
    require(result and len(result) == len(set(result)), f'empty or duplicate members in {archive}')
    return result


def selections(files, base):
    selected = {}
    for path in files:
        lines = path.read_text().splitlines()
        require(lines, f'empty selection {path}')
        for line in lines:
            candidate, name = line.split()
            require(name not in selected, f'duplicate selection {name}')
            selected[name] = (base / candidate).resolve(strict=True)
    return selected


def reports(runs, selected):
    """Join by retained candidate path and target, never by basename or content."""
    evidence = {}
    receipts = []
    explicit = bool(selected)
    for directory, driver in runs:
        root = Path(directory).resolve(strict=True)
        require(re.fullmatch('[0-9a-f]{64}', driver), 'expected a pinned driver SHA-256')
        capture = root / 'input'
        manifest = list(map(json.loads, (capture / 'manifest.jsonl').read_text().splitlines()))
        report = (root / 'report.jsonl').read_bytes()
        rows = sorted(map(json.loads, report.splitlines()), key=lambda r: r['id'])
        require(len(rows) == len(manifest) == int((capture / 'count').read_text()) > 0
                and all(type(r['id']) is int and r['id'] == i
                        for records in (manifest, rows) for i, r in enumerate(records)),
                'incomplete or duplicate capture/report IDs')
        run = digest(report)
        resident = rows[0]['daemon']
        require(type(resident) is bool and all(r['driver_sha256'] == driver and r['daemon'] is resident
                                               for r in rows), 'driver mismatch or mixed daemon modes')
        if resident:
            receipt = json.loads(local(root, 'report.jsonl.resident.json').read_bytes())
            pid = receipt.get('pid')
            require(type(pid) is int and pid > 0 and receipt.get('driver_sha256') == driver
                    and receipt.get('report_sha256') == run
                    and all(type(r.get('resident_pid')) is int and r['resident_pid'] == pid for r in rows),
                    'invalid resident daemon receipt')
        else:
            require(all('resident_pid' not in r for r in rows), 'unexpected resident PID')
        used = 0
        require(len({os.path.normpath(r['output']) for r in rows}) == len(rows),
                'duplicate report target')
        for record, row in zip(manifest, rows):
            i = row['id']
            name = os.path.normpath(row['output'])
            require(record['output'] == row['output'], f'capture output mismatch for {name}')
            candidate = root / 'objects' / f'{i}.o'
            if explicit and selected.get(name) != candidate:
                continue
            require(name not in evidence, f'duplicate report output {name}')
            require(record['status'] == 'ready' and all(row.get(k) == v for k, v in record.items()
                                                       if k != 'status'), f'changed capture for {name}')
            require(row['mode'] == 'source' and type(row['runs']) is int and row['runs'] >= 3
                    and row['reference_control'] == dict(status='same', hashes=[row['reference_sha256']] * 2)
                    and all(row[k] == [] for k in ('unreplayed_flags', 'unreplayed_errors', 'unreplayed_warnings')),
                    f'unstable or incomplete source comparison for {name}')
            # Older receipts only stored the first hash and a byte-equality
            # count. When individual hashes exist every run must agree.
            if 'candidate_hashes' in row:
                hashes = row['candidate_hashes']
                require(isinstance(hashes, list) and len(hashes) == row['runs']
                        and all(h == row['candidate_sha256'] for h in hashes),
                        f'inconsistent candidate repeats for {name}')
            folder = capture / str(i)
            require(digest((folder / 'reference.o').read_bytes()) == row['reference_sha256']
                    and digest((folder / Path(row['file']).name).read_bytes()) == row['input_sha256'],
                    f'changed capture bytes for {name}')
            selected[name] = local(root, candidate.relative_to(root))
            evidence[name] = (run, row)
            used += 1
        require(used, 'report matches no selected candidate')
        require(all(name in evidence for name, path in selected.items()
                    if path.parent == root / 'objects'), 'selected candidate has the wrong report target')
        receipts.append(dict(report_sha256=run, driver_sha256=driver, rows=len(rows), used=used))
    return receipts, evidence


def recipe(ref, tree, name):
    obj = Path(name)
    filename = obj.with_name('.' + obj.name + '.cmd')
    text = local(ref, filename).read_bytes()
    require(text == local(tree, filename).read_bytes(), f'changed Kbuild command for {name}')
    lines = text.decode().splitlines()
    key, cmd = lines[0].split(' := ', 1)
    require(key.startswith(('savedcmd_', 'cmd_')) and os.path.normpath(key.split('_', 1)[1]) == name,
            f'wrong Kbuild target for {name}')
    sources = [line.split(' := ', 1) for line in lines if line.startswith('source_')]
    source = None
    if sources:
        require(len(sources) == 1 and os.path.normpath(sources[0][0][7:]) == name,
                f'ambiguous source for {name}')
        source = sources[0][1]
    return cmd, source, digest(text)


def source_matches(filename, arg):
    if filename == arg:
        return True
    if not arg.is_absolute():
        return filename.parts[-len(arg.parts):] == arg.parts
    # Kbuild can spell an absolute input as subdir/../file.S. Verify
    # both the lexical path and the live file so a symlink followed by
    # ".." cannot silently redirect the command to a different source.
    return (filename.is_absolute() and '..' in arg.parts
            and Path(os.path.normpath(arg)) == filename
            and arg.is_file() and filename.is_file() and arg.samefile(filename))


def check_row(ref, tree, name, row, cmd, source, original, live, symbols):
    args = command(dict(command=cmd))
    require(source and source.endswith(('.c', '.S')) and '-c' in args and args.count('-o') == 1
            and args[args.index('-o') + 1] == row['output']
            and digest(json.dumps(args).encode()) == row['command_sha256'],
            f'wrong compiler command for {name}')
    # Kbuild may record a relative generated source in the command and
    # an absolute path under the original build mount in the compilation DB.
    filename = Path(row['file'])
    inputs = [Path(arg) for arg in args if arg.endswith(('.c', '.S'))]
    require(len(inputs) == 1 and Path(source).name == filename.name
            and source_matches(filename, inputs[0]),
            f'wrong source file for {name}')
    require(digest((ref / source).read_bytes()) == digest((tree / source).read_bytes())
            == row['captured_source_sha256'] == row['source_sha256'], f'stale source for {name}')
    require(digest(original) == row['reference_sha256'] and digest(live) == row['candidate_sha256']
            and row['status'] == ('exact' if original == live else 'different'),
            f'wrong parity result for {name}')
    diff = symbol_diff(original, live)
    incompatible = ('missing', 'extra', 'changed', 'changed_tls_imports')
    require(diff is not None and not any(diff[key] for key in incompatible)
            and not set(diff['added_undefined']) - symbols, f'incompatible symbols for {name}')


def inventory(opt, ref, tree):
    order = members(ref, 'vmlinux.a', opt.ar)
    require(order == members(tree, 'vmlinux.a', opt.ar), 'changed vmlinux.a membership or order')
    if opt.members:
        require(opt.members.read_text().splitlines() == [str(tree / name) for name in order],
                'saved member listing differs from vmlinux.a')
    selected = selections(opt.select, opt.base)
    runs, evidence = reports(opt.run, selected)
    require(selected and set(selected) <= set(order), 'empty or nonmember selection')
    identities = {name: path.stat() for name, path in selected.items()}
    require(len({(st.st_dev, st.st_ino) for st in identities.values()}) == len(selected),
            'reused candidate file')
    config = local(ref, '.config').read_bytes()
    require(config == local(tree, '.config').read_bytes(), 'changed kernel config')
    symbols = set()
    if evidence:
        symbols = {line.split()[-1] for line in local(ref, 'System.map').read_text().splitlines() if line.strip()}
    records = []
    newest = local(tree, '.config').stat().st_mtime_ns
    for name in order:
        path = tree / name
        stat = path.stat()
        newest = max(newest, stat.st_mtime_ns, stat.st_ctime_ns)
        original = (ref / name).read_bytes()
        live = path.read_bytes()
        require(is_arm_object(original) and is_arm_object(live), f'expected AArch64 ET_REL for {name}')
        cmd, source, recipe_hash = recipe(ref, tree, name)
        language = Path(source).suffix if source else 'other'
        record = dict(output=name, language=language or 'other',
                      reference_sha256=digest(original), live_sha256=digest(live), recipe_sha256=recipe_hash,
                      identity=[stat.st_dev, stat.st_ino, stat.st_ctime_ns], origin='reference')
        if name in selected:
            candidate = selected[name]
            require(not candidate.samefile(path) and not candidate.samefile(ref / name)
                    and not path.samefile(ref / name) and candidate.read_bytes() == live,
                    f'replaced or aliased candidate for {name}')
            st = identities[name]
            record.update(origin='selected_only', candidate_identity=[st.st_dev, st.st_ino, st.st_ctime_ns])
            if name in evidence:
                run, row = evidence[name]
                check_row(ref, tree, name, row, cmd, source, original, live, symbols)
                record.update(origin='gpu', report_sha256=run, id=row['id'])
        else:
            require(original == live, f'unlisted replacement for {name}')
        records.append(record)
    return dict(config_sha256=digest(config), reference_archive_sha256=digest((ref / 'vmlinux.a').read_bytes()),
                runs=runs, members=records), newest


def coverage(inputs):
    records = inputs['members']
    groups = {}
    for lang in sorted({row['language'] for row in records} | {'all'}):
        rows = [r for r in records if lang == 'all' or lang == r['language']]
        counts = Counter(r['origin'] for r in rows)
        selected = counts['selected_only'] + counts['gpu']
        changed = sum(r['live_sha256'] != r['reference_sha256'] for r in rows)
        gpu_exact = sum(r['origin'] == 'gpu' and r['live_sha256'] == r['reference_sha256'] for r in rows)
        groups[lang] = dict(total=len(rows), reference=counts['reference'], selected=selected,
                            selected_only=counts['selected_only'], selected_exact=selected - changed,
                            gpu=counts['gpu'], gpu_exact=gpu_exact, changed=changed)
    single = (len(inputs['runs']) == 1 and inputs['runs'][0]['rows'] == len(records) == groups['all']['gpu'])
    return dict(scope='vmlinux.a', single_run_complete=single, counts=groups)


def link_inputs(opt, ref, tree):
    cmd, _, cmd_hash = recipe(ref, tree, 'vmlinux.o')
    args = shlex.split(cmd)
    require(args.count('--whole-archive') == 1 and args.count('--no-whole-archive') == 1
            and args.count('-o') == 1 and args[args.index('-o') + 1] == 'vmlinux.o'
            and args.count('vmlinux.a') + args.count('./vmlinux.a') == 1
            and args.index('--no-whole-archive') == args.index('--whole-archive') + 2
            and args[args.index('--whole-archive') + 1] in ('vmlinux.a', './vmlinux.a')
            and not any(a.startswith(('@', '-l')) or (a.endswith('.o') and a != 'vmlinux.o') for a in args),
            'expected vmlinux.a whole-archive link without indirect or extra objects')
    # Libraries outside --whole-archive are separate reference inputs. Their
    # members are eligible for extraction, not necessarily linked.
    extra = {}
    newest = 0
    for arg in args:
        name = str(Path(arg))
        if name.endswith('.a') and name != 'vmlinux.a':
            other = members(ref, name, opt.ar)
            require(other == members(tree, name, opt.ar), f'changed auxiliary archive {name}')
            newest = max(newest, (tree / name).stat().st_mtime_ns)
            for item in other:
                content = (ref / item).read_bytes()
                require(content == (tree / item).read_bytes(), f'changed auxiliary input {item}')
                stat = (tree / item).stat()
                newest = max(newest, stat.st_mtime_ns, stat.st_ctime_ns)
                extra[item] = digest(content)
    commands = {'vmlinux.o': cmd_hash}
    for name in ('vmlinux.unstripped', 'vmlinux', IMAGE):
        commands[name] = recipe(ref, tree, name)[2]
    return dict(link_commands=commands, auxiliary=extra), newest


def products(opt, tree, newest, before):
    result = {}
    for name in ('vmlinux.o', 'vmlinux.unstripped', 'vmlinux', IMAGE):
        path = local(tree, name)
        stamp = path.stat().st_mtime_ns
        require(stamp >= newest and (not before or stamp > before['time_ns']), f'stale {name}')
        data = path.read_bytes()
        if name == IMAGE:
            require(len(data) >= 64 and data[56:60] == b'ARM\x64', 'invalid arm64 Image')
        elif name == 'vmlinux.o':
            require(is_arm_object(data), 'invalid vmlinux.o')
        else:
            require(len(data) >= 64 and data[:7] == b'\x7fELF\x02\x01\x01'
                    and data[16:20] in (b'\x02\0\xb7\0', b'\x03\0\xb7\0'), f'invalid {name}')
        result[name] = digest(data)
        newest = stamp
    require(digest(opt.image.read_bytes()) == result[IMAGE], 'saved Image differs from Kbuild Image')
    if opt.build_log:
        log = opt.build_log.read_bytes()
        require(re.search(rb'^\s*LD\s+vmlinux\.o\s*$', log, re.M)
                and re.search(rb'^\s*LD\s+vmlinux\.unstripped\s*$', log, re.M)
                and re.search(rb'^\s*OBJCOPY\s+arch/arm64/boot/Image\s*$', log, re.M)
                and opt.build_log.stat().st_mtime_ns >= newest, 'missing or stale Kbuild link evidence')
        result['build_log'] = digest(log)
    boots = []
    for path in opt.boot_log:
        log = path.read_bytes()
        marker = re.escape(opt.marker.encode())
        require(path.stat().st_mtime_ns >= newest and log.count(b'Linux version ') == 1
                and re.search(rb'^(?:\[[^\n]*?\] )?' + marker + rb'(?:\[|\s|$)', log, re.M)
                and not re.search(rb'Kernel panic|Oops:|BUG:|WARNING:', log),
                'stale or unsuccessful boot log')
        if before:
            token = f"gpucc_audit={before['nonce']}.{result[IMAGE]}".encode()
            lines = [line.split(b'Kernel command line: ', 1)[1].split() for line in log.splitlines()
                     if b'Kernel command line: ' in line]
            require(len(lines) == 1 and [v for v in lines[0] if v.startswith(b'gpucc_audit=')] == [token],
                    'boot log lacks this run and Image token')
        boots.append(digest(log))
    require(len(set(boots)) == len(boots), 'duplicate boot log')
    return dict(sha256=result, boots=boots, fresh_link=bool(before), tagged_boot=bool(before and boots))


def audit(opt):
    ref, tree = opt.reference.resolve(strict=True), opt.tree.resolve(strict=True)
    require(ref != tree, 'use an independent reference tree')
    require(not opt.prepare or not (opt.image or opt.build_log or opt.boot_log),
            'prepare before collecting link evidence')
    require(not (opt.build_log or opt.boot_log or opt.before) or opt.image, 'supply --image')
    require(not opt.before or opt.build_log, 'supply --build-log for a fresh link')
    require(opt.marker.strip(), 'empty marker')
    inputs, newest = inventory(opt, ref, tree)
    if opt.image or opt.prepare:
        link, extra_time = link_inputs(opt, ref, tree)
        inputs.update(link)
        newest = max(newest, extra_time)
    result = dict(coverage=coverage(inputs), inputs=inputs, inputs_sha256=fingerprint(inputs),
                  archive_sha256=digest((tree / 'vmlinux.a').read_bytes()))
    before = None
    if opt.before:
        before = json.loads(opt.before.read_text())
        require(type(before['time_ns']) is int and 0 < before['time_ns'] <= time.time_ns()
                and re.fullmatch('[0-9a-f]{32}', before['nonce']), 'invalid pre-link snapshot')
        require(before['inputs_sha256'] == result['inputs_sha256'], 'inputs changed after preparation')
    if opt.image:
        newest = max(newest, (tree / 'vmlinux.a').stat().st_mtime_ns)
        result['link'] = products(opt, tree, newest, before)
    if opt.require_full:
        require(before and result['coverage']['single_run_complete'],
                'full archive requires a fresh link and one complete verified GPU run')
    if opt.prepare:
        snapshot = dict(inputs_sha256=result['inputs_sha256'], nonce=secrets.token_hex(16), time_ns=time.time_ns())
        with opt.prepare.open('x') as out:
            print(json.dumps(snapshot), file=out)
        result['nonce'] = snapshot['nonce']
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path, help='pristine Kbuild object directory')
    parser.add_argument('tree', type=Path, help='staged or linked Kbuild object directory')
    parser.add_argument('--ar', default='ar')
    parser.add_argument('--select', type=Path, action='append', default=[], help='candidate and target pairs')
    parser.add_argument('--base', type=Path, default=Path.cwd(), help='base for relative candidate paths')
    parser.add_argument('--run', nargs=2, action='append', default=[], metavar=('DIRECTORY', 'DRIVER_SHA256'))
    parser.add_argument('--members', type=Path, help='saved absolute ar t listing')
    parser.add_argument('--image', type=Path, help='copy of Image used for boot')
    parser.add_argument('--build-log', type=Path)
    parser.add_argument('--boot-log', type=Path, action='append', default=[])
    parser.add_argument('--marker', default='ARM64_INIT_OK')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--prepare', type=Path, help='write a pre-link snapshot')
    group.add_argument('--before', type=Path, help='verify against a pre-link snapshot')
    parser.add_argument('--require-full', action='store_true', help='require fresh single-run vmlinux.a coverage')
    parser.add_argument('--output', type=Path, help='create a private JSON record including all members')
    opt = parser.parse_args()
    try:
        result = audit(opt)
        inputs = result.pop('inputs')
        if opt.output:
            with opt.output.open('x') as out:
                print(json.dumps(dict(result, inputs=inputs)), file=out)
        if 'auxiliary' in inputs:
            result['auxiliary_members'] = len(inputs['auxiliary'])
        print(json.dumps(dict(result, runs=inputs['runs'])))
    except (OSError, ValueError, KeyError, IndexError, TypeError, subprocess.CalledProcessError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    main()
