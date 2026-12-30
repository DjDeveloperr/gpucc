#!/bin/bash
# Host-only lowering, independent assembler check and AArch64 execution.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src \
    zero-branch.cpp -o "$tmp/lower"
"$tmp/lower" >"$tmp/actual.s"
cat >"$tmp/expected.s" <<'ASM'
.macro guard reg
    mov x8,x1
    cbnz \reg,1f
    b 2f
1:  mov x8,#7
2:  mov x0,x8
    ret
.endm
guard x8
guard w8
    cbz w1,1f
    mov x8,#7
    mov x0,x8
    ret
1:  mov x8,#3
    mov x0,x8
    ret
    mov x8,x1
1:  subs x8,x8,#1
    cbnz x8,1b
    mov x0,x8
    ret
ASM
for name in actual expected; do
    aarch64-linux-gnu-as "$tmp/$name.s" -o "$tmp/$name.o"
    aarch64-linux-gnu-objcopy -O binary -j .text "$tmp/$name.o" "$tmp/$name.bin"
done
cmp "$tmp/expected.bin" "$tmp/actual.bin"

cat >"$tmp/check.c" <<'SRC'
#include <assert.h>
#include <stdint.h>
extern uint64_t guard64(int, uint64_t);
extern uint32_t guard32(int, uint64_t);
extern uint32_t equal32(int, uint64_t);
extern uint64_t countdown(int, uint64_t);
int main(void) {
    uint64_t values[] = {0, 1, UINT32_MAX, 1ull<<32, 1ull<<63, UINT64_MAX};
    for (unsigned i=0; i<sizeof values/sizeof *values; ++i) {
        uint64_t x=values[i];
        assert(guard64(0,x)==(x ? 7 : 0));
        assert(guard32(0,x)==((uint32_t)x ? 7 : 0));
        assert(equal32(0,x)==((uint32_t)x ? 7 : 3));
    }
    assert(countdown(0,100)==0);
}
SRC
aarch64-linux-gnu-gcc -O2 -static "$tmp/actual.o" "$tmp/check.c" -o "$tmp/check"
timeout 10 qemu-aarch64-static "$tmp/check"
