#include <assert.h>
#include <fenv.h>
#include <math.h>
#include <stdint.h>

extern double up(double), down(double), toward_zero(double), current(double);
extern float up_f(float), down_f(float), toward_zero_f(float), current_f(float);
extern double minimum(double, double), maximum(double, double), with_sign(double, double);
extern float minimum_f(float, float), maximum_f(float, float), with_sign_f(float, float);
extern double fused(double, double, double), nested(double, double, int);
extern float fused_f(float, float, float), mixed(double, int, double);
extern double once(double (*)(int), double), exact_scale(void);
extern float exact_scale_f(void);
extern unsigned long to_u64(double);
extern unsigned to_u32(float);
extern long to_i64(float), to_i32_extended(double);
extern double from_u64(unsigned long), from_i32(int);
extern float from_u32(unsigned), from_i64(long);

static int seen[4];
static double next(int i) { ++seen[i]; return i + 0.5; }

int main(void) {
    assert(up(-1.25)==-1 && down(-1.25)==-2 && toward_zero(-1.75)==-1);
    assert(up_f(1.25f)==2 && down_f(1.25f)==1 && toward_zero_f(-1.75f)==-1);
    assert(signbit(up(-0.25)) && signbit(toward_zero_f(-0.75f)));
    assert(isinf(down(INFINITY)) && isnan(up_f(NAN)));
    assert(current(2.5)==2 && current_f(3.5f)==4);
    assert(fesetround(FE_DOWNWARD)==0);
    assert(feclearexcept(FE_INEXACT)==0);
    assert(current(-1.25)==-2 && current_f(1.75f)==1);
    assert(fetestexcept(FE_INEXACT));
    assert(fesetround(FE_TONEAREST)==0);
    assert(minimum(NAN, 3)==3 && maximum(4, NAN)==4);
    assert(minimum_f(1, NAN)==1 && maximum_f(NAN, 2)==2);
    assert(signbit(minimum(0.0, -0.0)) && !signbit(maximum_f(-0.0f, 0.0f)));
    union { double d; uint64_t u; } a = {.u=0x7ff0000000001234ULL};
    union { float f; uint32_t u; } b = {.u=0xff800123U};
    assert(feclearexcept(FE_INVALID)==0);
    a.d=with_sign(a.d, -0.0);
    b.f=with_sign_f(b.f, 0.0f);
    assert(a.u==0xfff0000000001234ULL && b.u==0x7f800123U);
    assert(!fetestexcept(FE_INVALID));

    // A separately rounded product would cancel to zero.
    assert(fused(1+0x1p-30, 1-0x1p-30, -1)==-0x1p-60);
    assert(fused_f(1+0x1p-15f, 1-0x1p-15f, -1)==-0x1p-30f);
    assert(nested(5, 3.75, 7)==5);
    assert(mixed(1+0x1p-30, 3, -3)==0);
    assert(once(next, 2)==6.5);
    assert(seen[1]==1 && seen[2]==1 && seen[3]==1);
    assert(exact_scale()==0x1.8p-11 && exact_scale_f()==-160);
    assert(to_u64(0x1.8p63)==0xc000000000000000UL && to_u32(0x1.8p31f)==0xc0000000U);
    assert(to_i64(-3.75f)==-3 && to_i32_extended(-123.75)==-123);
    assert(from_u64(0xc000000000000000UL)==0x1.8p63 && from_u32(0xc0000000U)==0x1.8p31f);
    assert(from_i32(-123)==-123 && from_i64(-0x100000000L)==-0x1p32f);
}
