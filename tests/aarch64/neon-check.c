#include <arm_neon.h>

typedef uint64x2_t V;
extern V fold(V, V, const uint8_t *);
extern V ninth(V, V, V, V, V, V, V, V, V);
extern V call_external(V, V);
V external(V a, V b, V c, V d, V e, V f, V g, V h, V i)
{
    return a ^ h ^ i;
}

int main(void)
{
    uint8_t buf[32];
    for (int i = 0; i < 32; ++i) buf[i] = i * 17;
    V a = { 1, 0xf000000012345678UL }, b = { 0x55, 0x4000000000000001UL };
    for (int i = 0; i < 1024; ++i) {
        const uint8_t *p = buf + (i & 15);
        V r = fold(a, b, p);
        V lo = vreinterpretq_u64_p128(vmull_p64(a[0], b[0]));
        V hi = vreinterpretq_u64_p128(vmull_p64(a[1], b[1]));
        V expected = lo ^ vextq_u64(hi, a, 1) ^ vreinterpretq_u64_u8(vld1q_u8(p));
        if (r[0] != expected[0] || r[1] != expected[1]) return 1;
        V s = ninth(a, b, a, b, a, b, a, b, r);
        V t = a ^ b ^ r;
        if (s[0] != t[0] || s[1] != t[1]) return 2;
        V u = call_external(a, b);
        if (u[0] != b[0] || u[1] != b[1]) return 3;
        a = b;
        b = r;
    }
    return 0;
}
