#include <math.h>
#include <assert.h>
#include <fenv.h>
extern long by_double(double), by_float(float), explicit_round(double);
extern unsigned fp_get(void);
extern void fp_set(unsigned);
int main(void) {
    unsigned saved = fp_get();
    for (unsigned mode=0; mode<4; ++mode) {
        fp_set((saved & ~(3u<<22)) | mode<<22);
        assert(((fp_get()>>22)&3)==mode);
        for (int i=-8192; i<=8192; ++i) {
            double v=i/8.;
            assert(by_double(v)==lrint(v));
            assert(by_float(v)==lrintf(v));
            assert(explicit_round(v)==lrintf(v));
        }
        assert(!feclearexcept(FE_INEXACT));
        by_double(0.5);
        assert(fetestexcept(FE_INEXACT));
    }
    fp_set(saved);
    assert(fp_get()==saved);
}
