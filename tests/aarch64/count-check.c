#include <stdint.h>

extern unsigned leading32(unsigned), leading64(unsigned long);
extern unsigned trailing32(unsigned), trailing64(unsigned long), extended(int);
extern unsigned fallback(unsigned), shifted(unsigned), counted(unsigned);
extern unsigned calls;

static int check(uint64_t x) {
    unsigned w = x;
    if (leading32(w) != (w ? __builtin_clz(w) : 32)) return 1;
    if (leading64(x) != (x ? __builtin_clzl(x) : 64)) return 2;
    if (w && trailing32(w) != __builtin_ctz(w)) return 3;
    if (x && trailing64(x) != __builtin_ctzl(x)) return 4;
    if (w && extended((int)w) != __builtin_ctz(w)) return 5;
    if (fallback(w) != (w ? __builtin_clz(w) : 17)) return 6;
    if (shifted(w) != __builtin_ctz(w | 2)) return 7;
    unsigned before = calls;
    if (counted(w) != (w ? __builtin_clz(w) : 32) || calls != before + 1) return 8;
    return 0;
}

int main(void) {
    if (check(0) || check(UINT64_MAX)) return 9;
    for (unsigned i = 0; i < 64; ++i)
        if (check(UINT64_C(1) << i) || check(~(UINT64_C(1) << i))) return 10;
    uint64_t state = 42;
    for (unsigned i = 0; i < 65536; ++i) {
        state = state * UINT64_C(6364136223846793005) + 1;
        int error = check(state);
        if (error) return error;
    }
    return 0;
}
