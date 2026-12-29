unsigned long copy_pairs(char **dest, const char **source, unsigned long bytes) {
    const char *in = *source;
    char *out = *dest;
    if (bytes >= 32) {
        asm volatile("dmb nshld\n"
                     "sub %[n], %[n], #32\n"
                     "again:\n"
                     "ldnp q0, q1, [%[from]]\n"
                     "stp q0, q1, [%[to]]\n"
                     "add %[to], %[to], #32\n"
                     "add %[from], %[from], #32\n"
                     "subs %[n], %[n], #32\n"
                     "b.pl again\n"
                     "add %[n], %[n], #32"
                     : [n] "+r"(bytes), [from] "+r"(in), [to] "+r"(out)
                     : : "memory", "cc", "v1", "v0");
    }
    *dest = out;
    *source = in;
    return bytes;
}
