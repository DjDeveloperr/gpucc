#include <assert.h>
#include <string.h>

struct __attribute__((packed)) packet {
    unsigned char tag;
    unsigned long value;
    short delta;
    int count;
    float fraction;
    double total;
};
long update(struct packet *p);

int main(void) {
    for (unsigned i = 0; i < 8; ++i) {
        unsigned char buf[sizeof(struct packet) + 8] = {0};
        struct packet v = { 17, 0x4321ffff98765432UL, -129, -50005, 3.25f, -19.75 };
        memcpy(buf+i, &v, sizeof(v));
        long old = update((struct packet *)(buf+i));
        assert(old == (long)v.value - 129 - 50005);
        memcpy(&v, buf+i, sizeof(v));
        assert(v.tag == 17 && v.delta == 129 && v.count == -49990);
        assert(v.value == (0x4321ffff98765432UL ^ 0x12345678abcdef00UL));
        assert(v.fraction == 6.5f && v.total == -19.25);
    }
}
