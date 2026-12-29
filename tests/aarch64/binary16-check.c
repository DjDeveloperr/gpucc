#include <assert.h>
#include <stdint.h>
#include <string.h>

extern uint16_t pack16(float);
extern float unpack16(uint16_t);
extern _Float16 narrow16(double);
extern double widen16(_Float16);
extern uint16_t copy_bits16(float);
extern float round16(float);
extern float assign16(__fp16 *, float);
extern void copy16(_Float16 *, const _Float16 *);
extern int layout16(void);
extern int to_int16(__fp16);
extern __fp16 from_int16(unsigned);
extern float promote16(__fp16, __fp16);
extern float send16(float);
extern _Float16 constants16[];

_Float16 receive16(_Float16 a, _Float16 b, _Float16 c, _Float16 d, _Float16 e,
                   _Float16 f, _Float16 g, _Float16 h, _Float16 i) {
    assert(a == 1 && b == 2 && c == 3 && d == 4 && e == 5 && f == 6 && g == 7 && h == 8);
    return i;
}

static uint16_t bits(_Float16 x) {
    uint16_t u;
    memcpy(&u, &x, 2);
    return u;
}

static void check(double x) {
    float f = (float)x;
    assert(bits(narrow16(x)) == bits((_Float16)x));
    assert(pack16(f) == bits((_Float16)f));
    assert(copy_bits16(f) == bits((_Float16)f));
    float got = round16(f), want = (float)(_Float16)f;
    assert(!memcmp(&got, &want, 4));
}

int main(void) {
    const uint16_t init[] = {
        0x8000, 0, 1, 0x400, 0x3c00, 0x3c02, 0x3c01, 0x3c00, 0x7bff, 0x7c00,
        0x3555, 0xfc00, 0x7e00
    };
    assert(!memcmp(constants16, init, sizeof(init)));
    assert(layout16() == 2222);
    assert(to_int16(-3.75) == -3 && from_int16(2049) == 2048);
    assert(promote16(1, 0x1p-11) == 1.0f + 0x1p-11f);
    assert(send16(1.0006f) == (float)(_Float16)1.0006f);

    __fp16 buf[] = {7, 8, 9};
    assert(assign16(buf, 1.0006f) == (float)(__fp16)1.0006f);
    assert(buf[0] == 7 && buf[1] == (__fp16)1.0006f && buf[2] == 9);

    // Compare every binary16 encoding with GCC, including signaling NaNs.
    for (unsigned i = 0; i < 65536; ++i) {
        uint16_t u = i;
        _Float16 src[3] = {1, 0, 2}, dst[3] = {3, 0, 4};
        memcpy(src + 1, &u, 2);
        copy16(dst, src);
        assert(dst[0] == 3 && bits(dst[1]) == u && dst[2] == 4);
        float f = unpack16(u), ref = (float)src[1];
        double d = widen16(src[1]), refd = (double)src[1];
        assert(!memcmp(&f, &ref, 4) && !memcmp(&d, &refd, 8));
        // Force the reference conversion even when GCC can see the original half.
        volatile float input = ref;
        assert(pack16(input) == bits((_Float16)input));
    }

    // Values just above and below a half-way point round to that point
    // in binary32. A double-to-half conversion must retain the distinction.
    const double cases[] = {0., 0x1p-25, 0x1.0000000000001p-25, 0x1.8p-24,
        0x1.ffcp-15, 0x1.002p0, 0x1.0020000000001p0, 0x1.005ffffffffffp0,
        0x1.006p0, 65504., 65519., 65520., __builtin_inf(), __builtin_nan("")};
    for (unsigned i = 0; i < sizeof(cases) / sizeof(*cases); ++i) {
        check(cases[i]);
        check(-cases[i]);
    }
}
