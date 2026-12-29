// Known locals exercise the branch evaluator independently of the
// immediate-only binary folder. Compare with ordinary runtime arithmetic.
int add_negative(int x) { return x + 1 < 0; }
int product_zero(int x) { return x * 65536 == 0; }

int main(void) {
    int top = 2147483647;
    int scale = 65536;
    int bottom = -2147483647 - 1;
    long wide = 2147483647;
    unsigned int mask = 0xffffffff;
    unsigned char byte = 255;
    if (top + 1 >= 0) return 1;
    if (scale * 65536) return 2;
    if (bottom - 1 != top) return 3;
    if (-bottom != bottom) return 4;
    if (wide + 1 <= 0) return 5;
    if (mask + 1 != 0) return 6;
    if (~0U != mask) return 7;
    if (byte - 256 >= 0) return 8;
    if (top + 1L < 0) return 9;
    if (-1L >= 1U) return 10;
    if (((top + 1) >> 31) != -1) return 11;
    if ((top + 1 < 0 ? 3 : 4) != 3) return 12;
    if (0xffffffff + 1) return 13;
    int narrowed = 4294967296L;
    if (narrowed) return 14;
    narrowed = 4294967295L;
    if (narrowed + 1L) return 15;
    if (!add_negative(top) || !product_zero(scale)) return 16;
    long limit = 9223372036854775807L;
    if (limit + 1 >= 0) return 17;
    if (limit * 2 != -2L) return 18;
    return 0;
}
