#!/bin/bash
# Compare the device emitter's actual instructions with Clang and run them.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       ../../src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src -I"$tmp" \
    sign-clear.cpp -o "$tmp/emit"

cat > "$tmp/64.c" <<'SRC'
typedef unsigned long long word;
double magnitude(double value) {
    union { double real; word raw; } data = {value};
    data.raw &= -1ULL / 2;
    return data.real;
}
SRC
cat > "$tmp/32.c" <<'SRC'
float magnitude32(float value) {
    union { float real; unsigned raw; } data = {value};
    data.raw &= -1U / 2;
    return data.real;
}
SRC
for width in 32 64; do
    "$tmp/emit" "$width" < "$tmp/$width.c" > "$tmp/$width.s"
    aarch64-linux-gnu-as "$tmp/$width.s" -o "$tmp/$width.o"
    clang --target=aarch64-linux-gnu -O2 -c "$tmp/$width.c" -o "$tmp/ref.o"
    for name in "$width" ref; do
        aarch64-linux-gnu-objcopy -j .text -O binary "$tmp/$name.o" "$tmp/$name.bin"
    done
    cmp "$tmp/$width.bin" "$tmp/ref.bin"
done
check() {
    sed "$2" "$tmp/$1.c" | "$tmp/emit" "$3" > /dev/null
}
check 32 's/-1U \/ 2/0x7fffffff/' 32
check 64 's/-1ULL \/ 2/~(1ULL << 63)/' 64
check 64 's/ = {value};/; data.real = value;/' 64
check 32 's/\&=/= data.raw \&/' 32
check 64 's/\&=/= data.raw \&/' 64
check 64 's|-1ULL / 2|-1 / 2ULL|' 64
check 32 's|-1U / 2|-1 / 2U|' 32
check 64 's|-1ULL / 2|-1U / 2ULL|' 0
check 32 's|-1U / 2|-1ULL / 2|' 0
check 64 's/word raw/_Atomic word raw/' 0
check 64 's/typedef unsigned/typedef volatile unsigned/' 0
check 32 's/float value/volatile float value/' 0
check 64 's/word raw/unsigned raw/' 0
check 32 's/float value/double value/' 0
check 64 's/\&=/^=/' 0
check 32 's/\/ 2/\/ 3/' 0
check 64 's/\/ 2/\/ 0/' 0
check 64 's/return data.real/return value/' 0
sed 's/magnitude/signed_mask/;s/-1ULL/-1LL/' "$tmp/64.c" | "$tmp/emit" 0 > "$tmp/negative.s"
sed 's/magnitude/narrow_mask/;s/-1ULL/-1U/' "$tmp/64.c" | "$tmp/emit" 0 >> "$tmp/negative.s"
aarch64-linux-gnu-as "$tmp/negative.s" -o "$tmp/negative.o"
aarch64-linux-gnu-gcc -std=c11 -O2 -static sign-clear-check.c "$tmp/"{32,64,negative}.o -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
