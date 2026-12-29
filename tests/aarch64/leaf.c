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
