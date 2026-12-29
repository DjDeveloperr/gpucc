#include <arm_neon.h>
#include <assert.h>
#include <string.h>

typedef uint32x4_t V;
typedef uint32x2_t D;
extern V sum_xor(const uint32_t *, V, uint32_t);
extern V reverse_halves(V);
extern V insert(V, V);
extern V limits(V, V);
extern V extremes(V, V);
extern uint32x4x2_t transpose(V, V);
extern D combine_halves(D, D, uint8_t *);

D other_half(D a, D b) { return vsub_u32(a, b); }
static void check(V actual, V expected) {
    assert(!memcmp(&actual, &expected, sizeof(V)));
}
int main(void) {
    V a = {0, 0x81234567, 0x76543210, 0xffffffff};
    V b = {1, 5, 0x80000000, 13};
    for (unsigned i = 0; i < 4096; ++i) {
        unsigned k = i * 0x10203041u;
        uint32_t p[4];
        vst1q_u32(p, b);
        check(sum_xor(p, a, k), (a + b) ^ vdupq_n_u32(k));
        check(reverse_halves(a), (a << 16) | (a >> 16));
        check(insert(a, b), (a << 20) | (b >> 12));
        check(limits(a, b), a);
        check(extremes(a, b), (a << 31) | (b >> 1));
        uint32x4x2_t pair = transpose(a, b);
        check(pair.val[0], vtrn1q_u32(a, b));
        check(pair.val[1], vtrn2q_u32(a, b));
        uint8_t buf[18] = {0};
        D hi = vget_high_u32(a), lo = vget_low_u32(a);
        D delta = combine_halves(lo, hi, buf + 1);
        D ref = hi - lo;
        assert(!memcmp(&delta, &ref, sizeof(D)));
        assert(!buf[0] && !buf[17] && !memcmp(buf + 1, &a, 16));
        a = b + vdupq_n_u32(k);
        b = pair.val[0] ^ reverse_halves(pair.val[1]);
    }
}
