#!/bin/bash
# Host-only check of AArch64 stdio folding, reachability and relocations.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
sed -n -e '/^__device__ .* icf_remap_sym(/,/^}/p' \
       -e '/^__global__ void k_reach_expand_block(/,/^}/p' \
       -e '/^__global__ void k_post_ir_scan(/,/^}/p' \
       src/arch_d.cu > "$tmp/reach.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff -I"$tmp" \
    tests/aarch64/stdio.cpp -o "$tmp/check"
cd "$tmp"
decl='typedef struct stream FILE;
typedef unsigned long size_t;
extern int fprintf(FILE *restrict, const char *restrict, ...);
extern size_t fwrite(const void *restrict, size_t, size_t, FILE *restrict);'
for args in 'FILE *s' 'unsigned i, FILE *s' 'FILE *s, const unsigned *p, size_t n' \
            'int x, int y, int z, FILE *s' 'int x, int y, int z, int w, FILE *s'; do
    printf '%s\nvoid wrap(%s) { fprintf(s, "ab" "\\143\\n"); }\n' "$decl" "$args" >test.c
    ./check 4 <test.c >code
    aarch64-linux-gnu-gcc -O3 -fPIC -ffunction-sections -c test.c -o gcc.o
    aarch64-linux-gnu-objcopy -O binary -j .text.wrap gcc.o gcc.code
    cmp code gcc.code
done
body='void wrap(FILE *s) { fprintf(s,"text"); }'
reject() { printf '%s\n%s\n' "$1" "$2" | ./check 0; }
for expression in '"%"' '"%%"' '"ab\x25"' '"ab\045"' '"x\0" "yz"' '""' '"a"' \
                  'L"wide"' '"ab", 1' '"ab", side()' '"ab" + 1' 'fmt'; do
    reject "$decl extern int side(void);" "void wrap(FILE *s, const char *fmt){fprintf(s,$expression);}"
done
reject "$decl" 'int wrap(FILE *s) { return fprintf(s,"text"); }'
reject "$decl" 'void wrap(FILE *s) { int r=fprintf(s,"text"); }'
reject "$decl" 'void wrap(FILE *volatile s) { fprintf(s,"text"); }'
reject "$decl" 'void wrap(FILE **s) { fprintf(*s++,"text"); }'
reject "$decl" 'void wrap(FILE *s) { fprintf(s,"text"); fprintf(s,"again"); }'
reject "${decl%extern size_t*}" "$body"
reject "${decl/extern size_t fwrite/extern int fwrite}" "$body"
reject "${decl/size_t, size_t/int, size_t}" "$body"
reject "${decl/const void/void}" "$body"
reject "${decl/const char/const unsigned char}" "$body"
reject "${decl/const char/char}" "$body"
reject "${decl/extern int fprintf/extern long fprintf}" "$body"
reject "${decl/, ...)/)}" "$body"
reject "${decl/FILE \*restrict);/void *);}" "$body"
reject "${decl/FILE \*restrict, const char/const FILE *restrict, const char}" "$body"
reject "${decl/FILE \*restrict);/volatile FILE *);}" "$body"
reject "${decl/unsigned long/unsigned long long}" "$body"
reject "${decl/extern size_t fwrite/extern unsigned long long fwrite}" "$body"
reject "${decl/extern int fprintf/static int fprintf}" "$body"
reject "${decl/extern size_t fwrite/static size_t fwrite}" "$body"
reject "${decl%\;}"' __asm__("other");' "$body"
