#ifndef __ARM_FEATURE_UNALIGNED
struct __attribute__((packed)) packet {
    unsigned char tag;
    unsigned long value;
    short delta;
    int count;
    float fraction;
    double total;
};

long update(struct packet *p) {
    long old = p->value + p->delta + p->count;
    p->value ^= 0x12345678abcdef00UL;
    p->delta = -p->delta;
    p->count += 15;
    p->fraction *= 2;
    p->total += 0.5;
    return old;
}
#endif
