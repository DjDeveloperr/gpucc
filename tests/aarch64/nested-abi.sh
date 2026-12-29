#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/query.h" <<'SRC'
struct query {
    struct head { unsigned count, index; } head;
    struct key { unsigned long *base; unsigned offset; } key;
};
struct group { struct query entries[2]; };
extern unsigned long callback(unsigned, struct query, unsigned);
extern struct query adjust(unsigned, struct query, unsigned);
extern unsigned long check_group(long,long,long,long,long,long,long,long,struct group,long);
SRC
cat >"$tmp/api.c" <<'SRC'
#include "query.h"
struct query adjust(unsigned left, struct query q, unsigned right) {
    q.head.count += left;
    q.key.offset += callback(left, q, right);
    return q;
}
unsigned long check_group(long a,long b,long c,long d,long e,long f,long g,long h,
                          struct group group,long tail) {
    struct query q = group.entries[1];
    return a+b+c+d+e+f+g+h+tail+q.key.base[q.key.offset]+group.entries[0].head.index;
}
SRC
cat >"$tmp/check.c" <<'SRC'
#include "query.h"
unsigned long callback(unsigned left, struct query q, unsigned right) {
    return left + q.head.count + q.key.base[q.key.offset] + right;
}
int main(void) {
    unsigned long data[3] = {42, 17, 99};
    struct query q = {{3,12}, {data,1}};
    struct query result = adjust(5,q,9);
    if (result.head.count!=8 || result.head.index!=12 || result.key.base!=data ||
        result.key.offset!=40 || q.head.count!=3 || q.key.offset!=1) return 1;
    struct group group = {{result, q}};
    return check_group(1,2,3,4,5,6,7,8,group,100)!=165;
}
SRC
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -c)
for opt in -O0 -O3; do
    "${target[@]}" "$opt" "$tmp/api.c" -o "$tmp/api.o"
    aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/api.o" -o "$tmp/test"
    timeout 15 qemu-aarch64-static "$tmp/test"
done
cat >"$tmp/unsupported.c" <<'SRC'
struct nested_fp { struct pair { double x, y; } pair[2]; };
double f(struct nested_fp s) { return s.pair[1].x; }
SRC
if "${target[@]}" "$tmp/unsupported.c" -o "$tmp/bad.o" 2>"$tmp/log"; then exit 1; fi
grep -F 'unsupported aggregate' "$tmp/log"
test ! -e "$tmp/bad.o"
