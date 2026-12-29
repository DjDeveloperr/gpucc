#!/bin/bash
# Exercise the same C expressions on both ELF targets.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc=("${GPUCC:-./build/gpucc}" -O2 -fno-PIE -c)
link=(gcc -no-pie)
run=()
if [[ ${1:-} == aarch64 ]]; then
    cc+=(--target=aarch64-linux-gnu)
    link=(aarch64-linux-gnu-gcc -static)
    run=(qemu-aarch64-static)
fi

python3 - "$tmp" <<'PY'
import sys
from pathlib import Path
out = Path(sys.argv[1])

# Cross the 24- and 62-operator boundaries without changing signedness.
# The local also shadows an enum visible to the declaration evaluator.
checks = []
for n in (23, 24, 25, 61, 62, 63):
    prefix = '~' * n
    checks.append(f'if ({prefix}value <= 0) return {n};')
    checks.append(f'if ({prefix}shadow <= 0) return {n+80};')

# An untaken chain must reach the last operand.
chain = '0 ? 2 : ' * 256 + '7'
# The prefix order matters when the iterative operator stack fills.
size = '~' * 64 + '! ~0u + 3'
nested = 'x'
for i in range(20):
    nested = f'{i+1} - ({nested})'
(out/'valid.c').write_text(f'''
enum {{ shadow = 0 }};
char tail[{chain}];
char order[{size}];
int difference(int x) {{ return {nested}; }}
int main(void) {{
    unsigned value = 1;
    unsigned shadow = 1;
    {" ".join(checks)}
    if (sizeof(tail) != 7 || sizeof(order) != 3) return 1;
    return difference(4) != 14;
}}
''')

# These paths must report exhaustion instead of using a placeholder.
(out/'unary.c').write_text('int f(int x) { return ' + '~' * 160 + 'x; }')
names = [f'x{i}' for i in range(160)]
(out/'assignment.c').write_text('int f(int x) { int ' + ','.join(names) +
                                '; return ' + '='.join(names) + '=x; }')
(out/'casts.c').write_text('char table[' + '(int)' * 96 + '7];')
(out/'constant.c').write_text('char table[' + '1 ? ' * 48 + '7' + ' : 2' * 48 + '];')
PY

"${cc[@]}" "$tmp/valid.c" -o "$tmp/valid.o"
"${link[@]}" "$tmp/valid.o" -o "$tmp/check"
timeout 10 "${run[@]}" "$tmp/check"
for unit in unary assignment casts constant; do
    if "${cc[@]}" "$tmp/$unit.c" -o "$tmp/$unit.o" 2>"$tmp/err"; then
        echo "accepted excessive nesting in $unit" >&2
        exit 1
    fi
    cat "$tmp/err" >&2
    if grep -qiE 'cuda (error|failure)|launch failure|illegal memory access' "$tmp/err"; then exit 1; fi
    grep -qF 'expression nesting capacity exceeded' "$tmp/err"
    test ! -e "$tmp/$unit.o"
done
