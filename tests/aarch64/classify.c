int classify32(float f) {
    return !!__builtin_signbitf(f) | (!!__builtin_isnormal(f) << 1) |
           (!!__builtin_isfinite(f) << 2) | (!!__builtin_signbit(f) << 3) |
           (!!__builtin_signbitl(f) << 4);
}
int classify64(double f) {
    return !!__builtin_signbit(f) | (!!__builtin_isnormal(f) << 1) |
           (!!__builtin_isfinite(f) << 2) | (!!__builtin_signbitl(f) << 3);
}
int classify_next(float *a) {
    int i = 0;
    int sign = !!__builtin_signbitf(a[i++]);
    int normal = !!__builtin_isnormal(a[i++]);
    int finite = !!__builtin_isfinite(a[i++]);
    return sign + normal + finite + 10 * i;
}
int infinity32(float x) { return __builtin_isinf_sign(x); }
int infinity64(double x) { return __builtin_isinf_sign(x); }
int infinite32(float x) { return !!__builtin_isinf(x); }
int infinite64(double x) { return !!__builtin_isinf(x); }
int infinity_next(double *a) {
    int i = 0;
    int value = __builtin_isinf_sign(a[i++]);
    return value + 10 * i;
}
int category32(float f) { return __builtin_fpclassify(-31, 19, 0, 11, 42, f); }
int category64(double d) { return __builtin_fpclassify(0, 1, 4, 3, 2, d); }
int category_next(double *a, int *counts) {
    int i = 0;
    int value = __builtin_fpclassify(++counts[0], ++counts[1], ++counts[2],
                                     ++counts[3], ++counts[4], a[i++]);
    return value + 10 * i;
}
