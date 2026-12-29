// These must not collapse into a simple count of the original input.
unsigned calls;
unsigned fallback(unsigned x) { return x ? __builtin_clz(x) : 17; }
unsigned shifted(unsigned x) { return __builtin_ctz(x | 2); }
static inline int length(unsigned x) {
    ++calls;
    return x ? 32 - __builtin_clz(x) : 0;
}
unsigned counted(unsigned x) { return 32 - length(x); }
