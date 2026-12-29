#include <assert.h>
#include <stdint.h>

unsigned long read_ctr(void);
void clean(void *);
long publish8(signed char *, long), publish16(short *, long);
long publish32(int *, long), publish64(long *, long);
unsigned relaxed(unsigned *, unsigned);

int main(void) {
    unsigned long ctr;
    __asm__("mrs %0, ctr_el0" : "=r"(ctr));
    assert(read_ctr() == ctr);
    _Alignas(128) unsigned data[64] = {0};
    clean(data);
    for (long v = -68931; v < 68931; v += 97) {
        signed char a;
        short b;
        int c;
        long d;
        assert(publish8(&a, v) == (signed char)v && a == (signed char)v);
        assert(publish16(&b, v) == (short)v && b == (short)v);
        assert(publish32(&c, v) == v && c == v);
        assert(publish64(&d, v * 0x100000001L) == v * 0x100000001L && d == v * 0x100000001L);
        assert(relaxed(data, v) == (unsigned)v && data[0] == (unsigned)v);
    }
}
