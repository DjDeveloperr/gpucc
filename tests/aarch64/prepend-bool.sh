#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    prepend-bool.cpp -o "$tmp/emit"
cd "$tmp"
compare() {
    cat > "$1.c"
    ./emit 1 < "$1.c" > "$1.s"
    aarch64-linux-gnu-as "$1.s" -o "$1.o"
    aarch64-linux-gnu-gcc -O3 -fPIC -ffunction-sections -c "$1.c" -o ref.o
    for obj in "$1" ref; do
        aarch64-linux-gnu-objcopy -j ".text.$1" -O binary "$obj.o" "$obj.bin"
        aarch64-linux-gnu-objdump -dr -j ".text.$1" "$obj.o" | sed -n '/R_AARCH64/p' > "$obj.rel"
    done
    test -s ref.bin
    cmp "$1.bin" ref.bin
    cmp "$1.rel" ref.rel
}
compare one <<'SRC'
extern int choose(_Bool, long);
int one(long a) { return choose(0,a); }
SRC
compare two <<'SRC'
extern long combine(_Bool, long, long);
long two(long a, long b) { return combine(19,a,b); }
SRC
compare three <<'SRC'
typedef unsigned char octet;
typedef octet unit;
typedef unsigned long word;
extern _Bool write_at(_Bool, unit *, word, word *);
_Bool three(unit *p, word n, word *q) { return write_at(1,p,n,q); }
SRC
compare four <<'SRC'
extern void save(_Bool, long, long, long, long);
void four(long a,long b,long c,long d) { save(0,a,b,c,d); }
SRC
compare five <<'SRC'
extern _Bool verify(_Bool,long,long,long,long,long);
_Bool five(long a,long b,long c,long d,long e) { return verify(0,a,b,c,d,e); }
SRC
for src in \
    'extern _Bool g(_Bool,long); _Bool f(volatile long x){return g(1,x);}' \
    'typedef volatile long V; extern _Bool g(_Bool,long); _Bool f(V x){return g(1,x);}' \
    'typedef long *volatile V; extern _Bool g(_Bool,long *); _Bool f(V x){return g(1,x);}' \
    'extern _Bool g(_Bool,long); _Bool f(long x){long y=x; return g(1,y);}' \
    'extern _Bool g(_Bool,long); _Bool f(long x){return !g(1,x);}' \
    'extern _Bool g(_Bool,long); _Bool f(long x){return g(x,x);}' \
    'extern _Bool g(_Bool,long); _Bool f(long x){return g(0,x+1);}' \
    'extern _Bool g(_Bool,long,long); _Bool f(long x,long y){return g(1,y,x);}' \
    'extern _Bool g(_Bool,long,long); _Bool f(long x,long y){return g(1,x,x);}' \
    'extern _Bool g(_Bool,long,...); _Bool f(long x){return g(1,x);}' \
    'extern _Bool g(_Bool,int); _Bool f(int x){return g(1,x);}' \
    'extern _Bool g(_Bool,long,long,long,long,long,long); _Bool f(long a,long b,long c,long d,long e,long h){return g(1,a,b,c,d,e,h);}' \
    'extern int g(_Bool,long); _Bool f(long x){return g(1,x);}' \
    'extern _Bool g(_Bool,long); _Bool f(long x){if(x)return g(1,x);return 0;}'; do
    echo "$src" | ./emit 0
done
cat > check.c <<'SRC'
#include <assert.h>
extern int one(long);
extern long two(long,long);
extern _Bool three(unsigned char *,unsigned long,unsigned long *);
extern void four(long,long,long,long);
extern _Bool five(long,long,long,long,long);
static int calls;
int choose(_Bool flag,long a) { ++calls; assert(!flag && a==-7); return -3; }
long combine(_Bool flag,long a,long b) { ++calls; assert(flag); return a-b; }
_Bool write_at(_Bool flag,unsigned char *p,unsigned long n,unsigned long *q) {
    ++calls; assert(flag && *p==6); *q=n; return n!=0;
}
void save(_Bool flag,long a,long b,long c,long d) {
    ++calls; assert(!flag && a==1 && b==2 && c==3 && d==4);
}
_Bool verify(_Bool flag,long a,long b,long c,long d,long e) {
    ++calls; return !flag && a==1 && b==2 && c==3 && d==4 && e==5;
}
int main(void) {
    unsigned char x=6;
    unsigned long y=0;
    assert(one(-7)==-3 && two(1L<<42,3)==(1L<<42)-3);
    assert(three(&x,1UL<<48,&y) && y==1UL<<48);
    assert(!three(&x,0,&y) && !y);
    four(1,2,3,4);
    assert(five(1,2,3,4,5) && calls==6);
}
SRC
aarch64-linux-gnu-gcc -O2 -static check.c {one,two,three,four,five}.o -o check
timeout 10 qemu-aarch64-static ./check
