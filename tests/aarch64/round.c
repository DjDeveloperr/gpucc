extern long lrint(double);
extern long lrintf(float);
long by_float(float x) { return lrintf(x); }
long by_double(double x) { return lrint(x); }
long explicit_round(double x) { return __builtin_lrintf(x); }
unsigned fp_get(void) { return __builtin_aarch64_get_fpcr(); }
void fp_set(unsigned x) { __builtin_aarch64_set_fpcr(x); }
