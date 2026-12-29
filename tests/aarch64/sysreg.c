long request(void *p, unsigned long count, unsigned opts, long number) {
    register void *buffer asm("x0") = p;
    register unsigned long len asm("x1") = count;
    register unsigned flags asm("x2") = opts;
    register long nr asm("x8") = number;
    register long ret asm("x0");
    asm volatile("       svc #0\n"
                 : "=r" (ret)
                 : "r" (buffer), "r" (len), "r" (flags), "r" (nr)
                 : "memory");
    return ret;
}
unsigned reverse32(unsigned x) {
    asm ("rbit %w0, %w1" : "=r" (x) : "r" (x));
    return x;
}
unsigned long reverse64(unsigned long x) {
    asm ("rbit %x0, %x1" : "=r" (x) : "r" (x));
    return x;
}
void barriers(void) {
    asm volatile("dmb " "ishld" : : : "memory");
    asm volatile("dmb ishst" : : : "memory");
    asm volatile("dmb ish" : : : "memory");
    asm volatile("hint #20" : : : "memory");
}
