#if !defined(__aarch64__) || defined(__x86_64__) || !defined(__AARCH64EL__)
int wrong_target;
#else
int right_target = 17;
#endif
typedef unsigned long U;
extern U external;
extern U callback(U, U, U, U, U, U, U, U, U, U);
U *pointer = &external;
U ten(U a, U b, U c, U d, U e, U f, U g, U h, U i, U j) {
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j;
}
U caller(U x) { return external + callback(1, 2, 3, 4, 5, 6, 7, 8, 9, x) + *pointer; }
U indirect(U (*fn)(U), U x) { return 13 + fn(x); }
U mix(U a, U b) {
    U v = (a ^ (b << 9)) * 0x9e3779b97f4a7c15UL;
    return (v >> 23) ^ (v / b) ^ (v % b) ^ (a < b) ^ (a >= b);
}
long signed_ops(long a, long b) { return (a / b) ^ (a % b) ^ (a >> 7) ^ (a < b); }
U bits(U a) {
    return __builtin_bswap64(a) ^ __builtin_popcountll(a) ^ (__builtin_clzll(a) * 128) ^
           (__builtin_ctzll(a) * 32768);
}
long narrow(signed char a, unsigned short b, short c, char d) { return a + b + c + d; }
U loop(const unsigned char *p, int n) {
    U result = 1;
    for (int i = 0; i < n; ++i)
        result = result * 31 + p[i];
    return result;
}
U frame(U i) {
    volatile U a[600];
    a[0] = i;
    a[599] = i + 5;
    return a[0] + a[599];
}
int limits(long x) {
    switch (x) {
    case 0x7fffffffffffffffL:
        return 3;
    case 4:
        return 2;
    default:
        return 1;
    }
}
double calc(float a, double b, int c) { return (a + b) * c / 2.0; }
int compare(double a, double b) {
    return (a == b) + 2 * (a != b) + 4 * (a < b) + 8 * (a >= b) + 16 * (a > b) + 32 * (a <= b);
}
int is_nan_f(float x) { return __builtin_isnan(x); }
int is_nan_d(double x) { return __builtin_isnan(x); }
float widen_half(unsigned short bits) {
    float result;
    __asm__ volatile("fcvt %s0, %h1\n" : "=w"(result) : "w"(bits));
    return result;
}

// An unselected ternary arm can contain a runtime expression. Folding
// these masks must still eliminate the unreachable external reference.
#define SIGN_MASK(x) (((typeof(x))(-1) < (typeof(x))1) ? (2 + ((long)(x) >= 0)) : (1 + 2*(sizeof(x)<4)))
extern void unexpected_type(void);
unsigned long checked_min(unsigned long a, unsigned long b) {
    if (!(SIGN_MASK(a) & SIGN_MASK(b))) unexpected_type();
    return a < b ? a : b;
}

// Parentheses after a cast can enclose an integer constant expression.
int cast_operand(unsigned int value) {
    __auto_type limit = (4);
    if (!__builtin_constant_p((long long)(limit) >= 0)) unexpected_type();
    if (__builtin_constant_p((unsigned long)(value) != 0)) unexpected_type();
    return value < limit ? value : limit;
}

#define NONNEG(x) (__builtin_constant_p((long long)(x) >= 0) && ((long long)(x) >= 0))
#define MASK(x) (((typeof(x))(-1) < (typeof(x))1) ? (2 + NONNEG(x)) : (1 + 2*(sizeof(x)<4)))
int checked_signed(int value) {
    __auto_type a = (value);
    __auto_type b = (1);
    if (!(!(!(MASK(a) & MASK(b))))) unexpected_type();
    if (!(MASK(b) & 1)) unexpected_type();
    return a < b ? a : b;
}
const unsigned char *checked_pointer(const unsigned char *start, unsigned n) {
    __auto_type a = start + n;
    __auto_type b = start + 7;
    if (!(!(!(MASK(a) & MASK(b))))) unexpected_type();
    if ((typeof(a))(-1) <= (typeof(b))1) unexpected_type();
    return a < b ? a : b;
}
int pointer_side_effect(int *p, int *calls) {
    if ((typeof(p))(unsigned long)++*calls == (typeof(p))3) return 1;
    return 0;
}
int dynamic_sum(int enabled, int *calls) {
    return 2 + (enabled && ++*calls);
}

void *caller_frame(void) { return __builtin_frame_address(1); }
void *caller_return(void) { return __builtin_return_address(1); }
