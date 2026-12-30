#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Icoff -I../../src \
    offset-load.cpp -o "$tmp/emit"
"$tmp/emit" > "$tmp/actual.s"
aarch64-linux-gnu-as "$tmp/actual.s" -o "$tmp/actual.o"

cat > "$tmp/ref.c" <<'SRC'
unsigned long u64(const unsigned long *p) { return p[1]; }
unsigned long u32(const unsigned *p) { return p[4]; }
long s32(const int *p) { return p[3]; }
unsigned long u16(const unsigned short *p) { return p[3]; }
long s16(const short *p) { return p[5]; }
unsigned long u8(const unsigned char *p) { return p[7]; }
long s8(const signed char *p) { return p[5]; }
unsigned long last(const unsigned long *p) { return p[4095]; }
unsigned long negative(const unsigned long *p) { return p[-32]; }
SRC
aarch64-linux-gnu-gcc -O3 -ffunction-sections -c "$tmp/ref.c" -o "$tmp/ref.o"
# Compare the load word only. Ordinary IR returns still use the accumulator.
for fn in u64 u32 s32 u16 s16 u8 s8 last negative; do
    for obj in ref actual; do
        aarch64-linux-gnu-objcopy -j ".text.$fn" -O binary "$tmp/$obj.o" "$tmp/$obj.bin"
    done
    cmp -n 4 "$tmp/ref.bin" "$tmp/actual.bin"
done

cat > "$tmp/check.c" <<'SRC'
#include <assert.h>
#include <stdint.h>
extern unsigned long u64(const void *), u32(const void *), u16(const void *), u8(const void *);
extern long s32(const void *), s16(const void *), s8(const void *);
extern unsigned long last(const void *), negative(const void *), copy(int, const void *);
extern unsigned long chain(const void *), entry(const void *, const void *, long);
int main(void) {
    static unsigned long values[4096] = {[1]=42, [2]=7, [4095]=99};
    unsigned long other[] = {53, 54};
    const void *links[] = {0, values};
    assert(chain(links)==7);
    links[1]=0;
    assert(chain(links)==0);
    assert(entry(values,other,0)==42 && entry(values,other,1)==54);
    assert(copy(0,other)==53);
    assert(last(values)==99 && negative(values+33)==42);
    for (int i=-128;i<=127;++i) {
        signed char b[8] = {[5]=i, [7]=i};
        short h[6] = {[3]=i, [5]=i};
        int w[5] = {[3]=i, [4]=i};
        values[1]=(unsigned long)i;
        assert(s8(b)==i && u8(b)==(uint8_t)i);
        assert(s16(h)==i && u16(h)==(uint16_t)i);
        assert(s32(w)==i && u32(w)==(uint32_t)i);
        assert(u64(values)==values[1]);
    }
}
SRC
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/actual.o" -o "$tmp/check"
timeout 10 qemu-aarch64-static "$tmp/check"
