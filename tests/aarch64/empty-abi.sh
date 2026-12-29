#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/empty.h" <<'SRC'
typedef struct {} token;
extern token supply(void);
extern long consume(long, token, long, long, long, long, long, long, token, long, long);
extern long receive(long, token, long, long, long, long, long, long, token, long, long);
extern long send(long);
SRC
cat >"$tmp/input.c" <<'SRC'
#include "empty.h"
long receive(long a, token t, long b, long c, long d, long e, long f, long g, token u, long h, long i) {
    return a-b+c-d+e-f+g-h+i + sizeof(t) + sizeof(u);
}
long send(long n) {
    return consume(n, supply(), 2, 3, 4, 5, 6, 7, (token){}, 8, 9);
}
SRC
cat >"$tmp/check.c" <<'SRC'
#include "empty.h"
static unsigned calls;
token supply(void) { ++calls; return (token){}; }
long consume(long a, token t, long b, long c, long d, long e, long f, long g, token u, long h, long i) {
    return a-b+c-d+e-f+g-h+i;
}
int main(void) {
    if (receive(11, (token){}, 2,3,4,5,6,7,(token){},8,9)!=15) return 1;
    return send(31)!=35 || calls!=1;
}
SRC
for opt in -O0 -O2; do
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -mgeneral-regs-only "$opt" \
        -c "$tmp/input.c" -o "$tmp/input.o"
    aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/input.o" -o "$tmp/test"
    timeout 15 qemu-aarch64-static "$tmp/test"
done
