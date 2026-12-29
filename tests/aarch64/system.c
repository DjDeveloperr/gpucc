#define ORDERED(name, type, load, store) \
type load_##name(type *p) { \
    type out; \
    __asm__ volatile(load : "=r"(out) : "Q"(*p) : "memory"); \
    return out; \
} \
void store_##name(type *p, type value) { \
    __asm__ volatile(store : "=Q"(*p) : "rZ"(value) : "memory"); \
}
ORDERED(byte, unsigned char, "ldarb %w0, %1", "stlrb %w1, %0")
ORDERED(half, unsigned short, "ldarh %w0, %1", "stlrh %w1, %0")
ORDERED(word, unsigned, "ldar %w0, %1", "stlr %w1, %0")
ORDERED(wide, unsigned long, "ldar %0, %1", "stlr %x1, %0")

unsigned long read_task(void) {
    unsigned long task;
    __asm__("mrs %0, sp_el0" : "=r"(task));
    return task;
}
unsigned long read_tls(void) {
    unsigned long tls;
    __asm__("mrs %0, tpidr_el0" : "=r"(tls));
    return tls;
}
void relax(void) { __asm__ volatile("yield" ::: "memory"); }

// A numeric MRS for TPIDR_EL0, with the register-number definitions used
// by the Linux inline assembler. Verify the exact encoding against GCC.
unsigned long read_tls_numeric(void) {
    unsigned long tls;
    __asm__ volatile(
        ".irp num,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30\n"
        ".equ .L__gpr_num_x\\num, \\num\n"
        ".equ .L__gpr_num_w\\num, \\num\n"
        ".endr\n"
        ".equ .L__gpr_num_xzr, 31\n"
        ".equ .L__gpr_num_wzr, 31\n"
        ".macro mrs_s, rt, sreg\n"
        ".inst (0xd5200000|(\\sreg)|(.L__gpr_num_\\rt))\n"
        ".endm\n"
        "mrs_s %0, (((3) << 19) | ((3) << 16) | ((13) << 12) | ((0) << 8) | ((2) << 5))\n"
        ".purgem mrs_s\n" : "=r"(tls));
    return tls;
}
