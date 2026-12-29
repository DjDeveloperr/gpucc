#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CHECKED(name, A, B, R)                                              \
    do {                                                                    \
        extern int name(A, B, R *);                                         \
        R actual[3], expected[3];                                           \
        A a = left;                                                         \
        B b = right;                                                        \
        int x = __builtin_add_overflow(a, b, expected);                      \
        int y = __builtin_sub_overflow(a, b, expected + 1);                  \
        int z = __builtin_mul_overflow(a, b, expected + 2);                  \
        int flags = name(a, b, actual);                                     \
        if (flags != x + 2*y + 4*z || memcmp(actual, expected, sizeof(actual))) { \
            fprintf(stderr, #name "(%lx, %lx) flags %d expected %d\n",      \
                    left, right, flags, x + 2*y + 4*z);                     \
            return 1;                                                       \
        }                                                                   \
    } while (0)

static int test(unsigned long left, unsigned long right) {
    CHECKED(s64, long, long, long);
    CHECKED(u64, unsigned long, unsigned long, unsigned long);
    CHECKED(s32, int, int, int);
    CHECKED(u32, unsigned int, unsigned int, unsigned int);
    CHECKED(narrow8, long, unsigned long, signed char);
    CHECKED(narrow16, unsigned long, long, unsigned short);
    CHECKED(widen, short, unsigned int, long);
    CHECKED(mixed, long, unsigned long, unsigned long);
    CHECKED(mixed_signed, unsigned long, long, long);
    return 0;
}

extern int predicate_side_effects(int, int, unsigned *);
extern int predicate_fields(int, int);
int main(void) {
    unsigned calls = 0;
    if (!predicate_side_effects(127, 1, &calls) || calls != 1 ||
        predicate_side_effects(126, 1, &calls) || calls != 2) return 2;
    for (int a = -65; a <= 65; ++a) {
        for (int b = -65; b <= 65; ++b) {
            int flags = (a+b < 0 || a+b > 31) + 2 * (a-b < -32 || a-b > 31);
            if (predicate_fields(a, b) != flags) return 3;
        }
    }
    unsigned long values[] = {0, 1, -1, 2, -2, 127, 128, -128, 65535, 65536,
                              INT32_MAX, INT32_MIN, UINT32_MAX, INT64_MAX, INT64_MIN};
    for (unsigned i = 0; i < sizeof(values)/sizeof(*values); ++i)
        for (unsigned j = 0; j < sizeof(values)/sizeof(*values); ++j)
            if (test(values[i], values[j])) return 1;
    unsigned long a = 1, b = 2;
    for (int i = 0; i < 10000; ++i) {
        a = a * 6364136223846793005UL + 1;
        b = b * 214013 + 2531011;
        if (test(a, b)) return 1;
    }
    puts("checked arithmetic passed");
}
