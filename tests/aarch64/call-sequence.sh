#!/bin/bash
# Compare ELF objects or instruction bytes and relocations on CPU, then run the linked fixtures.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff -I"$tmp" \
    tests/aarch64/call-sequence.cpp -o "$tmp/emit"
cd "$tmp"
ident=$(clang --version | sed -n '1p')
compare() {
    ./emit "$1" "$ident" <sample.c > "$1.o"
    clang --target=aarch64-linux-gnu -O2 -fno-pie -mgeneral-regs-only -fno-omit-frame-pointer \
        -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-optimize-sibling-calls -faddrsig \
        -mbranch-protection=pac-ret -falign-functions=8 -fpatchable-function-entry=4,2 \
        -fstack-protector-strong -mstack-protector-guard=sysreg -mstack-protector-guard-reg=sp_el0 \
        -mstack-protector-guard-offset=512 -c sample.c -o reference.o
    if [[ $1 == 4 || $1 == 5 ]]; then
        aarch64-linux-gnu-objcopy -O binary --only-section=.text reference.o text.bin
        cmp "$1.o" text.bin
    else
        cmp "$1.o" reference.o
    fi
}
cat >sample.c <<'SRC'
struct key { unsigned long value; };
struct item { struct key first; unsigned char flag; };
extern void consume(unsigned char *);
static inline unsigned char *field(struct key *p) {
    return &({
        _Static_assert(__builtin_offsetof(struct item,first)==0, "first member");
        (struct item *)((void *)p - __builtin_offsetof(struct item,first));
    })->flag;
}
void forward(struct key *p) { consume(field(p)); }
SRC
compare 1
sed -i 's/struct item { /struct item { unsigned long pad; /;s/first)==0/first)==8/' sample.c
compare 1
cat >sample.c <<'SRC'
struct record { unsigned long data[3]; unsigned char v; };
extern void s(unsigned char *);
static inline unsigned char *h(struct record *p) { return &({ p; })->v; }
void w(struct record *p) { s(h(p)); }
SRC
compare 1
cat >sample.c <<'SRC'
extern void a(void), b(void), c(void);
__attribute__((section(".startup.text"),cold))
void d(void) { if (0) a(); if (1) b(); if (1) c(); if (1) a(); }
SRC
compare 2
for count in '9' 'sizeof(data)/sizeof(data[0])' 'sizeof(data)/sizeof(data[0])+(int)sizeof(struct { char pad[2]; })'; do
    cat >sample.c <<SRC
extern void send(void *, const unsigned *, unsigned, void *, unsigned char);
static const unsigned data[] = { 12, 45, 91 };
void dispatch(void *ctx, void *base) { send(ctx, data, $count, base+88, 19); }
SRC
    compare 3
done
cat >sample.c <<'SRC'
struct result;
extern struct result *lookup(const char *, struct result *);
struct result *current;
int attach(void) {
    current=lookup("probe",(void *)0);
    if (!current) return -37;
    return 0;
}
SRC
compare 4
sed -i 's/int attach/void attach/; /return/d' sample.c
compare 5
cat >check.c <<'SRC'
struct record { unsigned long data[3]; unsigned char v; };
static struct record r;
static unsigned result;
static char buffer[128];
static int dispatched;
extern void dispatch(void *, void *);
void send(void *ctx, const unsigned *a, unsigned n, void *p, unsigned char b) {
    dispatched=ctx==&r && a[0]==12 && a[2]==91 && n==5 && p==buffer+88 && b==19;
}
extern void w(struct record *), d(void);
void s(unsigned char *p) { *p=87; }
void a(void) { result=result*10+1; }
void b(void) { result=result*10+2; }
void c(void) { result=result*10+3; }
void _start(void) {
    dispatch(&r,buffer);
    w(&r);
    d();
    register long status asm("x0")=!dispatched || r.v!=87 || result!=231;
    register long exit_nr asm("x8")=93;
    asm volatile("svc #0" :: "r"(status),"r"(exit_nr) : "memory");
}
SRC
clang --target=aarch64-linux-gnu -fuse-ld=lld -nostdlib -static -O2 check.c 1.o 2.o 3.o -o check
timeout 10 qemu-aarch64-static ./check
