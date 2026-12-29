#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
cc=${GPUCC:-./build/gpucc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "$cc" --target=aarch64-linux-gnu )
"${target[@]}" -c tests/aarch64/scalar.c -o "$tmp/scalar.o"
aarch64-linux-gnu-readelf -h "$tmp/scalar.o" | grep 'Machine:.*AArch64'
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/check.c "$tmp/scalar.o" -o "$tmp/check"
qemu-aarch64-static "$tmp/check"
echo 'int main(void) { return (char)255 != -1; }' > "$tmp/link.c"
"${target[@]}" -fsigned-char -static "$tmp/link.c" -o "$tmp/link"
qemu-aarch64-static "$tmp/link"
for code in 'int f(int x, ...) { return x; }' \
            '__asm__("nop");' \
            'void f(void) { __asm__ volatile("nop"); }' \
            'struct S { int i; }; int f(struct S s) { return s.i; }' \
            'long double f(long double d) { return d; }'; do
    echo "$code" > "$tmp/bad.c"
    if "${target[@]}" -c "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "unexpected success: $code" >&2
        exit 1
    fi
    grep 'gpucc: AArch64: unsupported' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
# Declarations common in AArch64 math headers must not become BSS symbols.
for src in a b; do
    cat >"$tmp/$src.c" <<'SRC'
typedef __Float32x4_t __f32x4_t;
typedef __Float64x2_t __f64x2_t;
typedef __SVFloat32_t __sv_f32_t;
typedef __SVFloat64_t __sv_f64_t;
typedef __SVBool_t __sv_bool_t;
typedef _Float128 _Float128_t;
SRC
done
echo 'int answer(void) { return 42; }' >> "$tmp/a.c"
echo 'extern int answer(void); int main(void) { return answer() != 42; }' >> "$tmp/b.c"
"${target[@]}" -static "$tmp/a.c" "$tmp/b.c" -o "$tmp/multi"
qemu-aarch64-static "$tmp/multi"
echo 'float f(float a) { return a+1; }' > "$tmp/fp.c"
if "${target[@]}" -mgeneral-regs-only -c "$tmp/fp.c" -o "$tmp/fp.o" 2>"$tmp/err"; then
    exit 1
fi
grep 'floating point with -mgeneral-regs-only' "$tmp/err"
test ! -e "$tmp/fp.o"
"${target[@]}" -c tests/aarch64/mixed.c -o "$tmp/mixed.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/mixed-check.c "$tmp/mixed.o" -o "$tmp/mixed"
qemu-aarch64-static "$tmp/mixed"
