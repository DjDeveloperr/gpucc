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
    large-zero.cpp -o "$tmp/emit"
cd "$tmp"
decl='extern void *memset(void *, int, unsigned long);'
probe='int f(void) { char v[257]={0}; return v[5]; }'
for mode in free disabled no-fill kernel coff llvm unopt; do
    echo "$decl $probe" | ./emit "$mode" 0 >/dev/null
done
for proto in '' 'extern int memset;' \
    'extern void *memset(void *,int,...);' \
    'extern void *memset(void *,int,unsigned);' \
    'extern void *memset(void *,long,unsigned long);' \
    'static void *memset(void *,int,unsigned long);' \
    'extern void *memset(void *,int,unsigned long) __attribute__((weak));' \
    'extern void *memset(void *,int,unsigned long) __attribute__((noreturn));' \
    'extern void *memset(void *,int,unsigned long) __asm__("alternate");'; do
    echo "$proto $probe" | ./emit opt 0 >/dev/null
done
echo 'void *memset(void *p,int c,unsigned long n) { char v[257]={0}; return p; }' | ./emit opt 0 >/dev/null
echo "$decl ${probe/257/256}" | ./emit opt 0 >/dev/null
echo "$decl ${probe/char/volatile char}" | ./emit pac 0 >/dev/null
echo "$decl int f(void) { char v[257]; return v[5]; }" | ./emit auto 0 >/dev/null
for src in \
    'typedef volatile char V; int f(void) { V v[257]={0}; return v[5]; }' \
    'volatile typedef char V; int f(void) { V v[257]={0}; return v[5]; }' \
    'struct S { volatile char a[257]; }; int f(void) { struct S x={0}; return x.a[5]; }' \
    'typedef volatile char C; typedef C V; struct S { V a[257]; }; int f(void) { struct S x={0}; return x.a[5]; }' \
    'int f(void) { char *volatile x[33]={0}; return x[1]!=0; }' \
    'int f(void) { _Atomic int v[70]={0}; return v[5]; }' \
    'struct S { _Atomic int i; char a[257]; }; int f(void) { struct S x={0}; return x.a[5]; }'; do
    echo "$decl $src" | ./emit opt 0 >/dev/null
done
echo "$decl $probe" | ./emit no-copy 257 >/dev/null
echo "$decl $probe" | ./emit pac 257 >pac.s
./emit opt 16400 >large.s <<SRC
$decl
typedef unsigned char octet;
typedef octet unit;
struct packet { unit bytes[16384]; unsigned long used; _Bool valid; };
extern long consume(struct packet *,long,long,long);
long large(long a,long b,long c) {
    struct packet p={.valid=1};
    return consume(&p,a,b,c);
}
SRC
# An odd number of expression pushes leaves x15 eight bytes above SP.
./emit strict 257 >odd.s <<SRC
$decl
extern long verify(char *,long);
long odd(long a,long b) {
    return a + ({ char v[257]={[256]=17}; verify(v,b); });
}
SRC
# Both the incoming FP argument and the indirect result address in x8
# must survive the new call.
./emit opt 320 >result.s <<SRC
$decl
struct item { long key; unsigned char bytes[300]; double weight; };
struct item make(long k,double w) {
    struct item x={.key=k,.weight=w};
    return x;
}
SRC
aarch64-linux-gnu-as large.s odd.s pac.s result.s -o test.o
# Interpose only on the tested object's calls. Poison caller-saved registers,
# including the shadow stack cursor, after checking SP and the argument values.
aarch64-linux-gnu-objcopy --redefine-sym memset=checked_fill test.o wrapped.o
cat >wrap.S <<'ASM'
.text
.global checked_fill
checked_fill:
    mov x9, sp
    tst x9, #15
    b.ne 2f
    cbnz w1, 2f
    adrp x9, expected
    ldr x9, [x9, :lo12:expected]
    cmp x9, x2
    b.ne 2f
    adrp x9, destination
    str x0, [x9, :lo12:destination]
1:  subs x2, x2, #1
    strb wzr, [x0, x2]
    b.ne 1b
    .irp r,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17
    mov x\r, #-1
    .endr
    movi v0.16b, #0
    ret
2:  brk #0
ASM
cat >check.c <<'SRC'
#include <assert.h>
struct packet { unsigned char bytes[16384]; unsigned long used; _Bool valid; };
extern long large(long,long,long), odd(long,long);
extern int f(void);
struct item { long key; unsigned char bytes[300]; double weight; };
extern struct item make(long,double);
unsigned long expected;
void *destination;
long consume(struct packet *p,long a,long b,long c) {
    assert(p==destination && p->valid && !p->used);
    for (unsigned i=0;i<sizeof(p->bytes);++i) assert(!p->bytes[i]);
    assert(a==(1L<<43) && b==-8 && c==91);
    return 123;
}
long verify(char *p,long b) {
    assert(p==destination && p[256]==17);
    for (unsigned i=0;i<256;++i) assert(!p[i]);
    return b;
}
int main(void) {
    expected=sizeof(struct packet);
    assert(large(1L<<43,-8,91)==123);
    expected=257;
    assert(odd(1L<<41,-5)==(1L<<41)-5);
    assert(f()==0);
    expected=sizeof(struct item);
    struct item x=make(1L<<48,-9.25);
    assert(x.key==(1L<<48) && x.weight==-9.25);
    for (unsigned i=0;i<sizeof(x.bytes);++i) assert(!x.bytes[i]);
}
SRC
aarch64-linux-gnu-gcc -O2 -static check.c wrap.S wrapped.o -o check
timeout 10 qemu-aarch64-static ./check
