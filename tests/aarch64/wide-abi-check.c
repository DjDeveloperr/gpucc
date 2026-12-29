#include <stdio.h>
typedef unsigned __int128 W;
typedef unsigned long U;

extern W combine(U, W, U, W, U, W, U);
extern W call_combine(W, W, W);
extern W mixed(int, W, long);
extern W extend(long);
extern W progression(W, W *);
typedef __int128 S;
extern void divide(W, W, W *);
extern W consume(int, ...);

W callback_wide(U h, W a, U m, W b, U g, W c, U t) {
    return (a + h) ^ (b - m) ^ (c * g + t);
}

int main(void) {
    W x = 0;
    for (int i = 0; i < 32768; ++i) {
        if (i == 1) x = ~(W)0;
        if (i == 2) x = ~(U)0;
        W b = (x >> 4) + ((W)i << 96), c = ~x * 3;
        W val = callback_wide(9, b, 11, c, 13, x, 15);
        if (combine(9, b, 11, c, 13, x, 15) != val) return 1;
        if (call_combine(x, b, c) != val) return 2;
        if (consume(9, b, 11ul, c, 13ul, x, 15ul) != val) return 3;
        if (mixed(0, x, -i) != (W)-i || mixed(1, x, -i) != x) return 4;
        if (extend(-i) != (W)-i) return 5;
        W got[7], want[] = {x, x+2, x+2, x, ~x, -x, !x};
        if (progression(x, got) != x) return 6;
        for (int j = 0; j < 7; ++j) {
            if (got[j] != want[j]) {
                fprintf(stderr, "case %d progression[%d] failed\n", i, j);
                return 7;
            }
        }
        W divisor = (b >> (i & 127)) | 1;
        if (i & 128) divisor = -divisor;
        if (x == ((W)1 << 127) && divisor == ~(W)0) divisor = 1;
        W result[4];
        divide(x, divisor, result);
        if (result[0] != x / divisor || result[1] != x % divisor ||
            (S)result[2] != (S)x / (S)divisor || (S)result[3] != (S)x % (S)divisor) {
            fprintf(stderr, "wide division failed at case %d\n", i);
            return 8;
        }
        x = (x ^ (x >> 61)) * 6364136223846793005ul + i + 1;
    }
    puts("ARM64 wide ABI passed");
}
