#pragma once
#include "common.cuh"

namespace a64_logical {
__device__ inline unsigned first_bit(uint64_t v) {
#ifdef __CUDA_ARCH__
    return __ffsll(v)-1;
#else
    return __builtin_ctzll(v);
#endif
}

// Logical immediates repeat a single circular run of ones. Duplicate a W
// operand so both widths use the same test. Align the first run to bit 0,
// then the next run must begin exactly one element later.
__device__ inline unsigned encode(uint64_t v, bool wide, unsigned opc, unsigned rn, unsigned rd) {
    if (!wide) v=uint32_t(v) | (v<<32);
    if (!v || v==UINT64_MAX) return 0;
    unsigned start=first_bit(v & ~((v<<1)|(v>>63)));
    uint64_t aligned=(v>>start)|(v<<(-start&63));
    unsigned len=first_bit(~aligned);
    uint64_t rest=aligned & (aligned+1);
    unsigned size=rest ? first_bit(rest) : 64;
    if ((size&(size-1)) || (size<64 && ((v>>size)|(v<<(64-size)))!=v)) return 0;
    unsigned immr=(-start)&(size-1), imms=(-(size*2)|(len-1))&63;
    return (wide ? 0x92000000u : 0x12000000u) | (opc<<29) | (size==64 ? 1u<<22 : 0) |
           (immr<<16) | (imms<<10) | (rn<<5) | rd;
}
}
