unsigned pop32(unsigned x) { return __builtin_popcount(x); }
unsigned pop64(unsigned long x) { return __builtin_popcountll(x); }
unsigned count16(unsigned x) {
    unsigned a=x-((x>>1)&0x5555);
    unsigned b=(a&0x3333)+((a>>2)&0x3333);
    unsigned c=(b+(b>>4))&0xf0f;
    return (c+(c>>8))&255;
}
unsigned count8(unsigned x) {
    unsigned a=x-((x>>1)&0x55);
    unsigned b=(a&0x33)+((a>>2)&0x33);
    return (b+(b>>4))&15;
}
unsigned other_mask(unsigned x) {
    unsigned a=x-((x>>1)&0x54);
    unsigned b=(a&0x33)+((a>>2)&0x33);
    return (b+(b>>4))&15;
}
unsigned other_shift(unsigned x) {
    unsigned a=x-((x>>1)&0x55);
    unsigned b=(a&0x33)+((a>>3)&0x33);
    return (b+(b>>4))&15;
}
