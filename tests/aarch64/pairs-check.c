#include <string.h>
extern unsigned long copy_pairs(char **, const char **, unsigned long);
int main(void) {
    _Alignas(16) char src[512], dst[512];
    for (unsigned i=0; i<512; ++i) src[i] = 1 + i%251;
    for (unsigned n=0; n<512; ++n) {
        const char *in = src;
        char *out = dst;
        memset(dst, 0, 512);
        unsigned copied = n & ~31u;
        if (copy_pairs(&out,&in,n) != n%32) return 1;
        if (out != dst+copied || in != src+copied) return 2;
        if (memcmp(src,dst,copied) || dst[copied]) return 3;
    }
    return 0;
}
