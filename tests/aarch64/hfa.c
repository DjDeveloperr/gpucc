#include <stdarg.h>
typedef struct { float x; } One;
typedef struct { float x; int :0; float y; } Pair;
typedef struct { float x, y, z; } Triple;
typedef struct { double v[4]; } Quad;

One increment(One a) { a.x += 1; return a; }
Pair reverse(Pair a) { Pair p = { a.y, a.x }; return p; }
Quad exchange(Quad a, Triple b, double c, Triple d, float e) {
    a.v[0] = b.y;
    a.v[1] = c;
    a.v[2] = d.z;
    a.v[3] = e;
    return a;
}

extern Quad callback_hfa(Quad, Triple, double, Triple, float);
Quad call_hfa(Quad a, Triple b, Triple c) {
    return callback_hfa(a, c, a.v[2], b, c.x);
}

Triple variadic_hfa(int n, ...) {
    va_list ap;
    va_start(ap, n);
    Triple r = va_arg(ap, Triple);
    for (int i = 1; i < n; ++i)
        r = va_arg(ap, Triple);
    va_end(ap);
    return r;
}
