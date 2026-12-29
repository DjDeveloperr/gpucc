struct cell { unsigned pad, value; };

unsigned increment(struct cell *p, unsigned n, unsigned long *status) {
    unsigned result;
    unsigned long ok;
    asm volatile("// increment\n"
                 "\tprfm\tpstl1strm, %2\n"
                 "1:\tldxr\t%w0, %2\n"
                 "\tadd\t%w0, %w0, %w3\n"
                 "\tstlxr\t%w1, %w0, %2\n"
                 "\tcbnz\t%w1, 1b\n"
                 "\tdmb ish"
                 : "=&r"(result), "=&r"(ok), "+Q"(p->value)
                 : "I" "r"(n) : "memory");
    *status=ok;
    return result;
}

unsigned long fetch_diff(unsigned long *p, unsigned long n, unsigned long *out) {
    unsigned long value, updated, status;
    asm volatile("prfm pstl1strm, %3\n"
                 "1: ldaxr %0, %3\n"
                 "sub %1, %0, %4\n"
                 "stxr %w2, %1, %3\n"
                 "cbnz %w2, 1b\n"
                 : "=&r"(value), "=&r"(updated), "=&r"(status), "+Q"(*p)
                 : "Jr"(n) : "memory");
    out[0]=updated;
    out[1]=status;
    return value;
}

unsigned remove_bits(unsigned *p, unsigned *mask, unsigned *counts) {
    unsigned value, status, i=0, j=0;
    asm volatile("1: ldxr %w0, %2\n"
                 "bic %w0, %w0, %w3\n"
                 "stxr %w1, %w0, %2\n"
                 "cbnz %w1, 1b"
                 : "=&r"(value), "=&r"(status), "+Q"(p[i++])
                 : "r"(mask[j++]) : );
    *counts=i*10+j;
    return value;
}

#define CHANGE(fn, type, mod, suffix, constraint, fence) \
type fn(void *p, unsigned long expected, type replacement, unsigned long *out) { \
    type seen; unsigned long scratch; \
    asm volatile("prfm pstl1strm, %[cell]\n" \
                 "1: ldaxr" suffix " %" mod "[read], %[cell]\n" \
                 "eor %" mod "[diff], %" mod "[read], %" mod "[expected]\n" \
                 "cbnz %" mod "[diff], 2f\n" \
                 "stlxr" suffix " %w[diff], %" mod "[next], %[cell]\n" \
                 "cbnz %w[diff], 1b\n" fence "\n2:" \
                 : [diff] "=&r"(scratch), [read] "=&r"(seen), [cell] "+Q"(*(type *)p) \
                 : [expected] constraint "r"(expected), [next] "r"(replacement) : "memory"); \
    *out=scratch; \
    return seen; \
}
CHANGE(change8, unsigned char, "w", "b", "K", "dmb ish")
CHANGE(change16, unsigned short, "w", "h", "K", "")
CHANGE(change32, unsigned, "w", "", "", "dmb ish")
CHANGE(change64, unsigned long, "", "", "L", "")
