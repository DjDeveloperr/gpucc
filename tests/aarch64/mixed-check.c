#include <assert.h>
#include <stdio.h>
typedef unsigned long U;
extern long take_all(long, long, long, long, long, long, long, long, long, long, double, double, double,
                     double, double, double, double, double, double, double);
extern long call_all(long);
extern int over(U, U, U *), under(U, U, U *);
long abi(long a, long b, long c, long d, long e, long f, long g, long h, long i, long j, double k,
         double l, double m, double n, double o, double p, double q, double r, double s, double t) {
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j +
           (long)(k + 2 * l + 3 * m + 4 * n + 5 * o + 6 * p + 7 * q + 8 * r + 9 * s + 10 * t);
}
int main(void) {
    U a = 0, b = 2;
    for (long i = -1000; i < 1000; i++) {
        long z = take_all(1, 2, 3, 4, 5, 6, 7, 8, 9, i, 1., 2., 3., 4., 5., 6., 7., 8., 9., (double)i);
        assert(z == 570 + 20 * i);
        assert(call_all(i) == z + 7);
        a = a * 6364136223846793005UL + 1;
        b = b * 214013 + 2531011;
        U c, d;
        assert(over(a, b, &c) == __builtin_add_overflow(a, b, &d) && c == d);
        assert(under(a, b, &c) == __builtin_sub_overflow(a, b, &d) && c == d);
    }
    puts("PASS mixed GP + FP stack arguments and overflow");
}
