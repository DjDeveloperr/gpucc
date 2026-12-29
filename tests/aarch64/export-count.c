// Prototype order intentionally differs from module assembly order.
unsigned low_byte(unsigned);
unsigned low_half(unsigned);

unsigned low_half(unsigned x) {
    unsigned p = x - ((x >> 1) & 0x5555);
    unsigned q = (p & 0x3333) + ((p >> 2) & 0x3333);
    unsigned s = (q + (q >> 4)) & 0x0f0f;
    return (s + (s >> 8)) & 255;
}
unsigned low_byte(unsigned x) {
    unsigned p = x - ((x >> 1) & 0x55);
    unsigned q = (p & 0x33) + ((p >> 2) & 0x33);
    return (q + (q >> 4)) & 15;
}

asm(".section \".export_symbol\",\"a\" ; __export_symbol_low_half: ; "
    ".asciz \"\" ; .asciz \"\" ; .balign 8 ; .quad low_half ; .previous");
asm(".section \".export_symbol\",\"a\" ; __export_symbol_low_byte: ; "
    ".asciz \"\" ; .asciz \"\" ; .balign 8 ; .quad low_byte ; .previous");
