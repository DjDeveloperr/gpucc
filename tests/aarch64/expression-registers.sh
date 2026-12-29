#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/predicate.c" <<'SRC'
#define TERM(n) (((x) == (n)) & (((0x91234567u * ((n)+1)) & mask) != 0))
unsigned test_bits(unsigned x, unsigned mask) {
    return 0 | TERM(0) | TERM(1) | TERM(2) | TERM(3) | TERM(4) | TERM(5) |
               TERM(6) | TERM(7) | TERM(8) | TERM(9) | TERM(10) | TERM(11);
}
unsigned long mask_bits(unsigned long x) {
    unsigned low = ((unsigned)x & 0x7f7f7f7fu) ^ 0x01010101u;
    return (x & ~0xffful) | low;
}
extern unsigned long clobber(unsigned long);
unsigned long across_call(unsigned long x, unsigned long y) {
    return (x ^ (y + 3)) + clobber(y + 7);
}
SRC
cat >"$tmp/check.c" <<'SRC'
extern unsigned test_bits(unsigned, unsigned);
extern unsigned long mask_bits(unsigned long);
extern unsigned long across_call(unsigned long, unsigned long);
unsigned long clobber(unsigned long v) {
    __asm__ volatile("mov x16, xzr; mov x17, xzr" ::: "x16", "x17");
    return v ^ 0xc10bUL;
}
int main(void) {
    for (unsigned i=0; i<20; ++i) for (unsigned n=0; n<32; ++n) {
        unsigned mask=1u<<n;
        if (test_bits(i,mask)!=(i<12 && ((0x91234567u*(i+1)) & mask))) return 1;
        unsigned long x=(unsigned long)mask<<32 | (mask^i);
        unsigned low=((unsigned)x & 0x7f7f7f7fu)^0x01010101u;
        if (mask_bits(x)!=((x&~0xffful)|low)) return 3;
        if (across_call(x,mask)!=(x^((unsigned long)mask+3))+clobber((unsigned long)mask+7)) return 2;
    }
}
SRC
"${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O3 -fPIC -c "$tmp/predicate.c" -o "$tmp/predicate.o"
aarch64-linux-gnu-objdump -d --disassemble=test_bits "$tmp/predicate.o" >"$tmp/asm"
grep -Eq 'mov[[:space:]]+x16, x8' "$tmp/asm"
aarch64-linux-gnu-objdump -d --disassemble=across_call "$tmp/predicate.o" >"$tmp/asm"
grep -Eq 'and[[:space:]]+x15, x15, #0xfffffffffffffff0' "$tmp/asm"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/predicate.o" -o "$tmp/check"
qemu-aarch64-static "$tmp/check"
