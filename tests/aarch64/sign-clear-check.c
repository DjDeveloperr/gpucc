#include <stdint.h>
#include <string.h>

extern double magnitude(double), signed_mask(double), narrow_mask(double);
extern float magnitude32(float);

static int check(uint64_t bits, uint32_t word) {
    double x, y;
    float f;
    uint64_t result;
    uint32_t small;
    memcpy(&x,&bits,sizeof x);
    memcpy(&f,&word,sizeof f);
    f=magnitude32(f);
    memcpy(&small,&f,sizeof small);
    if (small!=(word & INT32_MAX)) return 1;
    y=magnitude(x);
    memcpy(&result,&y,sizeof result);
    if (result!=(bits & INT64_MAX)) return 2;
    y=signed_mask(x);
    memcpy(&result,&y,sizeof result);
    if (result) return 3;
    y=narrow_mask(x);
    memcpy(&result,&y,sizeof result);
    return result!=(bits & INT32_MAX) ? 4 : 0;
}

int main(void) {
    // Include both signs of zero, subnormals, finite values, infinities
    // and quiet/signaling NaNs. Compare payloads without FP arithmetic.
    const struct { uint64_t bits; uint32_t word; } cases[]={
        {0,0}, {1,1}, {0x3ff0000000000000,0x3f800000},
        {0x7fefffffffffffff,0x7f7fffff}, {0x7ff0000000000000,0x7f800000},
        {0x7ff8000056781234,0x7fc01234}, {0x7ff0000000000042,0x7f800042}
    };
    for (unsigned i=0;i<sizeof cases/sizeof *cases;++i)
        for (unsigned s=0;s<2;++s) {
            int rc=check(cases[i].bits | ((uint64_t)s<<63),cases[i].word | (s<<31));
            if (rc) return rc;
        }
    uint64_t state=17;
    for (unsigned i=0;i<4096;++i) {
        state=6364136223846793005ULL*state+1;
        int rc=check(state,state>>32);
        if (rc) return rc;
    }
}
