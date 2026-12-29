#include <stdarg.h>

struct Pair { long a, b; };
struct Large { long a, b, c; };

long sum(int n, ...) {
    va_list ap, copy;
    va_start(ap, n);
    va_copy(copy, ap);
    long result = 0;
    for (int i = 0; i < n; ++i)
        result += va_arg(ap, long) + va_arg(copy, long);
    va_end(copy);
    va_end(ap);
    return result;
}

long structs(int n, ...) {
    va_list ap;
    va_start(ap, n);
    for (int i = 0; i < n; ++i) (void)va_arg(ap, int);
    struct Pair p = va_arg(ap, struct Pair);
    struct Large l = va_arg(ap, struct Large);
    long x = va_arg(ap, long);
    va_end(ap);
    return p.a + 2*p.b + l.a + 3*l.b + l.c + x;
}

#ifndef INTEGER_ONLY
extern long consume_list(va_list);
extern int vsnprintf(char *, unsigned long, const char *, va_list);

long accept_list(va_list ap) {
    return va_arg(ap, long);
}

long forward(double bias, int count, ...) {
    va_list ap;
    va_start(ap, count);
    long result = consume_list(ap);
    for (int i = 0; i < count; ++i) {
        result += va_arg(ap, long);
        bias += va_arg(ap, double);
    }
    va_end(ap);
    return result + (long)bias;
}

int format(char *out, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int len = vsnprintf(out, 100, fmt, ap);
    va_end(ap);
    return len;
}
#endif
