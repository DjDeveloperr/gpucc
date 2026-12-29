#include <arm_neon.h>

typedef uint64x2_t Q;
typedef uint32x2_t D;

Q accumulate(Q sum, D a, D b) {
    return vmlal_u32(sum, a, b);
}

Q split_product(Q sum, Q x) {
    return vmlal_u32(sum, vmovn_u64(x), vshrn_n_u64(x, 16 + 16));
}

D shifted_words(Q x) { return vshrn_n_u64(x, 1); }
Q shifted_bits(Q x) { return vshrq_n_u64(x, 1); }
Q shift_all(Q x) { return vshrq_n_u64(x, 64); }

uint32x4x2_t unzip_words(Q x, Q y) {
    return vuzpq_u32(vreinterpretq_u32_u64(x), vreinterpretq_u32_u64(y));
}

Q pair_product(Q x, Q y) {
    uint32x4x2_t parts = unzip_words(x, y);
    Q lo = vmlal_u32(x, vget_low_u32(parts.val[0]), vget_low_u32(parts.val[1]));
    Q hi = vmlal_u32(y, vget_high_u32(parts.val[0]), vget_high_u32(parts.val[1]));
    return vaddq_u64(lo, hi);
}

// Multiply both 64-bit lanes by a 32-bit scalar, modulo 2^64.
Q scale(Q x, uint32_t k) {
    Q upper = vdupq_n_u64((uint64_t)k << 32);
    uint32x4_t high = vmulq_u32(vreinterpretq_u32_u64(x), vreinterpretq_u32_u64(upper));
    return vmlal_u32(vreinterpretq_u64_u32(high), vmovn_u64(x), vdup_n_u32(k));
}

Q fold(Q x) { return veorq_u64(x, vshrq_n_u64(x, 47)); }
