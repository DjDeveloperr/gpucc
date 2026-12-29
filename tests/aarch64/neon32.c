#include <arm_neon.h>

typedef uint32x4_t V;
typedef uint32x2_t D;

V sum_xor(const uint32_t *p, V a, uint32_t k) {
    return veorq_u32(vaddq_u32(a, vld1q_u32(p)), vld1q_dup_u32(&k));
}

V reverse_halves(V a) {
    return vreinterpretq_u32_u16(vrev32q_u16(vreinterpretq_u16_u32(a)));
}

V insert(V a, V b) {
    return vsriq_n_u32(vshlq_n_u32(a, 32 - 12), b, 12);
}

V limits(V a, V b) {
    return vsriq_n_u32(vshlq_n_u32(a, 0), b, 32);
}

V extremes(V a, V b) {
    return vsriq_n_u32(vshlq_n_u32(a, 31), b, 1);
}

uint32x4x2_t transpose(V a, V b) { return vtrnq_u32(a, b); }

extern D other_half(D, D);
D combine_halves(D a, D b, uint8_t *out) {
    V x = vcombine_u32(a, b);
    vst1q_u8(out, vreinterpretq_u8_u32(x));
    return other_half(vget_high_u32(x), vget_low_u32(x));
}
