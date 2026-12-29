#!/bin/bash
set -euo pipefail
ulimit -c 0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/zero.c" <<'SRC'
struct record { _Bool active; unsigned a,b,c; void *p; };
struct group { struct record head; long tail; };
extern int check(struct record *, unsigned);
int probe(void) {
    struct record items[8] = {0};
    struct group nested = {0,};
    struct group reset = {.head = {.a=77}, .head = {0}};
    struct group literal = (struct group){0};
    struct record normal[] = {{.a = 1}, {.a = 2}};
    if (!check(items,8) || !check(&nested.head,1) || nested.tail) return 1;
    if (!check(&reset.head,1) || !check(&literal.head,1)) return 2;
    if (normal[0].a!=1 || normal[1].a!=2) return 3;
    return 0;
}
SRC
cat >"$tmp/check.c" <<'SRC'
struct record { _Bool active; unsigned a,b,c; void *p; };
int check(struct record *p,unsigned n) {
    for (unsigned i=0;i<n;i++)
        if (p[i].active || p[i].a || p[i].b || p[i].c || p[i].p) return 0;
    return 1;
}
extern int probe(void);
int main(void) { return probe(); }
SRC
for opt in -O0 -O3; do
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu "$opt" -fPIC -c "$tmp/zero.c" -o "$tmp/zero.o"
    aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/zero.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
done
