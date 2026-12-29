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
    "${target[@]}" "$opt" -c tests/aarch64/wide-abi.c -o "$tmp/abi.o"
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/wide-abi-check.c "$tmp/abi.o" -o "$tmp/abi"
    timeout 15 qemu-aarch64-static "$tmp/abi"
done
echo 'double f(unsigned __int128 x) { return (double)x; }' >"$tmp/float.c"
if "${target[@]}" -c "$tmp/float.c" -o "$tmp/float.o"; then exit 1; fi
test ! -e "$tmp/float.o"

cat >"$tmp/width.c" <<'SRC'
#define STEP (__LONG_WIDTH__ >= 64 ? 32 : 16)
#if STEP != 32
#error unexpected long width
#endif
#if __INT_WIDTH__ != 32 || __SHRT_WIDTH__ != 16 || __SCHAR_WIDTH__ != 8
#error unexpected integer width
#endif
#if __PTRDIFF_WIDTH__ != __SIZE_WIDTH__ || __INTPTR_WIDTH__ != __POINTER_WIDTH__ || __SIZE_WIDTH__ != 64
#error unexpected address width
#endif
#if __LONG_LONG_WIDTH__ != 64 || __LLONG_WIDTH__ != 64 || __INTMAX_WIDTH__ != 64
#error unexpected maximum width
#endif
int step(void) { return STEP; }
SRC
"${target[@]}" -Werror=undef -c "$tmp/width.c" -o "$tmp/width.o"
