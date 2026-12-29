#include <string.h>
struct pair { long a; int b; };
int work(int);

static int check(void *p, unsigned n) {
    unsigned char *data = p;
    int bad = 0;
    for (unsigned i = 0; i < n; i++) bad |= data[i];
    memset(p, 0xab, n);
    return bad != 0;
}

int verify(int *x, struct pair *p, unsigned char *buf, unsigned char *vla, int n) {
    return check(x, sizeof(*x)) + check(p, sizeof(*p)) + check(buf, 49) + check(vla, n);
}

int main(void) {
    for (int i = 1; i <= 80; i++)
        if (work(i)) return 1;
    return 0;
}
