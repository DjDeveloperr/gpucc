#include <stdarg.h>
typedef unsigned __int128 W;
typedef unsigned long U;

W combine(U head, W a, U middle, W b, U gap, W c, U tail) {
    return (a + head) ^ (b - middle) ^ (c * gap + tail);
}
extern W callback_wide(U, W, U, W, U, W, U);
W call_combine(W a, W b, W c) {
    return callback_wide(9, b, 11, c, 13, a, 15);
}
W mixed(int choice, W a, long b) {
    return choice ? a : b;
}
W extend(long x) { return x; }

W progression(W x, W *saved) {
    saved[0] = x++;
    saved[1] = ++x;
    saved[2] = x--;
    saved[3] = --x;
    saved[4] = ~x;
    saved[5] = -x;
    saved[6] = !x;
    return x;
}
W consume(int tag, ...) {
    va_list ap;
    va_start(ap, tag);
    W a = va_arg(ap, W);
    U m = va_arg(ap, U);
    W b = va_arg(ap, W);
    U g = va_arg(ap, U);
    W c = va_arg(ap, W);
    U t = va_arg(ap, U);
    va_end(ap);
    return combine(tag, a, m, b, g, c, t);
}

typedef __int128 S;
void divide(W x, W y, W *out) {
    out[0] = x / y;
    out[1] = x % y;
    out[2] = (S)x / (S)y;
    out[3] = (S)x % (S)y;
}
