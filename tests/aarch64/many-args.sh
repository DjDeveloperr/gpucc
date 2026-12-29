#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -Werror=int-conversion -c)
python3 - "$tmp" <<'PY'
import sys
from pathlib import Path
out = Path(sys.argv[1])
caller, callee, checks = [], [], []
for n in [25, 35, 64]:
    decl, args, terms = [], [], []
    for i in range(n):
        # Mix pointers and integers on both sides of the register boundary.
        pointer = i % 3 == 0 or i == n - 1
        decl.append(('long *' if pointer else 'long ') + f'x{i}')
        args.append(f'&v[{i}]' if pointer else f'{i + 1}L')
        terms.append(('*' if pointer else '') + f'x{i} * {i + 1}')
    signature = f'long sum{n}(' + ', '.join(decl) + ')'
    caller.append(signature + ';')
    callee.append(signature + ' { return ' + ' + '.join(terms) + '; }')
    expected = sum(i*i for i in range(1, n+1))
    checks.append(f'if (sum{n}(' + ', '.join(args) + f') != {expected}) return {n};')
caller += ['int main(void) { long v[64];', 'for (int i=0;i<64;i++) v[i]=i+1;', *checks, 'return 0; }']
(out/'caller.c').write_text('\n'.join(caller))
(out/'callee.c').write_text('\n'.join(callee))
(out/'overflow.c').write_text('long big(' + ','.join(f'long a{i}' for i in range(65)) + ') { return a64; }')
(out/'varargs.c').write_text('long big(long a,...); long call(void) { return big(' + ','.join(map(str, range(65))) + '); }')
PY
for unit in caller callee; do
    aarch64-linux-gnu-gcc -O2 -c "$tmp/$unit.c" -o "$tmp/$unit.ref.o"
done
for opt in -O0 -O2; do
    for unit in caller callee; do
        "${cc[@]}" "$opt" "$tmp/$unit.c" -o "$tmp/$unit.o"
    done
    for pair in 'caller callee.ref' 'caller.ref callee' 'caller callee'; do
        read -r a b <<<"$pair"
        aarch64-linux-gnu-gcc -static "$tmp/$a.o" "$tmp/$b.o" -o "$tmp/check"
        timeout 10 qemu-aarch64-static "$tmp/check"
    done
done
for unit in overflow varargs; do
    if "${cc[@]}" -O2 "$tmp/$unit.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
    grep -E '(parameter|argument) capacity exceeded' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
