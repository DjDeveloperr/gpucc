typedef unsigned long U;
extern long abi(long, long, long, long, long, long, long, long, long, long, double, double, double,
                double, double, double, double, double, double, double);
long call_all(long i) {
    return 7 + abi(1, 2, 3, 4, 5, 6, 7, 8, 9, i, 1., 2., 3., 4., 5., 6., 7., 8., 9., (double)i);
}
long take_all(long a, long b, long c, long d, long e, long f, long g, long h, long i, long j, double k,
              double l, double m, double n, double o, double p, double q, double r, double s, double t) {
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j +
           (long)(k + 2 * l + 3 * m + 4 * n + 5 * o + 6 * p + 7 * q + 8 * r + 9 * s + 10 * t);
}
int over(U a, U b, U *p) { return __builtin_add_overflow(a, b, p); }
int under(U a, U b, U *p) { return __builtin_sub_overflow(a, b, p); }
