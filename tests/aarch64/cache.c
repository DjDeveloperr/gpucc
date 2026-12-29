unsigned long read_ctr(void) {
    unsigned long value;
    __asm__("mrs\t%x0, ctr_el0" : "=r"(value));
    return value;
}
void clean(void *p) {
    __asm__ volatile("dc cvac, %0" :: "r"(p) : "memory");
    __asm__ volatile("dc civac, %0" :: "r"(p) : "memory");
    __asm__ volatile("dsb sy" ::: "memory");
}

#define ACCESS(num, type) \
    long publish##num(type *p, long value) { \
        __atomic_store_n(p, value, 3); \
        return __atomic_load_n(p, 2); \
    }
ACCESS(8, signed char)
ACCESS(16, short)
ACCESS(32, int)
ACCESS(64, long)
unsigned relaxed(unsigned *p, unsigned v) {
    __atomic_store_n(p, v, 0);
    return __atomic_load_n(p, 0);
}
