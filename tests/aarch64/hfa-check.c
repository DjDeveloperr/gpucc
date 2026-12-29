#include <string.h>
typedef struct { float x; } One;
typedef struct { float x; int :0; float y; } Pair;
typedef struct { float x, y, z; } Triple;
typedef struct { double v[4]; } Quad;
extern One increment(One);
extern Pair reverse(Pair);
extern Quad exchange(Quad, Triple, double, Triple, float);
extern Quad call_hfa(Quad, Triple, Triple);
extern Triple variadic_hfa(int, ...);

Quad callback_hfa(Quad a, Triple b, double c, Triple d, float e) {
    return (Quad){ .v = { b.y, c, d.z, e } };
}

int main(void) {
    if (increment((One){ 5 }).x != 6) return 1;
    Pair p = reverse((Pair){ 11, -3 });
    if (p.x != -3 || p.y != 11) return 2;
    for (int i = 0; i < 4096; ++i) {
        Quad a = {{ i, -i, i + 0.125, 11 }};
        Triple b = { i + 2, i - 3, -i - 4 }, c = { i + 5, i - 6, -i - 7 };
        Quad out = exchange(a, b, i + 2.25, c, -i);
        Quad expected = callback_hfa(a, b, i + 2.25, c, -i);
        if (memcmp(&out, &expected, sizeof(out))) return 3;
        out = call_hfa(a, b, c);
        expected = callback_hfa(a, c, a.v[2], b, c.x);
        if (memcmp(&out, &expected, sizeof(out))) return 4;
        Triple t = variadic_hfa(2, b, c);
        if (memcmp(&t, &c, sizeof(t))) return 5;
        t = variadic_hfa(3, c, c, b);
        if (memcmp(&t, &b, sizeof(t))) return 6;
    }
    return 0;
}
