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
    integer-fold.cpp -o "$tmp/emit"
cd "$tmp"
for mode in gnu llvm; do
    : >actual.s
    : >cases.h
    i=0
    while read -r expr; do
        echo "$mode $expr"
        i=$((i+1))
        echo "extern unsigned short table[37]; enum { shift=3 }; long f$i(void){return $expr;}" |
            ./emit "$mode" constant >>actual.s
        echo "extern long f$i(void); assert(f$i()==(long)($expr));" >>cases.h
    done <<'CASES'
sizeof(table)/sizeof(table[0])-5u
((sizeof table)/(sizeof *table)) % 10
sizeof(long[13]) / (unsigned short)(2+6)
-(int)(sizeof(table) / sizeof(short)) + (signed char)255
~(unsigned short)65536 + (unsigned char)257
1u + 4u * (int)(-19 / 4) + 8
-19 % (signed char)4
19 % -4
-21L / -4
(unsigned)-1 / -2
-2 / (unsigned)3
(unsigned long)(int)-2 / 3
(unsigned short)65535 * (signed char)-2
(unsigned)0xffffffff + 1
0xffffffffffffffffL / 3
037777777777 / 2
((unsigned long)1 << 63) >> (8-7)
((unsigned char)128 << shift) + (-(short)33 >> 2)
(_Bool)(1UL << 40) + !~0u
(1L > (unsigned)0xffffffff) | ((-1 < 3u) ^ (1 == 1))
((0xff & 8) != 0) && (17U/4)
0 || (3*4 - 12)
9 * (1 && 2) + (0 || 3)
sizeof(int[sizeof(table)/sizeof(*table)]) / sizeof(int)
0 && (1/0)
1 || (1/0)
(long)(-9223372036854775807L-1) / 1
2147483648 / (unsigned)4
CASES
    for expr in '1 / 0' '1u % (unsigned char)256' '(-2147483647-1) / -1' \
                '(-2147483647-1) % -1' '(-9223372036854775807L-1) / -1L' \
                '(-9223372036854775807L-1) % -1L'; do
        echo "$mode decline $expr"
        echo "long bad(void) { return $expr; }" | ./emit "$mode" divide
    done
    for expr in '2147483647+1' '(-2147483647-1)-1' '-(-2147483647-1)' \
                '65536 * 65536' '9223372036854775807L+1' '(-9223372036854775807L-1)-1' \
                '-(-9223372036854775807L-1)' '(-9223372036854775807L-1)*-1' \
                '1 << 31' '-1 << 0' '1u << -1' '1ul >> 64' '1L << 63'; do
        echo "$mode decline $expr"
        echo "long bad(void) { return $expr; }" | ./emit "$mode" unsafe
    done
    emit() { echo "$2" | ./emit "$mode" "$1" >>actual.s; }
    emit mixed 'extern short a[37]; long mixed(long x) {
        return (sizeof(a)/sizeof(*a)-5) * x + (int)(sizeof(a)/sizeof(*a)) - 8/(2+2); }'
    emit mixed 'long bound(unsigned n) { return n < sizeof(int[23])/sizeof(int); }'
    emit mixed 'long uneval(int *p) { return *p + sizeof((*p)++)/sizeof(int); }'
    emit runtime 'long side(int *p) { return ((*p)++, 81) / (int)sizeof(long); }'
    emit volatile 'long reads(volatile unsigned *p) { return (*p + *p) / sizeof(short); }'
    emit call 'extern int bump(int *); long invoke(int *p) { return (bump(p), 55)/sizeof(long); }'
    emit runtime 'long variable(unsigned n) { int a[n]; ++n; return sizeof((a))/sizeof(a[0]); }'
    emit runtime 'long dynamic(unsigned n) { long len=sizeof(short[n++])/sizeof(short); return n+len; }'
    cat >check.c <<'SRC'
#include <assert.h>
extern unsigned short table[37];
enum { shift=3 };
extern long mixed(long), bound(unsigned), uneval(int *), side(int *), reads(volatile unsigned *),
            invoke(int *), variable(unsigned), dynamic(unsigned);
int bump(int *p) { return ++*p; }
int main(void) {
#include "cases.h"
    for (unsigned n=1;n<=100;++n) {
        int i=n;
        assert(uneval(&i)==n+1 && i==n);
        assert(side(&i)==10 && i==n+1);
        assert(invoke(&i)==6 && i==n+2);
        assert(reads(&n)==n);
        assert(mixed(n)==32*n+35 && bound(n)==(n<23));
        assert(variable(n)==n && dynamic(n)==2*n+1);
    }
}
SRC
    aarch64-linux-gnu-gcc -O2 -static check.c actual.s -o check
    timeout 10 qemu-aarch64-static ./check
    echo "$mode integer folding passed"
done
