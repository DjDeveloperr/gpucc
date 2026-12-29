#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -fPIC -mgeneral-regs-only -c)
cat >"$tmp/decl.h" <<'SRC'
typedef unsigned long size_t;
extern void *memcpy(void *restrict, const void *restrict, size_t);
extern void *memset(void *, int, size_t);
extern void *memmove(void *, const void *, size_t);
SRC
cat >"$tmp/small.c" <<'SRC'
#include "decl.h"
struct record { unsigned long words[5]; };
void *clear(void *d) { return memset(d, 0, sizeof(struct record)); }
void *clear_array(void *d) { return memset(d, 0x100, 6 * sizeof(long)); }
void *copy_array(void *d, void *s) { return memcpy(d, s, sizeof(long) * 3); }
void *nested(void *d, void *s, int v) {
    return memcpy(d, memset(s, v, 19), 19);
}
void *effects(void *d, const void *s, int *a, int *b) {
    return memcpy((++*a, d), (++*b, s), 0);
}
void *move_effects(void *d, const void *s, int *a, int *b) {
    return memmove((++*a, d), (++*b, s), 0);
}
void *move_runtime(void *d, const void *s, size_t n) {
    return __builtin_memmove(d,s,n);
}
SRC
sizes=(0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 23 24 31 37 40 48 64 127 128 208 255 256)
for n in "${sizes[@]}"; do
    cat >>"$tmp/small.c" <<SRC
void *copy$n(void *d, const void *s) { return memcpy(d,s,$n); }
void *fill$n(void *d, int v) { return memset(d,v,$n); }
void *move$n(void *d, const void *s) { return memmove(d,s,$n); }
void *builtin_move$n(void *d, const void *s) { return __builtin_memmove(d,s,$n); }
SRC
done
cat >"$tmp/check.c" <<'SRC'
#include <assert.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
extern void *clear(void *), *clear_array(void *), *copy_array(void *, void *);
extern void *nested(void *, void *, int);
extern void *effects(void *, const void *, int *, int *);
extern void *move_effects(void *, const void *, int *, int *);
extern void *move_runtime(void *, const void *, size_t);
typedef void *(*move_fn)(void *, const void *);
// Put either range against a guard page and check all bytes against a snapshot.
static void check_move(unsigned char *end, int n, move_fn fn) {
    unsigned char before[576], expected[576];
    unsigned char *buf = end - sizeof before;
    for (size_t i=0; i<sizeof before; ++i) before[i]=37*i + i/7;
    int gaps[] = {0, 1, 2, 7, 8, 15, 16, n ? n-1 : 0, n, n+3};
    for (size_t i=0; i<sizeof gaps/sizeof *gaps; ++i)
        for (int pad=0; pad<8; ++pad)
            for (int reverse=0; reverse<2; ++reverse) {
                int high=sizeof before-n-pad, low=high-gaps[i];
                int dst=reverse ? high : low, src=reverse ? low : high;
                memcpy(buf,before,sizeof before);
                memcpy(expected,before,sizeof before);
                memcpy(expected+dst,before+src,n);
                void *result=fn ? fn(buf+dst,buf+src) : move_runtime(buf+dst,buf+src,n);
                assert(result==buf+dst && !memcmp(buf,expected,sizeof before));
            }
}
static unsigned char *guarded(void) {
    long len = sysconf(_SC_PAGESIZE);
    unsigned char *p = mmap(0, 2*len, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
    assert(p != MAP_FAILED && !mprotect(p+len, len, PROT_NONE));
    return p+len;
}
int main(void) {
    unsigned char *d=guarded(), *s=guarded();
    for (int i=1; i<=272; ++i) s[-i]=37*i;
    unsigned char scratch[19];
    assert(nested(d-19,scratch,0x1ab)==d-19);
    for (int i=0; i<19; ++i) assert(scratch[i]==0xab && d[i-19]==0xab);
    int a=0, b=0;
    assert(effects(d-1,s-1,&a,&b)==d-1 && a==1 && b==1);
    assert(move_effects(d,s,&a,&b)==d && a==2 && b==2);
    for (int n=0; n<=257; ++n) check_move(d,n,0);
    memset(d-64,0x55,64);
    assert(clear(d-40)==d-40 && d[-41]==0x55);
    for (int i=1; i<=40; ++i) assert(!d[-i]);
    assert(clear_array(d-48)==d-48 && d[-49]==0x55);
    for (int i=1; i<=48; ++i) assert(!d[-i]);
    assert(copy_array(d-24,s-24)==d-24 && !memcmp(d-24,s-24,24));
SRC
for n in "${sizes[@]}"; do
    cat >>"$tmp/check.c" <<SRC
    extern void *copy$n(void *, const void *), *fill$n(void *, int);
    extern void *move$n(void *, const void *), *builtin_move$n(void *, const void *);
    check_move(d,$n,move$n);
    check_move(d,$n,builtin_move$n);
    for (int j=0; j<8; ++j) {
        unsigned char *dst=d-$n-j, *src=s-$n-((3*j)%8);
        memset(d-272,0x55,272);
        assert(copy$n(dst,src)==dst && !memcmp(dst,src,$n));
        assert(dst[-1]==0x55 && (!j || dst[$n]==0x55));
        assert(fill$n(dst,-259)==dst);
        for (int i=0; i<$n; ++i) assert(dst[i]==0xfd);
        assert(dst[-1]==0x55 && (!j || dst[$n]==0x55));
    }
SRC
done
echo '}' >>"$tmp/check.c"
for align in -mno-strict-align -mstrict-align; do
    opt=-O2
    if [[ $align == -mno-strict-align ]]; then opt=-O3; fi
    "${target[@]}" "$opt" "$align" "$tmp/small.c" -o "$tmp/small.o"
    # A libc link alone would hide unintended references.
    aarch64-linux-gnu-nm -u "$tmp/small.o" >"$tmp/imports"
    test ! -s "$tmp/imports"
    aarch64-linux-gnu-ld -shared -z defs "$tmp/small.o" -o "$tmp/small.so"
    aarch64-linux-gnu-objdump -d "$tmp/small.o" >"$tmp/small.asm"
    aarch64-linux-gnu-objdump -d --disassemble=move37 "$tmp/small.o" >"$tmp/move.asm"
    grep -Eq 'cmp[[:space:]]+x0, x1' "$tmp/move.asm"
    grep -q 'b\.ls' "$tmp/move.asm"
    if [[ $align == -mstrict-align ]]; then
        grep -Eq 'ldrb.*\[x1, x12\]' "$tmp/move.asm"
        grep -Eq 'ldrb.*\[x1\],' "$tmp/small.asm"
        if grep -Eq '(ldp|stp|ldr|str|ldrh|strh|ldur|stur|ldurh|sturh)[[:space:]].*\[x[018](,|\])' "$tmp/small.asm"; then
            exit 1
        fi
    else
        grep -Eq 'ldr.*x9, \[x1, x12\]' "$tmp/move.asm"
        grep -Eq 'ldur.*x13, \[x1, #29\]' "$tmp/move.asm"
        grep -Eq 'ldp.*x9, x12, \[x1\]' "$tmp/small.asm"
        grep -Eq 'stp.*xzr, xzr, \[x0\]' "$tmp/small.asm"
    fi
    aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/small.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
done

cat >"$tmp/calls.c" <<'SRC'
#include "decl.h"
void *cp(void *d, const void *s) { return memcpy(d,s,8); }
void *set(void *d, int x) { return memset(d,x,8); }
void *mv(void *d, const void *s) { return memmove(d,s,17); }
SRC
check_imports() {
    local expected=$1
    shift
    "${target[@]}" "$@" -o "$tmp/calls.o"
    aarch64-linux-gnu-nm -u "$tmp/calls.o" | awk '{print $NF}' | LC_ALL=C sort >"$tmp/imports"
    test "$(paste -sd ' ' "$tmp/imports")" = "$expected"
}
check_imports 'memcpy memmove memset' -fno-builtin "$tmp/calls.c"
check_imports 'memcpy memmove memset' -ffreestanding "$tmp/calls.c"
check_imports 'memcpy' -fno-builtin-memcpy "$tmp/calls.c"
check_imports 'memmove' -fno-builtin-memmove "$tmp/calls.c"
check_imports 'memset' -fno-builtin-memset "$tmp/calls.c"
sed 's/return mem/return __builtin_mem/' "$tmp/calls.c" >"$tmp/builtin.c"
check_imports '' -ffreestanding -fno-builtin "$tmp/builtin.c"

cat >"$tmp/other.c" <<'SRC'
#include "decl.h"
void *cp(void *d, const void *s, unsigned n) { return memcpy(d,s,n ? n : 8); }
void *set(void *d, int x) { return memset(d,x,257); }
void *mv(void *d, const void *s, size_t n) { return memmove(d,s,n); }
void *large(void *d, const void *s) { return memmove(d,s,257); }
SRC
check_imports 'memcpy memmove memset' "$tmp/other.c"
sed 's/return mem/return __builtin_mem/' "$tmp/other.c" >"$tmp/builtin.c"
check_imports '' -ffreestanding -fno-builtin "$tmp/builtin.c"
cat >"$tmp/wrong.c" <<'SRC'
extern int memcpy(void *, void *, unsigned long);
extern void *memset(void *, int, unsigned);
extern void *memmove(void *, const void *, unsigned);
int cp(void *d, void *s) { return memcpy(d,s,8); }
void *set(void *d, int x) { return memset(d,x,8); }
void *mv(void *d, const void *s) { return memmove(d,s,8); }
SRC
check_imports 'memcpy memmove memset' "$tmp/wrong.c"
cat >"$tmp/alias.c" <<'SRC'
extern void *memcpy(void *, const void *, unsigned long) __asm__("custom_copy");
extern void *memset(void *, int, unsigned long) __attribute__((weak));
extern void *memmove(void *, const void *, unsigned long) __asm__("custom_move");
void *cp(void *d, const void *s) { return memcpy(d,s,8); }
void *set(void *d, int x) { return memset(d,x,8); }
void *mv(void *d, const void *s) { return memmove(d,s,8); }
SRC
check_imports 'custom_copy custom_move memset' "$tmp/alias.c"
