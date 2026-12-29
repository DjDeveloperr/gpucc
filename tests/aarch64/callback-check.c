extern double dispatch(int, double (*)(float), double);
extern int roundtrip(int (*)(double), int (*)(int), float);

static double scale(float x) { return x * 2.5; }
static int convert(double x) { return (int)(x * 8); }
static int adjust(int x) { return x - 7; }

int main(void) {
    for (int i = -1024; i <= 1024; ++i) {
        double x = i / 7.0;
        if (dispatch(i, scale, x) != scale(x) + i) return 1;
        if (roundtrip(convert, adjust, x) != adjust(convert((float)x))) return 2;
    }
    return 0;
}
