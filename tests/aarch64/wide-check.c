#include <stdio.h>
typedef unsigned long U;
extern void wide(U, U, U, U, unsigned, U *);
extern void reference(U, U, U, U, unsigned, U *);

static U next(void) {
    static U x = 0xbaf0109876543210ul;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return x;
}

int main(void) {
    for (unsigned i = 0; i < 65536; ++i) {
        U a = next(), b = next(), c = next(), d = next();
        switch ((i >> 7) & 7) {
        case 0: c = a; d = b; break;
        case 1: c = a; break;
        case 2: a = c = 0; break;
        case 3: a = b = c = d = ~0ul; break;
        case 4: a = c = 1ul << 63; b = 0; d = 1; break;
        }
        U expected[15], got[15] = {0};
        reference(a, b, c, d, i & 127, expected);
        wide(a, b, c, d, i & 127, got);
        for (int j = 0; j < 15; ++j) {
            if (expected[j] != got[j]) {
                fprintf(stderr, "wide[%d] case %u expected %lx got %lx\n", j, i, expected[j], got[j]);
                return 1;
            }
        }
    }
    puts("ARM64 wide arithmetic passed");
}
