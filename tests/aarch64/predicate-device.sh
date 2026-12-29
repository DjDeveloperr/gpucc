#!/bin/bash
# Source-to-object test. A shared two-input helper should disappear once
# the two independent predicates have been specialized.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/test.c" <<'SRC'
enum action { READ=1, WRITE=2, EXEC=4, APPEND=8 };
#define ROW(n,bits) (((id)==(n)) & (((bits)&(mode))!=0))
static inline _Bool permitted(unsigned id, unsigned mode) {
    return 0 | ROW(1,READ) | ROW(2,READ|EXEC) | ROW(3,READ|APPEND) |
        ROW(4,READ|EXEC|WRITE) | ROW(5,WRITE) | ROW(6,EXEC) | ROW(7,WRITE);
}
_Bool can_read(unsigned id) { return permitted(id,READ); }
_Bool can_write(unsigned id) { return permitted(id,WRITE); }
SRC
cat >"$tmp/check.c" <<'SRC'
extern _Bool can_read(unsigned), can_write(unsigned);
int main(void) {
    for (unsigned i=0;i<256;++i) {
        if (can_read(i)!=(i>=1 && i<=4)) return 1;
        if (can_write(i)!=(i==4 || i==5 || i==7)) return 2;
    }
    return can_read(~0u) || can_write(~0u);
}
SRC
"${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O3 -fPIC -ffunction-sections \
    -c "$tmp/test.c" -o "$tmp/test.o"
aarch64-linux-gnu-nm -P "$tmp/test.o" >"$tmp/names"
if grep -Eq '^permitted[[:space:]]' "$tmp/names"; then exit 1; fi
aarch64-linux-gnu-objdump -d "$tmp/test.o" >"$tmp/asm"
grep -Eq 'cset[[:space:]]+w0, ls' "$tmp/asm"
grep -Eq 'asr[[:space:]]+x0, x1, x0' "$tmp/asm"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/test.o" -o "$tmp/check"
qemu-aarch64-static "$tmp/check"
