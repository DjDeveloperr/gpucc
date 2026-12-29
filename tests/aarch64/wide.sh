#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -mgeneral-regs-only )
aarch64-linux-gnu-gcc -O2 -Dwide=reference -c tests/aarch64/wide.c -o "$tmp/ref.o"
for opt in -O0 -O2; do
    "${target[@]}" "$opt" -c tests/aarch64/wide.c -o "$tmp/gpu.o"
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/wide-check.c "$tmp/ref.o" "$tmp/gpu.o" -o "$tmp/test"
    timeout 15 qemu-aarch64-static "$tmp/test"
done
echo 'long f(long a, long b) { return ((unsigned __int128)a << 70) / b; }' >"$tmp/div.c"
if "${target[@]}" -c "$tmp/div.c" -o "$tmp/div.o"; then exit 1; fi
test ! -e "$tmp/div.o"
