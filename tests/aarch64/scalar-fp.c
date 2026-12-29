extern double ceil(double);
extern double floor(double);
extern double trunc(double);
extern double rint(double);
extern float ceilf(float);
extern float floorf(float);
extern float truncf(float);
extern float rintf(float);
extern double copysign(double, double);
extern double fmin(double, double);
extern double fmax(double, double);
extern float copysignf(float, float);
extern float fminf(float, float);
extern float fmaxf(float, float);
extern double fma(double, double, double);
extern double ldexp(double, int);
extern float fmaf(float, float, float);
extern float ldexpf(float, int);

double up(double x) { return ceil(x); }
double down(double x) { return floor(x); }
double toward_zero(double x) { return trunc(x); }
double current(double x) { return rint(x); }
float up_f(float x) { return ceilf(x); }
float down_f(float x) { return floorf(x); }
float toward_zero_f(float x) { return truncf(x); }
float current_f(float x) { return rintf(x); }
double minimum(double x, double y) { return fmin(x, y); }
double maximum(double x, double y) { return fmax(x, y); }
float minimum_f(float x, float y) { return fminf(x, y); }
float maximum_f(float x, float y) { return fmaxf(x, y); }
double with_sign(double x, double y) { return copysign(x, y); }
float with_sign_f(float x, float y) { return copysignf(x, y); }
double fused(double x, double y, double z) { return fma(x, y, z); }
float fused_f(float x, float y, float z) { return fmaf(x, y, z); }
double nested(double x, double y, int z) {
    return __builtin_fma(fmin(x, 4.0), __builtin_floor(y), __builtin_copysign(z, -0.0));
}
float mixed(double x, int y, double z) { return __builtin_fmaf(x, y, z); }
double once(double (*next)(int), double x) {
    return fma(x, next(1), fmax(next(2), next(3)));
}
double exact_scale(void) { return ldexp(1.5, -11); }
float exact_scale_f(void) { return ldexpf(-1.25f, 7); }
unsigned long to_u64(double x) { return (unsigned long)x; }
unsigned to_u32(float x) { return (unsigned)x; }
long to_i64(float x) { return (long)x; }
long to_i32_extended(double x) { return (int)x; }
double from_u64(unsigned long x) { return (double)x; }
float from_u32(unsigned x) { return (float)x; }
double from_i32(int x) { return (double)x; }
float from_i64(long x) { return (float)x; }
