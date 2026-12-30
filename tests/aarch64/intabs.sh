#!/bin/bash
# Host test of the production C++ and AArch64 paths, including the local call.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    intabs.cpp -o "$tmp/emit"
for mode in plain opt; do
    "$tmp/emit" "$mode" > "$tmp/actual.s"
    aarch64-linux-gnu-as "$tmp/actual.s" -o "$tmp/actual.o"
    aarch64-linux-gnu-gcc -std=c11 -O2 -static intabs-check.c "$tmp/actual.o" -o "$tmp/check"
    timeout 15 qemu-aarch64-static "$tmp/check"
done
