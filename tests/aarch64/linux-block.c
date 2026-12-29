// Compare kernel block codecs with the original toolchain inside an EL1 guest.
typedef unsigned long size;
typedef unsigned char byte;
#define PAIR(fn, args) extern int fn args, ref_##fn args
#ifdef TEST_LZO
#define COMPRESS (const byte *, size, byte *, size *, void *)
PAIR(lzo1x_1_compress, COMPRESS);
PAIR(lzo1x_1_compress_safe, COMPRESS);
PAIR(lzorle1x_1_compress, COMPRESS);
PAIR(lzorle1x_1_compress_safe, COMPRESS);
PAIR(lzo1x_decompress_safe, (const byte *, size, byte *, size *));
typedef int (*encoder) COMPRESS;
static const encoder codecs[][2] = {
    {ref_lzo1x_1_compress, lzo1x_1_compress},
    {ref_lzo1x_1_compress_safe, lzo1x_1_compress_safe},
    {ref_lzorle1x_1_compress, lzorle1x_1_compress},
    {ref_lzorle1x_1_compress_safe, lzorle1x_1_compress_safe}
};
#elif defined(TEST_LZ4)
PAIR(LZ4_compress_fast, (const char *, char *, int, int, int, void *));
PAIR(LZ4_decompress_safe, (const char *, char *, int, int));
#else
#error Choose a codec
#endif

void *memcpy(void *dst, const void *src, size n) {
    for (size i=0; i<n; ++i) ((byte *)dst)[i]=((const byte *)src)[i];
    return dst;
}
void *memmove(void *dst, const void *src, size n) {
    if ((size)dst <= (size)src) return memcpy(dst,src,n);
    while (n) {
        --n;
        ((byte *)dst)[n]=((const byte *)src)[n];
    }
    return dst;
}
void *memset(void *dst, int value, size n) {
    for (size i=0; i<n; ++i) ((byte *)dst)[i]=value;
    return dst;
}

enum { capacity = 8192 };
static size work[2][4096];
static byte input[capacity], packed[2][capacity], decoded[2][capacity];

static const char *check(unsigned n, unsigned mode) {
    size a=capacity, b=capacity;
    memset(work,0,sizeof work);
    memset(packed[0],0x55,capacity);
    memset(packed[1],0xaa,capacity);
#ifdef TEST_LZO
    if (codecs[mode][0](input,n,packed[0],&a,work[0])) return "reference encode";
    if (codecs[mode][1](input,n,packed[1],&b,work[1])) return "gpu encode";
#else
    int acceleration=1<<mode;
    a=ref_LZ4_compress_fast((char *)input,(char *)packed[0],n,capacity,acceleration,work[0]);
    b=LZ4_compress_fast((char *)input,(char *)packed[1],n,capacity,acceleration,work[1]);
#endif
    if (!a || a>capacity || a!=b) return "compressed length";
    for (size i=0; i<a; ++i)
        if (packed[0][i]!=packed[1][i]) return "compressed bytes";
    memset(decoded[0],0x55,capacity);
    memset(decoded[1],0xaa,capacity);
#ifdef TEST_LZO
    size x=n, y=n;
    if (ref_lzo1x_decompress_safe(packed[0],a,decoded[0],&x)) return "reference decode";
    if (lzo1x_decompress_safe(packed[1],b,decoded[1],&y)) return "gpu decode";
#else
    int x=ref_LZ4_decompress_safe((char *)packed[0],(char *)decoded[0],a,n);
    int y=LZ4_decompress_safe((char *)packed[1],(char *)decoded[1],b,n);
#endif
    if (x!=n || y!=n) return "decoded length";
    for (unsigned i=0; i<n; ++i)
        if (decoded[0][i]!=input[i] || decoded[1][i]!=input[i]) return "decoded bytes";
    if (decoded[0][n]!=0x55 || decoded[1][n]!=0xaa) return "decode guard";
    return 0;
}

const char *compare(void) {
    const unsigned lengths[]={0,1,3,4,12,16,17,31,64,255,512,1024,2048,4096};
    unsigned state=17;
    for (unsigned pattern=0; pattern<3; ++pattern) {
        for (unsigned i=0; i<sizeof input; ++i) {
            state=state*1664525u+1013904223u;
            input[i]=pattern==0 ? 0 : pattern==1 ? i%29 : state>>24;
        }
        for (unsigned mode=0; mode<4; ++mode)
            for (unsigned i=0; i<sizeof lengths/sizeof lengths[0]; ++i) {
                const char *error=check(lengths[i],mode);
                if (error) return error;
            }
    }
    return 0;
}
