#!/bin/bash
set -euo pipefail
ulimit -c 0
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    call-stack.cpp -o "$tmp/emit"
cd "$tmp"
decl='extern long witness(long, long);'
echo "$decl long even(long x,long y) {return witness(y,0)+x;}" | ./emit opt >a.s
echo "$decl long odd(long x,long y) {return x+witness(y,8);}" | ./emit strict >>a.s
echo "$decl long pair(long x,long y,long z) {return x+(y+witness(z,0));}" | ./emit pac >>a.s
./emit opt >>a.s <<'SRC'
extern long stacked(long,long,long,long,long,long,long,long,long);
long extra(long x) { return x+stacked(1,2,3,4,5,6,7,8,9); }
SRC
# The saved cursor is 16 or 24 bytes above the aligned slot. A ninth
# argument occupies an additional 16-byte block below the slot.
cat >callee.s <<'ASM'
.text
.global stacked
stacked:
    ldr x9,[sp]
    cmp x9,#9
    b.ne .Lbad
    add x9,sp,#16
    mov x1,#8
    b .Lcheck
.global witness
witness:
    mov x9,sp
.Lcheck:
    mov x10,sp
    tst x10,#15
    b.ne .Lbad
    cmp x10,x15
    b.ne .Lbad
    ldr x10,[x9]
    add x9,x9,#16
    add x9,x9,x1
    cmp x10,x9
    b.ne .Lbad
    mov x15,#-1
    mov x11,#-1
    add x0,x0,#13
    ret
.Lbad:
    brk #0
ASM
cat >check.c <<'SRC'
#include <assert.h>
extern long even(long,long), odd(long,long), pair(long,long,long), extra(long);
int main(void) {
    for (long x=-100; x<100; ++x) {
        long y=(1L<<38)+x*7,z=41-x;
        assert(even(x,y)==x+y+13 && odd(x,y)==x+y+13);
        assert(pair(x,y,z)==x+y+z+13 && extra(x)==x+14);
    }
}
SRC
aarch64-linux-gnu-gcc -O2 -static check.c a.s callee.s -o check
timeout 10 qemu-aarch64-static ./check
