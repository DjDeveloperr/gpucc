#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff \
    tests/aarch64/byte-transfer.cpp -o "$tmp/matcher"
"$tmp/matcher"
if [[ ${1:-} == --cpu ]]; then exit 0; fi

cat >"$tmp/word.c" <<'SRC'
typedef unsigned char octet;
typedef octet byte;
typedef unsigned int word;
static inline word obtain(const byte *p) {
    return (word)p[0] | ((word)p[1]<<8) | ((word)p[2]<<16) | ((word)p[3]<<24);
}
static inline void put(byte *p, word v) {
    p[0]=(byte)v;
    p[1]=(byte)(v>>8);
    p[2]=(byte)(v>>16);
    p[3]=(byte)(v>>24);
}
word copy_and_adjust(byte *p, const byte *q, word n) {
    if (!p || !q) return 0;
    word value=obtain(q)+n;
    put(p,value);
    return value;
}
SRC
cat >"$tmp/check.c" <<'SRC'
extern unsigned copy_and_adjust(unsigned char *, const unsigned char *, unsigned);
int main(void) {
    unsigned char a[8]={9,1,255,128,254,7,3,5};
    if (copy_and_adjust(a+2,a+1,255)!=0xfe810000u) return 1;
    if (a[0]!=9 || a[1]!=1 || a[2] || a[3] || a[4]!=129 || a[5]!=254 || a[6]!=3) return 2;
    if (copy_and_adjust(a+2,a+2,0x017f0001u)!=1) return 3;
    if (copy_and_adjust(a,0,4) || copy_and_adjust(0,a,4)) return 4;
    return a[0]!=9 || a[1]!=1 || a[2]!=1 || a[3] || a[4] || a[5] || a[6]!=3;
}
SRC
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu --elf-layout=gnu -O3 -fPIC -ffunction-sections -c)
for mode in ordinary strict volatile; do
    flags=()
    cp "$tmp/word.c" "$tmp/src.c"
    if [[ $mode == strict ]]; then flags+=(-mstrict-align); fi
    if [[ $mode == volatile ]]; then sed -i 's/typedef octet/typedef volatile octet/' "$tmp/src.c"; fi
    "${target[@]}" "${flags[@]}" "$tmp/src.c" -o "$tmp/src.o"
    aarch64-linux-gnu-nm -P "$tmp/src.o" >"$tmp/names"
    for name in obtain put; do
        if [[ $mode == ordinary ]]; then
            if grep -q "^$name " "$tmp/names"; then exit 1; fi
        else
            grep -q "^$name " "$tmp/names"
        fi
    done
    aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/src.o" -o "$tmp/check"
    timeout 5 qemu-aarch64-static "$tmp/check"
done
