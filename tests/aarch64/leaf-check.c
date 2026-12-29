extern unsigned extract_byte(unsigned char), extract_half(unsigned short);
extern unsigned char pack_byte(unsigned), other_shift(unsigned);
extern unsigned short pack_half(unsigned);
extern unsigned signed_shift(int), other_mask(unsigned char);
extern unsigned short fold(unsigned short, const unsigned char *, unsigned long);
extern unsigned short fold_other(unsigned short, const unsigned char *, unsigned long);
int main(void) {
    const unsigned char data[] = {0x34, 0x33, 0x9d};
    if (fold(0xabcd, 0, 0) != 0xabcd) return 8;
    if (fold(0x1234, data, 3) != 0x67ca) return 9;
    if (fold_other(0x1234, data, 1) != 0x7721) return 10;
    unsigned x = 17;
    for (unsigned i = 0; i < 65536; ++i) {
        unsigned b = i & 255;
        if (extract_byte(b) != b % 8 + b / 8 * 5) return 1;
        if (extract_half(i) != i % 64 + i / 64 * 73) return 2;
        if (other_mask(b) != (b & 11) + b / 8 * 5) return 3;
        x = x * 1664525u + 1013904223u;
        unsigned q = (x * 37) >> 9, r = (x * 137) >> 13;
        if (pack_byte(x) != (unsigned char)((q << 3) | (x - q * 13))) return 4;
        if (pack_half(x) != (unsigned short)((r << 6) | (x - r * 59))) return 5;
        if (other_shift(x) != (unsigned char)((q << 3) | (x - (q + 1) * 13))) return 6;
        if (signed_shift((int)x) != (x & 7) + ((int)x >> 3) * 5) return 7;
    }
    return 0;
}
