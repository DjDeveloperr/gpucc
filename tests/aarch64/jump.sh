#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -fno-PIE -O2 -mgeneral-regs-only -Werror=return-type -c )
for mode in native split llvm; do
    args=()
    if [[ "$mode" == split ]]; then args+=( -ffunction-sections -fdata-sections ); fi
    if [[ "$mode" == llvm ]]; then args+=( --elf-layout=llvm -fpatchable-function-entry=4,2 ); fi
    "${target[@]}" "${args[@]}" tests/aarch64/jump.c -o "$tmp/gpu.o"
    aarch64-linux-gnu-readelf -Wr "$tmp/gpu.o" >"$tmp/relocs"
    test "$(grep -c 'R_AARCH64_PREL32' "$tmp/relocs")" = 4
    test "$(grep -c 'R_AARCH64_PREL64' "$tmp/relocs")" = 2
    aarch64-linux-gnu-gcc -static -O2 tests/aarch64/jump-check.c "$tmp/gpu.o" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
done
for change in 's/\.align 3/.align 2/' 's/1b - \./1b + ./' 's/%l\[yes\]/%l[other]/' \
              's/"i"(address)/"r"(address)/' 's/1: nop/1: nop; nop/'; do
    sed "$change" tests/aarch64/jump.c >"$tmp/bad.c"
    if "${target[@]}" "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
    grep -F 'unsupported assembly' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
echo 'ARM64 jump-label tests passed'
