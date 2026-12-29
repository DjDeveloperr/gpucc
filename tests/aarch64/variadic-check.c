#include <stdarg.h>
#include <string.h>

struct Pair { long a, b; };
struct Large { long a, b, c; };
extern long sum(int, ...), structs(int, ...);

#ifndef INTEGER_ONLY
extern long accept_list(va_list);
extern long forward(double, int, ...);
extern int format(char *, const char *, ...);
long consume_list(va_list ap) { return va_arg(ap, long); }
static long call(int unused, ...) {
    va_list ap;
    va_start(ap, unused);
    long a = accept_list(ap);
    long b = va_arg(ap, long);
    va_end(ap);
    return a + b;
}
#endif

int main(void) {
    if (sum(10, 1L,2L,3L,4L,5L,6L,7L,8L,9L,10L) != 110) return 1;
    struct Pair p = {4,7};
    struct Large l = {2,3,5};
    if (structs(0, p, l, 8L) != 42) return 2;
    if (structs(6, 0,0,0,0,0,0, p, l, 8L) != 42) return 3;
#ifndef INTEGER_ONLY
    if (call(0, 17L, 42L) != 34) return 4;
    if (forward(3.0, 9, 1L,1.0, 2L,2.0, 3L,3.0, 4L,4.0, 5L,5.0,
                6L,6.0, 7L,7.0, 8L,8.0, 9L,9.0) != 94) return 5;
    char out[100];
    if (format(out, "%s/%d/%.2f", "mesa", -17, 3.25) != 13 ||
        strcmp(out, "mesa/-17/3.25")) return 6;
#endif
    return 0;
}
