#!/bin/bash
# CPU-only test of binary128 unary wrappers, including the emitted instructions.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    fabsl.cpp -o "$tmp/emit"
"$tmp/emit" > "$tmp/actual.s"
cat > "$tmp/expected.s" <<'ASM'
.rept 3
    fmov x9,v0.d[1]
    and x9,x9,#0x7fffffffffffffff
    fmov v0.d[1],x9
    ret
.endr
ASM
for name in actual expected; do
    aarch64-linux-gnu-as "$tmp/$name.s" -o "$tmp/$name.o"
    aarch64-linux-gnu-objcopy -j .text -O binary "$tmp/$name.o" "$tmp/$name.bin"
done
cmp "$tmp/actual.bin" "$tmp/expected.bin"
aarch64-linux-gnu-gcc -std=c11 -O2 -static fabsl-check.c "$tmp/actual.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
