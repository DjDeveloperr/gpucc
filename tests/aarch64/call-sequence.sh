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
    local options=()
    if [[ $1 == 8 ]]; then options+=(-fno-strict-overflow); fi
    ./emit "$1" "$ident" <sample.c > "$1.o"
    clang --target=aarch64-linux-gnu -O2 -fno-pie -mgeneral-regs-only -fno-omit-frame-pointer \
        -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-optimize-sibling-calls -faddrsig \
        -mbranch-protection=pac-ret -falign-functions=8 -fpatchable-function-entry=4,2 \
        -fstack-protector-strong -mstack-protector-guard=sysreg -mstack-protector-guard-reg=sp_el0 \
        -mstack-protector-guard-offset=512 "${options[@]}" -c sample.c -o reference.o
    if [[ $1 == 4 || $1 == 5 ]]; then
        aarch64-linux-gnu-objcopy -O binary --only-section=.text reference.o text.bin
        cmp "$1.o" text.bin
    else
        cmp "$1.o" reference.o
        if [[ $1 == 8 ]]; then
            ./emit 8 "$ident" unindexed <sample.c >unindexed.o
            cmp unindexed.o reference.o
        fi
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
cat >sample.c <<'SRC'
typedef signed int integer;
typedef integer code;
extern int read_code(void);
int classify(void) {
    code value=read_code();
    if (value==0x12345678) return 9;
    return 0;
}
SRC
compare 6
sed 's/typedef signed/typedef volatile signed/' sample.c | ./emit 7 "$ident"
sed -i 's/0x12345678/0/' sample.c
compare 6
sed -i 's/value==0/value!=23/; s/return 9/return -1/' sample.c
compare 6
cat >sample.c <<'SRC'
extern int read_code(void);
int classify(void) {
    if (read_code()==0x00ff00ff) return 1;
    return 0;
}
SRC
compare 6
cat >sample.c <<'SRC'
extern _Bool skip(unsigned long);
extern int probe(unsigned long);
int available(unsigned long value) {
    if (skip(value << 11)) return 0;
    if (!probe(value)) return 1;
    return 0;
}
SRC
for shift in 1 14 63 11; do
    sed -i "s/<< [0-9]*/<< $shift/" sample.c
    compare 10
done
sed 's/unsigned long value/volatile unsigned long value/' sample.c | ./emit 7 "$ident"
cat >sample.c <<'SRC'
typedef unsigned long word;
typedef word *slice;
typedef int cursor;
int compare(slice a, slice b, cursor n) {
    cursor i;
    word x,y;
    for (i=n-1;i>=0;i--) {
        x=a[i];
        y=b[i];
        if (x!=y) goto order;
    }
    return 0;
order:
    return x>y ? 1 : -1;
}
SRC
compare 8
sed 's/typedef unsigned/typedef volatile unsigned/' sample.c | ./emit 9 "$ident"
sed 's/word \*slice/word *volatile slice/' sample.c | ./emit 9 "$ident"
sed 's/cursor i/volatile cursor i/' sample.c | ./emit 9 "$ident"
sed 's/i>=0/i>0/' sample.c | ./emit 9 "$ident"
sed 's/y=b/y=a/' sample.c | ./emit 9 "$ident"
sed 's/? 1/? 2/' sample.c | ./emit 9 "$ident"
sed -i 's/goto order;/return x<y ? 1 : -1;/; /order:/,+1d' sample.c
compare 8
sed -i 's/unsigned long/long/' sample.c
compare 8
sed -i 's/x<y/x>y/;s/long/int/' sample.c
compare 8
sed -i 's/typedef int word/typedef unsigned word/' sample.c
compare 8
cat >check.c <<'SRC'
extern int compare(unsigned *, unsigned *, int);
static unsigned left[]={2,3,4,0x80000000};
static unsigned right[]={2,8,4,0x7fffffff};
extern int available(unsigned long);
static unsigned calls;
static unsigned long original;
_Bool skip(unsigned long shifted) {
    if (shifted != (original << 11)) __builtin_trap();
    return original == 1;
}
int probe(unsigned long value) {
    if (value != original) __builtin_trap();
    ++calls;
    return value ? -17 : 0;
}
struct record { unsigned long data[3]; unsigned char v; };
static struct record r;
static unsigned result;
static char buffer[128];
static int dispatched, code;
extern int classify(void);
int read_code(void) { return code; }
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
    if (available(0)!=1 || calls!=1) __builtin_trap();
    original=1;
    if (available(original) || calls!=1) __builtin_trap();
    original=~0ul;
    if (available(original) || calls!=2) __builtin_trap();
    dispatch(&r,buffer);
    w(&r);
    d();
    int other=classify();
    code=0x00ff00ff;
    int match=classify();
    int wrong=compare(left,right,4)!=1 || compare(left,right,3)!=-1 ||
              compare(right,left,2)!=1 || compare(left,right,1) ||
              compare(0,0,0) || compare(0,0,-1);
    register long status asm("x0")=wrong || !dispatched || r.v!=87 || result!=231 || other || match!=1;
    register long exit_nr asm("x8")=93;
    asm volatile("svc #0" :: "r"(status),"r"(exit_nr) : "memory");
}
SRC
clang --target=aarch64-linux-gnu -fuse-ld=lld -nostdlib -static -O2 check.c 1.o 2.o 3.o 6.o 8.o 10.o -o check
timeout 10 qemu-aarch64-static ./check
