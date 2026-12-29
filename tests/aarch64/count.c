static inline unsigned low(unsigned long x) { return __builtin_ctzl(x); }
static inline int last(unsigned x) { return x ? sizeof(x)*8-__builtin_clz(x) : 0; }
static inline unsigned high(unsigned long x) { return 63 - __builtin_clzl(x); }
static inline int length(unsigned long x) {
    if (!x) return 0;
    return high(x) + 1;
}
unsigned leading32(unsigned x) { return 32 - last(x); }
unsigned leading64(unsigned long x) { return 64 - length(x); }
unsigned trailing32(unsigned x) { return __builtin_ctz(x); }
unsigned trailing64(unsigned long x) { return low(x); }
unsigned extended(int x) { return low(x); }
