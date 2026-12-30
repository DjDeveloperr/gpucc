// Check both halves of each AAPCS64 argument and result without FP arithmetic.
#include <float.h>
#include <stdint.h>
#include <string.h>

_Static_assert(sizeof(long double)==16 && LDBL_MANT_DIG==113, "requires binary128");
extern long double direct(long double);
extern long double wrapped(long double);

static int check(uint64_t lo, uint64_t hi) {
    uint64_t input[]={lo,hi}, bits[2];
    long double x;
    memcpy(&x,input,sizeof x);
    long double a=direct(x), b=wrapped(x);
    memcpy(bits,&a,sizeof a);
    if (bits[0]!=lo || bits[1]!=(hi & INT64_MAX)) return 1;
    memcpy(bits,&b,sizeof b);
    return bits[0]!=lo || bits[1]!=(hi & INT64_MAX);
}

int main(void) {
    const uint64_t cases[][2]={
        {0,0}, {1,0}, {0,0x3fff000000000000}, // zero, least subnormal, one
        {UINT64_MAX,0x7ffeffffffffffff}, {0,0x7fff000000000000}, // largest finite, infinity
        {0xdeadbeef12345678,0x7fff800000000042}, // quiet NaN
        {1,0x7fff000000000000}, {0,0x7fff000000000001} // signaling NaNs
    };
    for (unsigned i=0;i<sizeof cases/sizeof *cases;++i)
        for (uint64_t sign=0;sign<2;++sign)
            if (check(cases[i][0],cases[i][1] | (sign<<63))) return 1;
    uint64_t state=7;
    for (unsigned i=0;i<4096;++i) {
        state=state*6364136223846793005ULL+1;
        if (check(state,state*0x9e3779b97f4a7c15ULL)) return 2;
    }
}
