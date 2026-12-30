// Each alternative has a pair of offsets relative to their own fields.
// The two .org directives require equal original and replacement sizes.
#define ALT(original, replacement, cap) \
    "661:\n\t" original "\n662:\n.pushsection .altinstructions,\"a\"\n" \
    ".word 661b - .\n.word 663f - .\n.hword " #cap "\n" \
    ".byte 662b-661b\n.byte 664f-663f\n.popsection\n.subsection 1\n" \
    "663:\n\t" replacement "\n664:\n" \
    ".org . - (664b-663b) + (662b-661b)\n" \
    ".org . - (662b-661b) + (664b-663b)\n.previous\n"

unsigned char read0(void *p, unsigned char v) {
    asm volatile(ALT("ldrb %w0, [%1]", "ldarb %w0, [%1]", 0) : "=r"(v) : "r"(p));
    return v;
}
unsigned short read1(void *p, unsigned short v) {
    asm volatile(ALT("ldrh %w0, [%1]", "ldarh %w0, [%1]", 32767) : "=r"(v) : "r"(p) : "memory");
    return v;
}
unsigned read2(void *p, unsigned v) {
    asm volatile(ALT("nop", "dmb osh", 132)
                 ALT("ldr %w0, [%1]", "ldar %w0, [%1]", 129) : "=r"(v) : "r"(p));
    return v;
}
unsigned long read3(void *p, unsigned long v) {
    asm volatile(ALT("ldr %0, [%1]", "ldar %x0, [%x1]", 7) : "=r"(v) : "r"(p));
    return v;
}
