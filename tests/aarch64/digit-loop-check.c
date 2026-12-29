#include <stdint.h>
#include <stdio.h>

#ifdef KERNEL_OBJECT
extern unsigned long int_sqrt(unsigned long);
#define root int_sqrt
#else
extern unsigned long root(unsigned long), other(unsigned long), strict(unsigned long);

// Start at the highest power of four and walk down to the input range.
static uint64_t reference(uint64_t x, int strict_cmp)
{
    if (x <= (strict_cmp ? 1 : 7)) return x;
    uint64_t y = 0, m = UINT64_C(1) << 62;
    while (m > x) m >>= 2;
    while (m) {
        uint64_t trial = y + m;
        y >>= strict_cmp ? 1 : 2;
        if (x > trial || (!strict_cmp && x == trial)) {
            y += m;
            x -= trial;
        }
        m >>= strict_cmp ? 2 : 3;
    }
    return y;
}
#endif

static int check(uint64_t x)
{
    uint64_t y = root(x);
    if (y > UINT32_MAX || y*y > x || x-y*y > 2*y) return 1;
#ifndef KERNEL_OBJECT
    if (other(x) != reference(x, 0)) return 2;
    if (strict(x) != reference(x, 1)) return 3;
#endif
    return 0;
}

int main(void)
{
    uint64_t state = 17;
    for (unsigned i = 0; i < 262144; ++i) {
        state = state * UINT64_C(6364136223846793005) + 1;
        uint64_t a = state >> 32;
        uint64_t x = i < 65536 ? i : i < 131072 ? a*a + (i%3) - 1 : state;
        int result = check(x);
        if (result) {
            fprintf(stderr, "case %d failed on %#lx\n", result, (unsigned long)x);
            return result;
        }
    }
    if (check(UINT64_MAX) || check(UINT64_C(1)<<63)) return 4;
    puts("Digit loops passed on 262146 inputs");
    return 0;
}
