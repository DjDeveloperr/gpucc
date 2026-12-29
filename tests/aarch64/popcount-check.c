#include <stdint.h>
#include <stdio.h>
#ifdef KERNEL_OBJECT
extern unsigned __sw_hweight8(unsigned), __sw_hweight16(unsigned), __sw_hweight32(unsigned);
extern unsigned long __sw_hweight64(unsigned long);
#define count8 __sw_hweight8
#define count16 __sw_hweight16
#define pop32 __sw_hweight32
#define pop64 __sw_hweight64
#else
extern unsigned pop32(unsigned), pop64(unsigned long), count8(unsigned), count16(unsigned);
extern unsigned other_mask(unsigned), other_shift(unsigned);
#endif

static int check(uint64_t x) {
    unsigned w=x;
    if (count8(w)!=__builtin_popcount(w&255)) return 1;
    if (count16(w)!=__builtin_popcount(w&65535)) return 2;
    if (pop32(w)!=__builtin_popcount(w)) return 3;
    if (pop64(x)!=__builtin_popcountll(x)) return 4;
#ifndef KERNEL_OBJECT
    unsigned a=w-((w>>1)&0x54), b=(a&0x33)+((a>>2)&0x33);
    if (other_mask(w)!=((b+(b>>4))&15)) return 5;
    a=w-((w>>1)&0x55);
    b=(a&0x33)+((a>>3)&0x33);
    if (other_shift(w)!=((b+(b>>4))&15)) return 6;
#endif
    return 0;
}

int main(void) {
    uint64_t state=7;
    for (unsigned i=0; i<1048576; ++i) {
        state=state*6364136223846793005ULL+1;
        uint64_t x=i<65536 ? i : i<65664 ? (UINT64_C(1)<<(i%64)) ^ (i<65600 ? 0 : UINT64_MAX) : state;
        int result=check(x);
        if (result) {
            fprintf(stderr,"case %d failed on %#lx\n",result,(unsigned long)x);
            return result;
        }
    }
    puts("Population counts passed on 1048576 inputs");
    return 0;
}
