extern unsigned marker;
extern void invoke_local(void *);
extern int check_pair(unsigned long *, unsigned long *);

// Independently check the fixed inputs and the caller's callee-saved values.
asm(".text\n"
    ".global update_first, update_last, check_pair\n"
    "update_first:\n"
    "ldr x11, [x19]\n"
    "add x11, x11, #3\n"
    "str x11, [x19]\n"
    "ret\n"
    "update_last:\n"
    "ldr x11, [x23]\n"
    "add x11, x11, #7\n"
    "str x11, [x23]\n"
    "ret\n"
    "check_pair:\n"
    "stp x19, x23, [sp, #-32]!\n"
    "str x30, [sp, #16]\n"
    "mov x19, #19\n"
    "mov x23, #23\n"
    "bl invoke_pair\n"
    "cmp x19, #19\n"
    "ccmp x23, #23, #0, eq\n"
    "cset w0, ne\n"
    "ldr x30, [sp, #16]\n"
    "ldp x19, x23, [sp], #32\n"
    "ret\n");

int main(void) {
    unsigned long a = 1, b = 2;
    invoke_local(&a);
    if (marker != 1) return 1;
    if (check_pair(&a, &b)) return 2;
    return a != 4 || b != 9;
}
