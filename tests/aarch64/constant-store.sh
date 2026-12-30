#!/bin/bash
# Host replay of GNU leaf selection, section splitting and AArch64 execution.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    constant-store.cpp -o "$tmp/emit"
cd "$tmp"
compare() {
    cat > "$1.c"
    ./emit 1 < "$1.c" > "$1.s"
    aarch64-linux-gnu-as "$1.s" -o "$1.o"
    aarch64-linux-gnu-gcc -O3 -fPIC -ffunction-sections -fdata-sections -c "$1.c" -o ref.o
    for obj in "$1" ref; do
        aarch64-linux-gnu-objcopy -j ".text.$1" -O binary "$obj.o" "$obj.bin"
        aarch64-linux-gnu-objdump -dr -j ".text.$1" "$obj.o" | sed -n '/R_AARCH64/p' > "$obj.rel"
    done
    test -s ref.bin
    cmp "$1.bin" ref.bin
    cmp "$1.rel" ref.rel
    for target in "${@:2}"; do
        for obj in "$1" ref; do
            aarch64-linux-gnu-objcopy -j ".rodata.$target" -O binary "$obj.o" "$obj.data"
        done
        test -s ref.data
        cmp "$1.data" ref.data
    done
}
compare describe stream <<'SRC'
typedef unsigned char byte;
typedef unsigned long length;
static const byte stream[] = { 12, 21, 43, 0, 19 };
void describe(const byte **out, length *n) { *out=stream; *n=sizeof(stream); }
SRC
compare reverse items <<'SRC'
static const unsigned items[] = { 7, 9, 53 };
void reverse(const unsigned **out, unsigned *n) { *n=sizeof(items); *out=items; }
SRC
compare single words <<'SRC'
static const unsigned words[] = { 95, 98 };
void single(const unsigned **out) { *out=words; }
SRC
compare twin first second <<'SRC'
static const int first[]={1,2}, second[]={3,4};
void twin(const int **p, const int **q) { *p=first; *q=second; }
SRC
compare fill <<'SRC'
void fill(unsigned long *p, unsigned long *q) { *p=7; *q=9; }
SRC
compare clear <<'SRC'
void clear(unsigned *p) { *p=0; }
SRC
compare half <<'SRC'
void half(unsigned short *p) { *p=513; }
SRC
compare byte <<'SRC'
void byte(unsigned char *p) { *p=71; }
SRC
for src in 'void f(volatile unsigned *p) { *p=5; }' \
           'typedef unsigned *volatile V; void f(V p) { *p=5; }' \
           'void f(unsigned *p) { *p=65536; }' \
           'void f(unsigned *p) { *p=1; *p=2; *p=3; }' \
           'void f(unsigned *p, unsigned *q) { *p=*q; }' \
           'void f(unsigned *p) { if (p) *p=5; }' \
           'extern int a[]; void f(int **p) { *p=a; }'; do
    echo "$src" | ./emit 0
done
cat > check.c <<'SRC'
#include <assert.h>
#include <string.h>
extern void describe(const unsigned char **, unsigned long *);
extern void reverse(const unsigned **, unsigned *), single(const unsigned **);
extern void twin(const int **, const int **);
extern void fill(unsigned long *, unsigned long *), clear(unsigned *);
extern void half(unsigned short *), byte(unsigned char *);
int main(void) {
    unsigned long n=0, m=0;
    const unsigned char *p=0;
    describe(&p,&n);
    assert(n==5 && !memcmp(p,(unsigned char[]){12,21,43,0,19},5));
    const unsigned *q=0;
    unsigned count=0;
    reverse(&q,&count);
    assert(count==12 && q[0]==7 && q[2]==53);
    single(&q);
    assert(q[0]==95 && q[1]==98);
    const int *x=0, *y=0;
    twin(&x,&y);
    assert(x[1]==2 && y[0]==3);
    twin(&x,&x);
    assert(x==y);
    fill(&n,&m);
    assert(n==7 && m==9);
    fill(&n,&n);
    assert(n==9);
    clear(&count);
    assert(!count);
    unsigned short h[]={9,9};
    unsigned char b[]={6,6};
    half(h); byte(b);
    assert(h[0]==513 && h[1]==9 && b[0]==71 && b[1]==6);
}
SRC
aarch64-linux-gnu-gcc -O2 -static check.c {describe,reverse,single,twin,fill,clear,half,byte}.o -o check
timeout 10 qemu-aarch64-static ./check
