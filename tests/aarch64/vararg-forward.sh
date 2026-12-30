#!/bin/bash
# Verify the call site, relocation, and GNU frame record on CPU.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    call-sequence.cpp -o "$tmp/emit"
cd "$tmp"
compare() {
    cat > sample.c
    ./emit vararg unwind <sample.c > code.s
    aarch64-linux-gnu-as code.s -o "$1.o"
    aarch64-linux-gnu-gcc -O3 -fPIC -ffunction-sections -c sample.c -o ref.o
    for obj in "$1" ref; do
        aarch64-linux-gnu-objcopy -O binary -j ".text.$1" "$obj.o" "$obj.bin"
        aarch64-linux-gnu-objdump -dr -j ".text.$1" "$obj.o" | sed -n '/R_AARCH64/p' > "$obj.rel"
    done
    aarch64-linux-gnu-objcopy -O binary -j .eh_frame ref.o frame
    cmp "$1.bin" ref.bin
    cmp "$1.rel" ref.rel
    cmp unwind frame
}
compare push <<'SRC'
extern long record(long,...);
static inline long append(void *p,int code,int n,void *q) { return record(7,p,code,n,q); }
int push(void *p,int n) { return append(p,133,n,(void *)0); }
SRC
compare update <<'SRC'
extern long record(long,...);
static inline long send(int p,int code,int n,int q,int pad) { return record(331,p,code,n,q,pad); }
int update(int p,int n,int q) { return send(p,125,n,q,65535); }
SRC
compare publish <<'SRC'
typedef int number;
extern long record(long,...);
static inline long forward(void *p,int a,int b,void *q,void *r,int c) {
    return record(116,p,a,b,q,r,c);
}
int publish(void *p,number n,void *q) {
    return forward(p,41,n,q,(void *)0,0xffffffffu);
}
SRC
for change in 's/inline/inline __attribute__((noinline))/' 's/static inline/inline/' \
              's/typedef int/typedef volatile int/' 's/number n/volatile number n/' \
              's/p,a,b,q/p,b,a,q/' 's/p,a,b,q/p,b,b,q/' 's/p,a,b,q/p,a,(long)b,q/' \
              's/q,(void \*)0/p,(void *)0/' \
              's/116/65536/' 's/41/123456/' 's/record(long/record(int/' \
              's/extern long/extern int/' 's/return forward/return 1+forward/'; do
    sed "$change" sample.c | ./emit reject-vararg unused
done
cat > check.c <<'SRC'
#include <assert.h>
#include <stdarg.h>
extern int push(void *,int), update(int,int,int), publish(void *,int,void *);
static int a,b;
long record(long tag,...) {
    va_list ap;
    va_start(ap,tag);
    if (tag==331) {
        assert(va_arg(ap,int)==-5);
        assert(va_arg(ap,int)==125);
        assert(va_arg(ap,int)==0x12345678);
        assert(va_arg(ap,int)==-11);
        assert(va_arg(ap,int)==65535);
    } else {
        assert(tag==7 || tag==116);
        assert(va_arg(ap,void *)==&a);
        assert(va_arg(ap,int)==(tag==7 ? 133 : 41));
        assert(va_arg(ap,int)==-99);
        if (tag==116) assert(va_arg(ap,void *)==&b);
        assert(!va_arg(ap,void *));
        if (tag==116) assert(va_arg(ap,int)==-1);
    }
    va_end(ap);
    return 0x12345678ffffffefL;
}
int main(void) {
    assert(push(&a,-99)==-17);
    assert(update(-5,0x12345678,-11)==-17);
    assert(publish(&a,-99,&b)==-17);
}
SRC
aarch64-linux-gnu-gcc -O2 -static check.c push.o update.o publish.o -o check
timeout 10 qemu-aarch64-static ./check
