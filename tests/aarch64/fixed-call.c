unsigned marker;

static void mark(void) asm(".Lmark");
static void __attribute__((used, noinline)) mark(void) {
    marker = 1;
}

void invoke_local(void *p) {
    register void *arg asm("x19") = p;
    asm volatile("bl " ".L" "mark" : : "r"(arg) : "x0", "x1", "x30", "memory");
}

void invoke_pair(unsigned long *first, unsigned long *last) {
    register unsigned long *a asm("x19") = first;
    asm volatile("bl update_first" : : "r"(a) : "x11", "x30", "memory");
    register unsigned long *b asm("x23") = last;
    asm volatile("bl\tupdate_last\n" : : "r"(b) : "memory", "x30", "x11");
}
