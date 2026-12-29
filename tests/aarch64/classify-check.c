#include <stdint.h>
#include <string.h>

extern int classify32(float), classify64(double), classify_next(float *);

extern int infinity32(float), infinity64(double), infinite32(float), infinite64(double);
extern int infinity_next(double *);
extern int category32(float), category64(double), category_next(double *, int *);

static int check(uint32_t u, uint64_t v) {
    float f;
    double d;
    memcpy(&f, &u, sizeof f);
    memcpy(&d, &v, sizeof d);
    int small = !!__builtin_signbitf(f) | (!!__builtin_isnormal(f) << 1) |
                (!!__builtin_isfinite(f) << 2) | (!!__builtin_signbit(f) << 3) |
           (!!__builtin_signbitl(f) << 4);
    int large = !!__builtin_signbit(d) | (!!__builtin_isnormal(d) << 1) |
                (!!__builtin_isfinite(d) << 2) | (!!__builtin_signbitl(d) << 3);
    return category32(f) != __builtin_fpclassify(-31, 19, 0, 11, 42, f) ||
           category64(d) != __builtin_fpclassify(0, 1, 4, 3, 2, d) ||
           classify32(f) != small || classify64(d) != large ||
           infinity32(f) != __builtin_isinf_sign(f) || infinity64(d) != __builtin_isinf_sign(d) ||
           infinite32(f) != !!__builtin_isinf(f) || infinite64(d) != !!__builtin_isinf(d);
}
int main(void) {
    const uint32_t u[] = {0, 1, 0x7fffff, 0x800000, 0x7f7fffff, 0x7f800000, 0x7f800001, 0x7fc00000};
    const uint64_t v[] = {0, 1, 0xfffffffffffff, 0x10000000000000, 0x7fefffffffffffff,
                          0x7ff0000000000000, 0x7ff0000000000001, 0x7ff8000000000000};
    for (unsigned i = 0; i < sizeof u / sizeof *u; ++i)
        if (check(u[i], v[i]) || check(u[i] | 1U<<31, v[i] | 1ULL<<63)) return i + 1;
    uint64_t x = 42;
    for (int i = 0; i < 65536; ++i) {
        x = x * 6364136223846793005ULL + 1;
        if (check(x >> 32, x)) return 9;
    }
    double infinities[] = {-__builtin_inf(), __builtin_inf()};
    int counts[5] = {0};
    if (category_next(infinities, counts) != 11 || counts[1]!=1 ||
        counts[0] || counts[2] || counts[3] || counts[4]) return 12;
    if (infinity_next(infinities) != 9) return 11;
    float a[] = {-0.0f, 1.0f, 0.0f};
    return classify_next(a) != 33 ? 10 : 0;
}
