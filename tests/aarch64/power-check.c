#include <stdint.h>
#include <stdio.h>
#ifdef KERNEL_OBJECT
extern uint64_t int_pow(uint64_t, unsigned);
#define power int_pow
#else
extern uint64_t power(uint64_t, unsigned);
extern uint64_t scaled(uint64_t, unsigned);
extern uint64_t second_bit(uint64_t, unsigned);
#endif

// Process the exponent most-significant bit first, squaring the
// accumulated product. Unsigned arithmetic wraps at the target width.
static uint64_t expected(uint64_t x, unsigned n)
{
    uint64_t y = 1;
    for (unsigned bit = 1u << 31; bit; bit >>= 1) {
        y *= y;
        if (n & bit) y *= x;
    }
    return y;
}

int main(void)
{
    uint64_t state = 1;
    for (unsigned i = 0; i < 131072; ++i) {
        state = state * UINT64_C(6364136223846793005) + 1;
        uint64_t x = i < 4096 ? i / 64 : state;
        unsigned n = i < 4096 ? i % 64 : (unsigned)(state >> 32);
        uint64_t result = expected(x, n);
        if (power(x, n) != result) return 1;
#ifndef KERNEL_OBJECT
        if (scaled(x, n) != result * 19) return 2;
        if (second_bit(x, n) != expected(x, n >> 1)) return 3;
#endif
    }
    if (power(UINT64_MAX, UINT32_MAX) != UINT64_MAX) return 4;
    puts("Unsigned powers passed on 131073 inputs");
}
