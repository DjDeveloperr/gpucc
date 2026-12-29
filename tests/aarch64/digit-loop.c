static inline unsigned high_bit(unsigned long value)
{
    return sizeof(value)*8 - 1 - __builtin_clzl(value);
}

#define DIGITS(name, small, scale, step, condition) \
unsigned long name(unsigned long rest) { \
    unsigned long trial, mask, sum = 0; \
    if (rest <= small) return rest; \
    mask = 1UL << (high_bit(rest) & ~1UL); \
    while (mask != 0) { \
        trial = sum + mask; \
        sum >>= scale; \
        if (rest condition trial) { \
            rest -= trial; \
            sum += mask; \
        } \
        mask >>= step; \
    } \
    return sum; \
}

DIGITS(root, 1, 1, 2, >=)
DIGITS(other, 7, 2, 3, >=)
DIGITS(strict, 1, 1, 2, >)
