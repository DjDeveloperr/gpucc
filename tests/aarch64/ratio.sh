#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ulimit -c 0
cat >"$tmp/scale.c" <<'SRC'
typedef unsigned long U;
extern U denominator(U, U);
U scale(U x, U y) {
    if (x && y) return (x / denominator(x,y)) * y;
    return 0;
}
U reverse(U x, U y) {
    if (!x || !y) return 0;
    return (y / denominator(x,y)) * x;
}
U prefer_y(U x, U y) {
    U p = scale(x,y);
    if (p) return p;
    return y ?: x;
}
U prefer_x(U x, U y) {
    U p = reverse(x,y);
    if (p) return p;
    return x ?: y;
}
U wrong_guard(U x, U y) {
    if (x || y) return (x / denominator(x,y)) * y;
    return 42;
}
U swapped(U x, U y) {
    if (x && y) return (x / denominator(y,x)) * y;
    return 0;
}
extern U pure_divisor(U,U) __attribute__((__const__));
U pure_scale(U,U) __attribute__((__const__));
U pure_scale(U x,U y) {
    if (x && y) return (x / pure_divisor(x,y)) * y;
    return 0;
}
U call_pure(U x,U y) {
    U p = pure_scale(x,y);
    if (p) return p;
    return y ?: x;
}
U separate(U,U) __attribute__((noinline));
U separate(U x,U y) {
    if (x && y) return (x / denominator(x,y)) * y;
    return 0;
}
U keep_call(U x, U y) {
    U p = separate(x,y);
    if (p) return p;
    return y ?: x;
}
SRC
cat >"$tmp/main.c" <<'SRC'
#include <stdio.h>
typedef unsigned long U;
extern U scale(U,U),reverse(U,U),prefer_y(U,U),prefer_x(U,U),
         wrong_guard(U,U),swapped(U,U),keep_call(U,U),call_pure(U,U);
static U calls,first,second;
U pure_divisor(U x,U y) {
    return 1+((x ^ (y >> 3)) & 15);
}
U denominator(U x,U y) {
    ++calls; first=x; second=y;
    return 1+((x ^ (y >> 3)) & 15);
}
static int check(U a,U b) {
    U d=denominator(a,b),e=denominator(b,a);
    U p=a/d*b, q=b/d*a;
    calls=0;
    if (scale(a,b)!=p || reverse(a,b)!=q ||
        prefer_y(a,b)!=(p?p:b?b:a) || prefer_x(a,b)!=(q?q:a?a:b) ||
        keep_call(a,b)!=(p?p:b?b:a) || call_pure(a,b)!=(p?p:b?b:a)) return 1;
    if (calls!=(a && b ? 5 : 0) || (calls && (first!=a || second!=b))) return 2;
    calls=0;
    if (wrong_guard(a,b)!=(a||b ? p : 42) || calls!=(a||b)) return 3;
    calls=0;
    if (swapped(a,b)!=a/e*b || calls!=(a && b) || (calls && (first!=b || second!=a))) return 4;
    return 0;
}
int main(void) {
    U edge[]={0,1,2,3,7,8,16,~0UL,1UL<<63,1UL<<32};
    for (unsigned i=0;i<10;++i) for (unsigned j=0;j<10;++j)
        if (check(edge[i],edge[j])) return 1;
    U a=17,b=1;
    for (unsigned i=0;i<65536;++i) {
        a=a*6364136223846793005UL+1;
        b=b*1442695040888963407UL+7;
        if (check(a,b)) return 2;
    }
    puts("guarded division passed");
}
SRC
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mgeneral-regs-only
        -fno-asynchronous-unwind-tables -fno-unwind-tables)
for flags in '-fno-PIE' '-fno-PIE -mbranch-protection=pac-ret' '-fPIC'; do
    read -ra options <<<"$flags"
    "${target[@]}" "${options[@]}" -c "$tmp/scale.c" -o "$tmp/scale.o"
    aarch64-linux-gnu-gcc -O2 -static "$tmp/main.c" "$tmp/scale.o" -o "$tmp/test"
    timeout 20 qemu-aarch64-static "$tmp/test"
    aarch64-linux-gnu-objdump -dr --disassemble=prefer_y "$tmp/scale.o" >"$tmp/asm"
    if [[ $flags == -fPIC ]]; then
        grep -E 'CALL26[[:space:]]+scale$' "$tmp/asm"
    else
        grep -E 'udiv[[:space:]]' "$tmp/asm"
        grep -E 'csel[[:space:]]' "$tmp/asm"
        aarch64-linux-gnu-objdump -dr --disassemble=call_pure "$tmp/scale.o" >"$tmp/asm"
        grep -E 'udiv[[:space:]]' "$tmp/asm"
    fi
    aarch64-linux-gnu-objdump -dr --disassemble=keep_call "$tmp/scale.o" >"$tmp/asm"
    grep -E 'CALL26[[:space:]]+separate$' "$tmp/asm"
done
