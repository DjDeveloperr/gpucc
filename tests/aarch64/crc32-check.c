#include <stdint.h>
#include <assert.h>
extern uint32_t crc32_all(uint32_t,uint64_t), crc32c_all(uint32_t,uint64_t);
static uint32_t reference(uint32_t seed,uint64_t x,uint32_t poly) {
    for (unsigned bits=8; bits<=64; bits*=2) {
        uint64_t v=x;
        for (unsigned b=0; b<bits; ++b) {
            seed=(seed>>1)^(((seed^v)&1) ? poly : 0);
            v>>=1;
        }
    }
    return seed;
}
int main(void) {
    uint64_t x=1;
    for (int i=0; i<65536; ++i) {
        x=x*6364136223846793005ULL+1;
        uint32_t s=x>>32;
        assert(crc32_all(s,x)==reference(s,x,0xedb88320));
        assert(crc32c_all(s,x)==reference(s,x,0x82f63b78));
    }
}
