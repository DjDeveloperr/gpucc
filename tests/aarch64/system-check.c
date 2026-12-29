#include <assert.h>
#define CHECK(name,type) do { \
    extern type load_##name(type *); \
    extern void store_##name(type *, type); \
    type a[3] = {11,22,33}; \
    store_##name(&a[1], (type)x); \
    assert(a[0]==11 && a[1]==(type)x && a[2]==33); \
    assert(load_##name(&a[1])==(type)x); \
} while (0)
extern void relax(void);
extern unsigned long read_tls(void);
extern unsigned long read_tls_numeric(void);
int main(void) {
    unsigned long tls;
    __asm__("mrs %0, tpidr_el0" : "=r"(tls));
    assert(tls && tls==read_tls() && tls==read_tls_numeric());
    relax();
    for (unsigned long i=0; i<65536; ++i) {
        unsigned long x=i*0x123456789abcUL;
        CHECK(byte,unsigned char);
        CHECK(half,unsigned short);
        CHECK(word,unsigned);
        CHECK(wide,unsigned long);
    }
}
