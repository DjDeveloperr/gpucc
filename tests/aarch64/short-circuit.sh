#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/caller.c" <<'SRC'
extern int produce(unsigned char *, unsigned);
unsigned read_or(unsigned n) {
    unsigned char len=0;
    if (!produce(&len,n) || len==0 || len>14) return 0;
    return len;
}
unsigned read_and(unsigned n) {
    unsigned char len=0;
    if (produce(&len,n) && len!=0 && len<=14) return len;
    return 0;
}
int mutate(int run) {
    int x=0;
    if ((run && ++x) || !x) return x+1;
    return -1;
}
extern const int **lookup(void);
int classified(const unsigned char *s) {
    if ((__extension__ ({
        int value;
        if (sizeof(*s) > 1) value = -1;
        else value = (*lookup())[(int)*s];
        value;
    })) == 17) return 1;
    return 0;
}
int prefixed(int run) {
    __extension__ typedef int number;
    __extension__ number n = 0;
    __extension__ ({ if (run) ++n; });
    {
        int number = n;
        (__extension__ number) += 2;
        return (__extension__ __extension__ number);
    }
}
SRC
cat >"$tmp/check.c" <<'SRC'
extern unsigned read_or(unsigned), read_and(unsigned);
extern int mutate(int), classified(const unsigned char *), prefixed(int);
static unsigned lookups;
const int **lookup(void) {
    static const int table[] = {17, 11, 17};
    static const int *p = table;
    ++lookups;
    return &p;
}
static unsigned calls;
int produce(unsigned char *p, unsigned n) {
    ++calls;
    *p=n;
    return n!=5;
}
int main(void) {
    for (unsigned i=0; i<32; ++i) {
        unsigned want=i<=14 && i!=5 ? i : 0;
        if (read_or(i)!=want || calls!=2*i+1) return 1;
        if (read_and(i)!=want || calls!=2*i+2) return 2;
    }
    if (mutate(0)!=1 || mutate(1)!=2) return 3;
    for (unsigned char i=0; i<3; ++i)
        if (classified(&i)!=(i!=1) || lookups!=i+1) return 4;
    return prefixed(0)!=2 || prefixed(1)!=3;
}
SRC
for model in -fPIC -fno-PIE; do
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O3 "$model" -c "$tmp/caller.c" -o "$tmp/caller.o"
    aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/caller.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
done
