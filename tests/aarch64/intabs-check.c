// Independent AAPCS64 caller. Unsigned subtraction avoids signed overflow
// in the oracle, even for the machine result at the most negative input.
#include <stdint.h>
#include <string.h>

typedef unsigned __int128 bits;
extern __int128 direct(__int128);
extern __int128 wrapped(__int128);

static int check(uint64_t lo, uint64_t hi) {
    bits u=((bits)hi<<64) | lo;
    bits expected=hi>>63 ? 0-u : u;
    __int128 x;
    memcpy(&x,&u,sizeof x);
    return (bits)direct(x)!=expected || (bits)wrapped(x)!=expected;
}

int main(void) {
    // Cross both signs with zero and nonzero low halves. Negating a
    // nonzero low half must subtract one more from the upper half.
    const uint64_t limbs[]={0,1,2,INT64_MAX,1ULL<<63,(1ULL<<63)+1,UINT64_MAX-1,UINT64_MAX};
    for (unsigned i=0;i<sizeof limbs/sizeof *limbs;++i)
        for (unsigned j=0;j<sizeof limbs/sizeof *limbs;++j)
            if (check(limbs[i],limbs[j])) return 1;
    uint64_t state=7;
    for (unsigned i=0;i<4096;++i) {
        state=state*6364136223846793005ULL+1;
        if (check(state,state*0x9e3779b97f4a7c15ULL)) return 2;
    }
}
