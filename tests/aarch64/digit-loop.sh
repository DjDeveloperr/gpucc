#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mgeneral-regs-only \
    -ftrivial-auto-var-init=zero -c tests/aarch64/digit-loop.c -o "$tmp/digits.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/digit-loop-check.c "$tmp/digits.o" -o "$tmp/test"
timeout 30 qemu-aarch64-static "$tmp/test"
for fn in root other; do
    aarch64-linux-gnu-objdump -d --disassemble="$fn" "$tmp/digits.o" >"$tmp/code"
    grep -E 'clz[[:space:]]' "$tmp/code"
    grep -E 'csel[[:space:]]' "$tmp/code"
    grep -E 'cbnz[[:space:]]' "$tmp/code"
    if grep -E 'stp.*x29' "$tmp/code"; then exit 1; fi
done
