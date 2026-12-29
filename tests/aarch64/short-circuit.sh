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
SRC
cat >"$tmp/check.c" <<'SRC'
extern unsigned read_or(unsigned), read_and(unsigned);
extern int mutate(int);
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
    return mutate(0)!=1 || mutate(1)!=2;
}
SRC
for model in -fPIC -fno-PIE; do
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O3 "$model" -c "$tmp/caller.c" -o "$tmp/caller.o"
    aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/caller.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
done
