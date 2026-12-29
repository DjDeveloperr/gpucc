// Also compile this file with the reference compiler to check both the wrapped
// destination and the overflow bit. Keep every operand a runtime value.
#define CHECKED(name, A, B, R)                                          \
    int name(A a, B b, R *r) {                                          \
        int x = __builtin_add_overflow(a, b, r);                         \
        int y = __builtin_sub_overflow(a, b, r + 1);                     \
        int z = __builtin_mul_overflow(a, b, r + 2);                     \
        int px = __builtin_add_overflow_p(a, b, (R)0);                   \
        int py = __builtin_sub_overflow_p(a, b, (R)0);                   \
        int pz = __builtin_mul_overflow_p(a, b, (R)0);                   \
        if (px != x || py != y || pz != z) return -1;                   \
        return x + 2 * y + 4 * z;                                       \
    }

CHECKED(s64, long, long, long)
CHECKED(u64, unsigned long, unsigned long, unsigned long)
CHECKED(s32, int, int, int)
CHECKED(u32, unsigned int, unsigned int, unsigned int)
CHECKED(narrow8, long, unsigned long, signed char)
CHECKED(narrow16, unsigned long, long, unsigned short)
CHECKED(widen, short, unsigned int, long)
CHECKED(mixed, long, unsigned long, unsigned long)
CHECKED(mixed_signed, unsigned long, long, long)

int predicate_side_effects(int a, int b, unsigned *calls) {
    return __builtin_add_overflow_p(a, b, (signed char)(*calls)++);
}
struct widths { unsigned u:5; signed s:6; };
int predicate_fields(int a, int b) {
    struct widths w = {0};
    return __builtin_add_overflow_p(a, b, w.u) + 2 * __builtin_sub_overflow_p(a, b, w.s);
}
