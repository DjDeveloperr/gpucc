#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mgeneral-regs-only \
    -c tests/aarch64/power.c -o "$tmp/power.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/power-check.c "$tmp/power.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
for fn in power scaled; do
    aarch64-linux-gnu-objdump -d --disassemble="$fn" "$tmp/power.o" >"$tmp/asm"
    grep -E 'csinc[[:space:]]' "$tmp/asm"
    grep -E 'cbnz[[:space:]]' "$tmp/asm"
    if grep -E 'stp.*x29' "$tmp/asm"; then exit 1; fi
done
