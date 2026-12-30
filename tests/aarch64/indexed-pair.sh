#!/bin/bash
# Compare guarded lookups with GCC and execute device-emitted code on QEMU.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    indexed-pair.cpp -o "$tmp/emit"
cd "$tmp"
compare() {
    cat > sample.c <<SRC
struct row { unsigned long key; $3 value; };
static const struct row entries[$2] = {{0x123456789ul, 205}, {7, $4}};
_Bool $1(unsigned i, unsigned long *key, unsigned long *value) {
    if (i >= $2u || !key || !value) return 0;
    *key = entries[i].key;
    *value = entries[i].value;
    return 1;
}
SRC
    ./emit 1 <sample.c > code.s
    aarch64-linux-gnu-as code.s -o "$1.o"
    aarch64-linux-gnu-gcc -O3 -fPIC -ffunction-sections -fdata-sections -c sample.c -o ref.o
    for obj in "$1" ref; do
        aarch64-linux-gnu-objcopy -j ".text.$1" -O binary "$obj.o" "$obj.bin"
        aarch64-linux-gnu-objdump -dr -j ".text.$1" "$obj.o" | sed -n '/R_AARCH64/p' > "$obj.rel"
        aarch64-linux-gnu-objcopy -j .rodata.entries -O binary "$obj.o" "$obj.data"
    done
    test -s ref.bin && test -s ref.data
    cmp "$1.bin" ref.bin
    cmp "$1.rel" ref.rel
    cmp "$1.data" ref.data
}
compare byte 3 'unsigned char' 255
compare word 32 unsigned 4294967295u
compare wide 33 'unsigned long' 0xabcdef1234567890ul
compare half 73 'unsigned short' 65535
for change in 's/>=/>/' 's/!key/!value/' 's/!value/value/' 's/73u/74u/' \
              's/unsigned i/volatile unsigned i/' 's/static const/static/' \
              's/\*key,/\*volatile key,/' 's/return 1/return 0/' \
              's/entries\[i\].value/entries[0].value/' 's/\*value =/\*key =/' \
              's/unsigned short/short/;s/65535/100/'; do
    sed "$change" sample.c | ./emit 0
done
cat >check.c <<'SRC'
#include <assert.h>
typedef unsigned long word_t;
typedef _Bool lookup(unsigned, word_t *, word_t *);
extern lookup byte, half, word, wide;
static void check(lookup *f, unsigned limit, word_t last) {
    word_t x=8, y=9;
    assert(!f(0,0,&y) && !f(1,&x,0) && !f(0,0,0));
    assert(!f(limit,&x,&y) && !f(~0u,&x,&y) && x==8 && y==9);
    assert(f(0,&x,&y) && x==0x123456789ul && y==205);
    assert(f(1,&x,&y) && x==7 && y==last);
    assert(f(1,&x,&x) && x==last);
    assert(f(limit-1,&x,&y) && !x && !y);
}
int main(void) {
    check(byte,3,255);
    check(half,73,65535);
    check(word,32,4294967295u);
    check(wide,33,0xabcdef1234567890ul);
}
SRC
aarch64-linux-gnu-gcc -O2 -static check.c byte.o half.o word.o wide.o -o check
timeout 10 qemu-aarch64-static ./check
