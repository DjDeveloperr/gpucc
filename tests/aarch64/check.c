#include <stdio.h>
#include <math.h>
#include <limits.h>
typedef unsigned long U;
extern int right_target;
extern void *caller_frame(void), *caller_return(void);
static __attribute__((noinline)) int frames(void) {
    void *fp = __builtin_frame_address(0);
    void *lr = __builtin_return_address(0);
    return caller_frame() == fp && caller_return() == lr;
}
extern int checked_signed(int), dynamic_sum(int, int *);
extern const unsigned char *checked_pointer(const unsigned char *, unsigned);
extern int pointer_side_effect(int *, int *);
extern int cast_operand(unsigned int);
extern unsigned long checked_min(unsigned long, unsigned long);
extern U ten(U, U, U, U, U, U, U, U, U, U), caller(U), indirect(U (*)(U), U);
extern U mix(U, U), bits(U), loop(const unsigned char *, int), frame(U);
extern long signed_ops(long, long), narrow(signed char, unsigned short, short, char);
extern int limits(long), compare(double, double);
extern double calc(float, double, int);
extern int is_nan_f(float), is_nan_d(double);
extern float widen_half(unsigned short);
U external = 71;
U callback(U a, U b, U c, U d, U e, U f, U g, U h, U i, U j) {
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j;
}
static U incr(U x) { return x + 1; }
#define CHECK(e)                                                                                        \
    do {                                                                                                \
        if (!(e)) {                                                                                     \
            fprintf(stderr, "failed at %d: %s\n", __LINE__, #e);                                        \
            return 1;                                                                                   \
        }                                                                                               \
    } while (0)
int main(void) {
    CHECK(right_target == 17);
    CHECK(frames());
    unsigned char buffer[16] = {0};
    CHECK(checked_pointer(buffer, 3) == buffer + 3);
    CHECK(checked_pointer(buffer, 11) == buffer + 7);
    int counter = 1;
    CHECK(!pointer_side_effect(&counter,&counter) && counter == 2);
    CHECK(pointer_side_effect(&counter,&counter) && counter == 3);
    CHECK(checked_min(7, 5) == 5 && checked_min(2, 3) == 2);
    CHECK(checked_signed(-7) == -7 && checked_signed(5) == 1);
    int calls = 0;
    CHECK(dynamic_sum(0, &calls) == 2 && calls == 0);
    CHECK(dynamic_sum(1, &calls) == 3 && calls == 1);
    CHECK(cast_operand(2) == 2 && cast_operand(20) == 4);
    CHECK(ten(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) == 385);
    CHECK(caller(11) == 537);
    CHECK(indirect(incr, 17) == 31);
    CHECK(narrow(-7, 65000, -37, 255) == 65211);
    CHECK(frame(42) == 89);
    CHECK(limits(LONG_MAX) == 3 && limits(4) == 2 && limits(-1) == 1);
    CHECK(calc(-3.5f, 20.25, -4) == -33.5);
    CHECK(is_nan_f(NAN) && !is_nan_f(-INFINITY));
    CHECK(is_nan_d(NAN) && !is_nan_d(1.0));
    CHECK(widen_half(0x3c00) == 1.0f && widen_half(0xc000) == -2.0f);
    double fp[] = {NAN, -INFINITY, -2.5, -0.0, 0.0, 3.25, INFINITY};
    for (int i = 0; i < 7; i++)
        for (int j = 0; j < 7; j++) {
            double a = fp[i], b = fp[j];
            CHECK(compare(a, b) ==
                  (a == b) + 2 * (a != b) + 4 * (a < b) + 8 * (a >= b) + 16 * (a > b) + 32 * (a <= b));
        }
    U a = 3, b = 7;
    for (int i = 0; i < 10000; i++) {
        a = a * 6364136223846793005UL + 1;
        b = (b * 214013 + 2531011) | 1;
        U v = (a ^ (b << 9)) * 0x9e3779b97f4a7c15UL;
        CHECK(mix(a, b) == ((v >> 23) ^ (v / b) ^ (v % b) ^ (a < b) ^ (a >= b)));
        long x = (long)a, y = (long)b;
        CHECK(signed_ops(x, y) == ((x / y) ^ (x % y) ^ (x >> 7) ^ (x < y)));
        CHECK(bits(a) == (__builtin_bswap64(a) ^ __builtin_popcountll(a) ^ (__builtin_clzll(a) * 128) ^
                          (__builtin_ctzll(a) * 32768)));
        U hash = 1;
        for (int j = 0; j < 8; j++)
            hash = hash * 31 + ((unsigned char *)&a)[j];
        CHECK(loop((unsigned char *)&a, 8) == hash);
    }
    puts("AArch64 scalar ABI and arithmetic passed");
}
