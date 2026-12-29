#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -mgeneral-regs-only )
"${target[@]}" -O2 -c tests/aarch64/popcount.c -o "$tmp/pop.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/popcount-check.c "$tmp/pop.o" -o "$tmp/test"
timeout 15 qemu-aarch64-static "$tmp/test"
for fn in count8 count16; do
    aarch64-linux-gnu-objdump -d --disassemble="$fn" "$tmp/pop.o" >"$tmp/code"
    grep -E 'add.*lsr' "$tmp/code"
    if grep -E 'stp.*x29' "$tmp/code"; then exit 1; fi
done
