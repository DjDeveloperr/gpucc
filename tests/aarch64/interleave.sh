#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu )
for opt in -O0 -O3; do
    "${target[@]}" "$opt" -march=armv8-a -c tests/aarch64/interleave.c -o "$tmp/gpu.o"
    aarch64-linux-gnu-objdump -dr "$tmp/gpu.o" >"$tmp/code"
    grep -E '[[:space:]]ld4[[:space:]]' "$tmp/code"
    grep -E '[[:space:]]st4[[:space:]]' "$tmp/code"
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/interleave-check.c "$tmp/gpu.o" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
done
if "${target[@]}" -mgeneral-regs-only -c tests/aarch64/interleave.c -o "$tmp/off.o"; then exit 1; fi
test ! -e "$tmp/off.o"
echo 'ARM64 interleaved NEON tests passed'
