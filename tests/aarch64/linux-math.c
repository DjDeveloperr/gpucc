// Freestanding oracle for the arm64 Linux math library. The driver links
// both sets of functions and compares members rather than ABI padding.
typedef unsigned long word;
typedef unsigned long long u64;
typedef unsigned int u32;
typedef unsigned char u8;
typedef unsigned __int128 u128;

struct reciprocal { u32 m; u8 sh1, sh2; };
struct advanced { u32 m; u8 sh, exp; _Bool wide; };
#define PAIR(type, name, args) extern type name args, ref_##name args
PAIR(u32, iter_div_u64_rem, (u64, u32, u64 *));
PAIR(u64, mul_u64_add_u64_div_u64, (u64, u64, u64, u64));
PAIR(word, gcd, (word, word));
PAIR(word, lcm, (word, word));
PAIR(word, lcm_not_zero, (word, word));
PAIR(u32, intlog2, (u32));
PAIR(u32, intlog10, (u32));
PAIR(u64, int_pow, (u64, u32));
PAIR(word, int_sqrt, (word));
PAIR(struct reciprocal, reciprocal_value, (u32));
PAIR(struct advanced, reciprocal_value_adv, (u32, u8));
PAIR(void, rational_best_approximation, (word, word, word, word, word *, word *));

static word next(void) {
    static word state = 0xd48c6022af5e3b19ul;
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static const char *check(word x, word y, u32 i) {
    u32 d = (u32)y | 1;
    u64 n = (x & 63) * d + (y % d), a = 0, b = 0;
    u32 q = iter_div_u64_rem(n, d, &a);
    if (q != ref_iter_div_u64_rem(n, d, &b) || a != b || q != n/d || a != n%d)
        return "iter_div_u64_rem";
    word den = x | y | 1;
    u128 num = (u128)x*y + i;
    u64 mul = mul_u64_add_u64_div_u64(x, y, i, den);
    if (mul != ref_mul_u64_add_u64_div_u64(x, y, i, den) || mul != num/den)
        return "mul_u64_add_u64_div_u64";
    if (gcd(x,y) != ref_gcd(x,y)) return "gcd";
    if (lcm(x,y) != ref_lcm(x,y) || lcm_not_zero(x,y) != ref_lcm_not_zero(x,y))
        return "lcm";
    if (intlog2(d) != ref_intlog2(d) || intlog10(d) != ref_intlog10(d))
        return "int_log";
    if (int_pow(x,i%65) != ref_int_pow(x,i%65)) return "int_pow";
    word root = int_sqrt(x);
    if (root != ref_int_sqrt(x) || (u128)root*root > x || (u128)(root+1)*(root+1) <= x)
        return "int_sqrt";
    struct reciprocal r = reciprocal_value(d), s = ref_reciprocal_value(d);
    if (r.m != s.m || r.sh1 != s.sh1 || r.sh2 != s.sh2) return "reciprocal_value";
    d = (d >> 1) | 1;
    struct advanced v = reciprocal_value_adv(d,32), w = ref_reciprocal_value_adv(d,32);
    if (v.m != w.m || v.sh != w.sh || v.exp != w.exp || v.wide != w.wide)
        return "reciprocal_value_adv";
    word p, t, u, z;
    rational_best_approximation(x >> 8, (y >> 8) | 1, 12345, 54321, &p, &t);
    ref_rational_best_approximation(x >> 8, (y >> 8) | 1, 12345, 54321, &u, &z);
    if (p != u || t != z) return "rational_best_approximation";
    return 0;
}

const char *compare(void) {
    for (unsigned i=0; i<65536; ++i) {
        word x = next(), y = next();
        if (i < 4) { x=i&1; y=i>>1; }
        else if (i < 68) x = 1ul << (i-4);
        else if (i < 132) x = (1ul << (i-68)) - 1;
        else if (i == 132) x = y = ~0ul;
        const char *failure = check(x,y,i);
        if (failure) return failure;
    }
    return 0;
}
