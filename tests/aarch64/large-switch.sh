#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -Werror=return-type -c)
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys
d = Path(sys.argv[1])
with (d/'many.c').open('w') as out:
    print('unsigned lookup(unsigned i) { switch (i) {', file=out)
    for i in range(1536):
        print(f'case {i}: return {i * 73 + 11};', file=out)
    print('default: return 0; } }', file=out)
    print('int select_value(int i) { int v; switch (i) {', file=out)
    for i in range(1536):
        print(f'case {i}: v = {i * 37}; break;', file=out)
    print('default: v = -1; break; } return v; }', file=out)
    print('int range(int n) { switch(n) { case -200 ... 700: return 1; default: return 0; } }', file=out)
    print('int wide(unsigned long n) { switch(n) { case 5 ... 0x8000000000000001UL: return 1; default: return 0; } }', file=out)
    print('int top(unsigned n) { switch(n) { case -3 ... -1: return 1; default: return 0; } }', file=out)
    print('int huge(int n) { switch(n) { case -2000000 ... 2000000: return 1; default: return 0; } }', file=out)
with (d/'cases.c').open('w') as out:
    print('int exhausted(int i) { switch(i) {', file=out)
    for i in range(1537):
        print(f'case {i}:', file=out)
    print('return 1; default: return 2; } }', file=out)
with (d/'returns.c').open('w') as out:
    print('int exhausted(int i) {', file=out)
    for i in range(1537):
        print(f'if (i == {i}) return {i};', file=out)
    print('return -1; }', file=out)
PY
cat >"$tmp/check.c" <<'SRC'
extern unsigned lookup(unsigned);
extern int select_value(int);
extern int range(int);
extern int wide(unsigned long);
extern int top(unsigned);
extern int huge(int);
int main(void) {
    unsigned long values[] = {0, 4, 5, 6, 0x7fffffffffffffffUL,
        0x8000000000000000UL, 0x8000000000000001UL, 0x8000000000000002UL, -1UL};
    for (unsigned i=0; i<sizeof(values)/sizeof(*values); ++i)
        if (wide(values[i]) != (values[i]>=5 && values[i]<=0x8000000000000001UL)) return 3;
    if (top(-4) || !top(-3) || !top(-2) || !top(-1) || top(0)) return 4;
    if (huge(-2000001) || !huge(-2000000) || !huge(2000000) || huge(2000001)) return 5;
    for (int i = -250; i < 1600; ++i) {
        if (lookup(i) != ((unsigned)i < 1536 ? 73*i + 11 : 0)) return 1;
        if (select_value(i) != ((unsigned)i < 1536 ? i * 37 : -1)) return 6;
        if (range(i) != (i >= -200 && i <= 700)) return 2;
    }
}
SRC
"${target[@]}" "$tmp/many.c" -o "$tmp/many.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/many.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
for name in cases returns; do
    if "${target[@]}" "$tmp/$name.c" -o "$tmp/bad.o" 2>"$tmp/log"; then exit 1; fi
    grep -F 'control flow capacity exceeded' "$tmp/log"
    test ! -e "$tmp/bad.o"
done
