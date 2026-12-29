struct cell { unsigned pad, value; };
unsigned increment(struct cell *, unsigned, unsigned long *);
unsigned long fetch_diff(unsigned long *, unsigned long, unsigned long *);
unsigned remove_bits(unsigned *, unsigned *, unsigned *);

#define CHECK(fn, type, initial, delta) do { \
    extern type fn(void *, unsigned long, type, unsigned long *); \
    type x[]={3,initial,7}; \
    unsigned long status=42; \
    if (fn(x+1,(initial)^(delta),19,&status)!=(initial) || status!=(delta) || x[1]!=(initial)) return 4; \
    if (fn(x+1,initial,23,&status)!=(initial) || status || x[1]!=23 || x[0]!=3 || x[2]!=7) return 5; \
} while (0)

int main(void) {
    struct cell c={11,0xfffffffeu};
    unsigned long x=1, out[]={42,42};
    if (increment(&c,7,out)!=5 || c.pad!=11 || c.value!=5 || out[0]) return 1;
    if (fetch_diff(&x,3,out)!=1 || x!=~1ul || out[0]!=x || out[1]) return 2;
    unsigned data[]={0xabcdef,9}, masks[]={0xf0,0}, counts=0;
    if (remove_bits(data,masks,&counts)!=0xabcd0f || data[0]!=0xabcd0f || data[1]!=9 || counts!=11) return 3;
    CHECK(change8, unsigned char, 0xdb, 0x80);
    CHECK(change16, unsigned short, 0xfeed, 0x8000);
    CHECK(change32, unsigned, 0x12345678u, 0x80000000u);
    CHECK(change64, unsigned long, 0xaaaa12345678ul, 1ul<<63);
    return 0;
}
