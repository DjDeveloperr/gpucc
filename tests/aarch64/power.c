#define REDUCE(name, seed, bit) \
unsigned long name(unsigned long factor, unsigned mask) { \
    unsigned long acc = seed; \
    while (mask) { \
        if (mask & bit) acc *= factor; \
        mask >>= 1; \
        factor *= factor; \
    } \
    return acc; \
}

REDUCE(power, 1, 1)
REDUCE(scaled, 19, 1)
REDUCE(second_bit, 1, 2)
