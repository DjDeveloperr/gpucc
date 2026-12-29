#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/predicate.c" <<'SRC'
extern void nonconstant(void);
extern void out_of_range(void);
static inline __attribute__((always_inline)) int possible(unsigned cap) {
    do { if (!__builtin_constant_p(cap)) nonconstant(); } while (0);
    do { if (!(cap < 143)) out_of_range(); } while (0);
    switch (cap) {
    case 7: return 0;
    case 9: return 2;
    default: return 1;
    }
}
static inline __attribute__((always_inline)) int enabled(unsigned long cap) {
    if (!possible(cap)) return -1;
    if (!__builtin_constant_p(cap)) nonconstant();
    return 1;
}
int allow(void) { return enabled(9); }
int deny(void) { return enabled(7); }
int wrapped(void) { return possible(0x100000009UL); }
static inline int dynamic(unsigned x) {
    if (__builtin_constant_p(x)) return 7;
    return x+1;
}
int runtime(unsigned *x) { return dynamic((*x)++); }
SRC
cat >"$tmp/check.c" <<'SRC'
int allow(void), deny(void), wrapped(void), runtime(unsigned *);
int main(void) {
    unsigned x=17;
    return allow()!=1 || deny()!=-1 || wrapped()!=2 || runtime(&x)!=18 || x!=18;
}
SRC
cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -fno-PIE -O2 -c)
"${cc[@]}" "$tmp/predicate.c" -o "$tmp/good.o"
aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/good.o" -o "$tmp/test"
timeout 10 qemu-aarch64-static "$tmp/test"
# Neither a bad literal nor a runtime argument may lose its failure path.
echo 'int bad(void) { return possible(143); }' >>"$tmp/predicate.c"
echo 'int unknown(unsigned x) { return possible(x); }' >>"$tmp/predicate.c"
"${cc[@]}" "$tmp/predicate.c" -o "$tmp/bad.o"
aarch64-linux-gnu-nm -u "$tmp/bad.o" >"$tmp/refs"
grep -w nonconstant "$tmp/refs"
grep -w out_of_range "$tmp/refs"
