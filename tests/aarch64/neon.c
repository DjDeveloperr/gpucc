#include <arm_neon.h>

#if !defined(__ARM_FEATURE_CRYPTO) || !defined(__ARM_FEATURE_AES) || !defined(__ARM_NEON)
#error Missing ARMv8 crypto features
#endif

typedef uint64x2_t V;
V fold(V a, V b, const uint8_t *p)
{
    V low = vreinterpretq_u64_p128(vmull_p64(vgetq_lane_u64(a, 0), vgetq_lane_u64(b, 0)));
    poly64x2_t x = vreinterpretq_p64_u64(a);
    poly64x2_t y = vreinterpretq_p64_u64(b);
    V high = vreinterpretq_u64_p128(vmull_high_p64(x, y));
    V value = vreinterpretq_u64_u8(vld1q_u8(p));
    value ^= low ^ vextq_u64(high, a, 1);
    return value;
}

extern V external(V, V, V, V, V, V, V, V, V);
V ninth(V a, V b, V c, V d, V e, V f, V g, V h, V i)
{
    return a ^ h ^ i;
}
V call_external(V a, V b)
{
    return external(a, b, a, b, a, b, a, b, a);
}
