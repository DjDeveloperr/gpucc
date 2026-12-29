#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -c )

for opt in -O0 -O3; do
    flags=( "$opt" )
    if [[ "$opt" == -O3 ]]; then flags+=( -mstrict-align ); fi
    "${target[@]}" "${flags[@]}" tests/aarch64/binary16.c -o "$tmp/half.o"
    aarch64-linux-gnu-objdump -d "$tmp/half.o" > "$tmp/half.asm"
    for operands in 'h0, s0' 'h0, d0' 's0, h0' 'd0, h0'; do
        grep -Eq "fcvt[[:space:]]+$operands" "$tmp/half.asm"
    done
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/binary16-check.c "$tmp/half.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
done

for code in 'void copy(__fp16 *p, __fp16 *q) { *p = *q; }' \
            'int round_to_half(int n) { return (int)(_Float16)n; }' \
            'extern _Float16 get(void); void discard(void) { get(); }'; do
    echo "$code" > "$tmp/bad.c"
    if "${target[@]}" -O3 -mgeneral-regs-only "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        exit 1
    fi
    grep -q 'floating point with -mgeneral-regs-only' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
echo 'unsigned stride(__fp16 *p) { return sizeof(*p); }' > "$tmp/size.c"
"${target[@]}" -mgeneral-regs-only "$tmp/size.c" -o "$tmp/size.o"

echo '_Float16 add(_Float16 x, _Float16 y) { return x + y; }' > "$tmp/add.c"
if "${target[@]}" "$tmp/add.c" -o "$tmp/add.o" 2>"$tmp/err"; then exit 1; fi
grep -q 'unsupported assembly or IR operation' "$tmp/err"
test ! -e "$tmp/add.o"
echo 'ARM64 scalar binary16 conversions passed'
