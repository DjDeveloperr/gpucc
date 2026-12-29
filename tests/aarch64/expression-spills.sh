#!/bin/bash
# CPU-only proof checks and independent AArch64 instruction encodings.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -ffunction-sections -Wl,--gc-sections \
    -Icoff -I../../src expression-spills.cpp -o "$tmp/check"
"$tmp/check" >"$tmp/words"
aarch64-linux-gnu-as -o "$tmp/expected.o" <<'ASM'
mov x16,x8
mov x17,x8
mov x3,x17
mov x3,x16
ASM
aarch64-linux-gnu-objcopy -O binary -j .text "$tmp/expected.o" "$tmp/expected"
cmp "$tmp/words" "$tmp/expected"
