unsigned extract_byte(unsigned char x) {
    return (x & 7) + (x >> 3) * 5;
}
unsigned extract_half(unsigned short x) {
    return (x & 63) + (x >> 6) * 73;
}
unsigned char pack_byte(unsigned x) {
    const unsigned q = (x * 37) >> 9;
    return (q << 3) | (x - q * 13);
}
unsigned short pack_half(unsigned x) {
    const unsigned q = (x * 137) >> 13;
    return (q << 6) | (x - q * 59);
}
unsigned char other_shift(unsigned x) {
    const unsigned q = (x * 37) >> 9;
    return (q << 3) | (x - (q + 1) * 13);
}
unsigned signed_shift(int x) {
    return (x & 7) + (x >> 3) * 5;
}
unsigned other_mask(unsigned char x) {
    return (x & 11) + (x >> 3) * 5;
}

// Both loops index with the low byte. Only the first shifts the high
// byte down to participate in the next low byte.
static const unsigned short steps[256] = {0x4321, 0x1234, [255]=0x6789};
unsigned short fold(unsigned short s, const unsigned char *p, unsigned long n) {
    while (n--) s = (s >> 8) ^ steps[(s & 255) ^ *p++];
    return s;
}
unsigned short fold_other(unsigned short s, const unsigned char *p, unsigned long n) {
    while (n--) s = (s << 8) ^ steps[(s & 255) ^ *p++];
    return s;
}
