#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Force two conditional branches across more than 1 MiB of code.
python3 - >"$tmp/large.c" <<'PY'
print('void large(volatile unsigned long *p, int n) {')
print('if (n > 0) do {')
for i in range(8200):
    print('    *p += 1;')
print('} while (--n != 0);')
print('}')
PY
cat >"$tmp/check.c" <<'SRC'
extern void large(volatile unsigned long *, int);
int main(void) {
    unsigned long x=5;
    large(&x,0);
    if (x!=5) return 1;
    large(&x,1);
    if (x!=8205) return 2;
    large(&x,2);
    return x!=24605;
}
SRC
"${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mstrict-align \
    -c "$tmp/large.c" -o "$tmp/large.o"
aarch64-linux-gnu-objcopy -O binary -j .text "$tmp/large.o" "$tmp/code"
python3 - "$tmp/code" <<'PY'
import struct, sys
from pathlib import Path
code = Path(sys.argv[1]).read_bytes()
assert len(code) > 1 << 20, len(code)
directions = set()
for i in range(0, len(code)-4, 4):
    test, jump = struct.unpack_from('<II', code, i)
    if test & 0xfffffff0 != 0x54000040 or jump >> 26 != 5:
        continue
    delta = ((jump & 0x3ffffff) ^ (1 << 25)) - (1 << 25)
    assert 0 <= i + 4 + 4*delta < len(code)
    if not -(1 << 18) <= delta+1 < (1 << 18):
        directions.add(delta > 0)
assert directions == {False, True}, directions
PY
aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/large.o" -o "$tmp/test"
timeout 15 qemu-aarch64-static "$tmp/test"
