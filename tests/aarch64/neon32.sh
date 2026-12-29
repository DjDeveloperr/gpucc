#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
for opt in -O0 -O3; do
    "${target[@]}" "$opt" -Werror=return-type -c tests/aarch64/neon32.c -o "$tmp/v.o"
    aarch64-linux-gnu-objdump -d "$tmp/v.o" >"$tmp/v.s"
    for op in add rev32 shl sri trn1 trn2 eor; do
        grep -E "[[:space:]]$op[[:space:]]+v[0-9]+[.]" "$tmp/v.s" >/dev/null
    done
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/neon32-check.c "$tmp/v.o" -o "$tmp/check"
    timeout 15 qemu-aarch64-static "$tmp/check"
done
for expr in 'vshlq_n_u32(x, -1)' 'vshlq_n_u32(x, 32)' 'vsriq_n_u32(x, x, 0)' \
            'vsriq_n_u32(x, x, 33)' 'vshlq_n_u32(x, n)'; do
    cat >"$tmp/bad.c" <<SRC
#include <arm_neon.h>
uint32x4_t f(uint32x4_t x, int n) { return $expr; }
SRC
    if "${target[@]}" -O2 -c "$tmp/bad.c" -o "$tmp/bad.o"; then exit 1; fi
    test ! -e "$tmp/bad.o"
done
