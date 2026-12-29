#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
for opt in -O0 -O3; do
    "${target[@]}" "$opt" -Werror=return-type -c tests/aarch64/neon-widen.c -o "$tmp/v.o"
    aarch64-linux-gnu-objdump -d "$tmp/v.o" >"$tmp/v.s"
    for op in umlal xtn shrn ushr uzp1 uzp2 mul add eor; do
        grep -Eq "[[:space:]]$op[[:space:]]+v[0-9]+[.]" "$tmp/v.s"
    done
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/neon-widen-check.c "$tmp/v.o" -o "$tmp/check"
    timeout 15 qemu-aarch64-static "$tmp/check"
done
for expr in 'vshrn_n_u64(x, 0)' 'vshrn_n_u64(x, 33)' 'vshrn_n_u64(x, n)' \
            'vshrq_n_u64(x, 0)' 'vshrq_n_u64(x, 65)' 'vshrq_n_u64(x, n)' \
            'vmovn_u64(d)' 'vmlal_u32(d, d, d)' 'vmlal_u32(x, x, d)' 'vmlal_u32(x, d, s)'; do
    cat >"$tmp/bad.c" <<SRC
#include <arm_neon.h>
struct scalar { uint64_t value; };
void bad(uint64x2_t x, uint32x2_t d, struct scalar s, int n) { $expr; }
SRC
    if "${target[@]}" -O2 -c "$tmp/bad.c" -o "$tmp/bad.o"; then
        echo "Unexpectedly accepted $expr" >&2
        exit 1
    fi
    test ! -e "$tmp/bad.o"
done
if "${target[@]}" -mgeneral-regs-only -c tests/aarch64/neon-widen.c -o "$tmp/off.o"; then exit 1; fi
test ! -e "$tmp/off.o"
