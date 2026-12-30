#!/bin/bash
# Default mode runs the device pass as C++ with one lane, without CUDA.
# Pass the gpucc executable to check ELF relocations and execution too.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=$(dirname "$0")
"${CXX:-c++}" -std=c++17 -ffunction-sections -Wl,--gc-sections \
    -I"$src/coff" -I"$src/../../src" "$src/icf.cpp" -o "$tmp/icf"
"$tmp/icf"
if (( !$# )); then exit 0; fi
cat >"$tmp/table.c" <<'SRC'
extern unsigned adjust(unsigned), other(unsigned);
static unsigned left(unsigned i) { return adjust(i+3)+1; }
static unsigned right(unsigned i) { return adjust(i+3)+1; }
static unsigned different(unsigned i) { return other(i+3)+1; }
unsigned (*entries[])(unsigned) = { left, right, different };
SRC
cat >"$tmp/check.c" <<'SRC'
extern unsigned (*entries[])(unsigned);
unsigned adjust(unsigned i) { return i*7; }
unsigned other(unsigned i) { return i*11; }
int main(void) {
    if (entries[0]==entries[1] || entries[1]==entries[2]) return 1;
    for (unsigned i=0;i<100;++i) {
        if (entries[0](i)!=7*(i+3)+1 || entries[1](i)!=7*(i+3)+1) return 2;
        if (entries[2](i)!=11*(i+3)+1) return 3;
    }
}
SRC
flags=(--target=aarch64-linux-gnu --elf-layout=gnu -O3 -ffunction-sections -fPIC -c "$tmp/table.c")
"$1" "${flags[@]}" -o "$tmp/first.o"
"$1" "${flags[@]}" -o "$tmp/second.o"
cmp "$tmp/first.o" "$tmp/second.o"
aarch64-linux-gnu-readelf -Wr "$tmp/first.o" >"$tmp/relocs"
test "$(grep -c R_AARCH64_JUMP26 "$tmp/relocs")" = 1
grep -Eq 'R_AARCH64_JUMP26.*(\.text\.)?left[[:space:]]' "$tmp/relocs"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/first.o" -o "$tmp/check"
qemu-aarch64-static "$tmp/check"
for option in -fno-optimize-sibling-calls -fno-ipa-icf -fno-ipa-icf-functions; do
    "$1" "$option" "${flags[@]}" -o "$tmp/ordinary.o"
    aarch64-linux-gnu-readelf -Wr "$tmp/ordinary.o" >"$tmp/relocs"
    if grep -q R_AARCH64_JUMP26 "$tmp/relocs"; then exit 1; fi
done
"$1" "${flags[@]}" -fno-ipa-icf-functions -fipa-icf-functions -o "$tmp/restored.o"
cmp "$tmp/first.o" "$tmp/restored.o"
