#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu )
for opt in -O0 -O3; do
    "${target[@]}" "$opt" -Wpsabi -c tests/aarch64/hfa.c -o "$tmp/gpu.o" 2>"$tmp/err"
    grep -F '[-Wpsabi]' "$tmp/err"
    aarch64-linux-gnu-gcc -Wno-psabi -O2 -static tests/aarch64/hfa-check.c "$tmp/gpu.o" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
done
if "${target[@]}" -mgeneral-regs-only -c tests/aarch64/hfa.c -o "$tmp/off.o"; then exit 1; fi
test ! -e "$tmp/off.o"
echo 'ARM64 homogeneous floating-point aggregates passed'
