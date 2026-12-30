#!/bin/bash
# Run on the CPU and compare the entire object, including the alternative
# records, with the installed AArch64 Clang.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff -I"$tmp" \
    tests/aarch64/kernel-leaf.cpp -o "$tmp/emit"
sed -n '/^#define ALT/,/^$/p' tests/aarch64/alt-load.c >"$tmp/alt.h"
cd "$tmp"
ident=$(clang --version | sed -n '1p')
cat >copy.c <<'SRC'
#include "alt.h"
typedef unsigned unit;
static inline __attribute__((always_inline)) unit fetch(const volatile void *address) {
    unit word;
    asm volatile(ALT("nop","dsb ish",2)
                 ALT("ldr %w0, [%1]","ldar %w0, [%1]",13)
                 : "=r"(word) : "r"(address));
    return word;
}
void transfer(void *out, const void *in, unsigned long n) {
    unit *a=out;
    const unit *b=in;
    const unit *stop=b+n;
    while (b<stop) *a++=fetch(b++);
}
static void *anchor __attribute__((used,section(".keep"))) = &transfer;
SRC
compare() {
    clang -E -P "$1" >sample.c
    local mode=${2:-copy} opts=()
    if [[ $mode == store ]]; then opts+=(-fpatchable-function-entry=4,2); fi
    ./emit "$mode" "$ident" <sample.c >"$1.o"
    clang --target=aarch64-linux-gnu -O2 -fno-strict-overflow -fno-pie -mgeneral-regs-only -fno-omit-frame-pointer \
        -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-optimize-sibling-calls -faddrsig \
        -mbranch-protection=pac-ret -falign-functions=8 -ftrivial-auto-var-init=zero \
        -fstack-protector-strong -mstack-protector-guard=sysreg -mstack-protector-guard-reg=sp_el0 \
        -mstack-protector-guard-offset=512 "${opts[@]}" -c sample.c -o ref.o
    cmp "$1.o" ref.o
}
compare copy.c
for change in 's/b<stop/b<=stop/' 's/unit word;/volatile unit word;/' \
        's/const unit \*b/const unit *volatile b/' 's/\*a++/\*a/' 's/b++/++b/' \
        's/unsigned long n/unsigned n/' 's/stop=b+n/stop=b+n+1/'; do
    sed "$change" sample.c | ./emit negative "$ident"
done
sed -e 's/unsigned unit/unsigned long unit/' -e 's/%w0/%x0/g' -e 's/transfer/wide/g' \
    -e 's/ALT("nop","dsb ish",2)//' copy.c >wide.c
compare wide.c
cat >check.c <<'SRC'
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
struct alt { int32_t orig, repl; uint16_t cap; uint8_t a,b; };
extern const struct alt begin[],end[];
void transfer(void *,const void *,unsigned long);
void wide(void *,const void *,unsigned long);
static void test(void) {
    for (int kind=0;kind<2;kind++) {
        int size=kind ? 8 : 4;
        for (int n=0;n<32;n++) for (int shift=-2;shift<=2;shift++) {
            uint64_t buf[40],expected[40];
            for (int i=0;i<40;i++) buf[i]=0x9988776655443322ULL*i;
            memcpy(expected,buf,sizeof buf);
            char *src=(char *)expected+16;
            if (shift) for (int i=0;i<n;i++) memcpy(src+(i+shift)*size,src+i*size,size);
            (kind ? wide : transfer)((char *)buf+16+shift*(int)size,buf+2,n);
            assert(!memcmp(buf,expected,sizeof buf));
        }
    }
}
int main(void) {
    assert(end-begin==3);
    test();
    for (const struct alt *p=begin;p<end;p++) {
        assert(p->a==4 && p->b==4 && p->cap==(p==begin ? 2 : 13));
        uint32_t *at=(uint32_t *)((uintptr_t)&p->orig+p->orig);
        uint32_t *replacement=(uint32_t *)((uintptr_t)&p->repl+p->repl);
        long page=sysconf(_SC_PAGESIZE);
        void *base=(void *)((uintptr_t)at & -(uintptr_t)page);
        assert(!mprotect(base,page,PROT_READ|PROT_WRITE|PROT_EXEC));
        *at=*replacement;
        __builtin___clear_cache((char *)at,(char *)(at+1));
        assert(!mprotect(base,page,PROT_READ|PROT_EXEC));
        test();
    }
}
SRC
echo 'SECTIONS { .altinstructions : ALIGN(4) { begin = .; *(.altinstructions) end = .; } } INSERT AFTER .rodata;' >link.ld
aarch64-linux-gnu-gcc -O2 -static check.c copy.c.o wide.c.o -Wl,-T,link.ld -o check
timeout 10 qemu-aarch64-static ./check

cat >store.c <<'SRC'
struct block {
    void *link;
    struct block *next;
    unsigned long first,second,gap,third,reserved,last;
};
extern struct block slot;
extern char pool[];
const long marker;
struct block slot={.link=pool,.next=&slot};
void publish(void *a,void *b,void *c,void *d) {
    slot.first=(unsigned long)a;
    slot.second=(unsigned long)b;
    slot.third=(unsigned long)c;
    slot.last=(unsigned long)d;
}
SRC
compare store.c store
for change in 's/slot.last/slot.third/' 's/slot.first/slot.gap/' 's/long)c/long)b/' \
        's/unsigned long first/volatile unsigned long first/' 's/void \*a/void *volatile a/' \
        's/^struct block {/struct __attribute__((packed)) block {/' \
        's/slot.third=(unsigned long)c/slot.third=(unsigned long)c+1/'; do
    sed "$change" sample.c | ./emit store-negative "$ident"
done
sed -e '/^    void \*link;$/c\    struct block *next;' -e '/^    struct block \*next;$/c\    void *link;' \
    -e '/^    unsigned long first/s/.*/    struct { & };/' store.c >nested.c
compare nested.c store
# Check the ABI register limits and paired stores away from the base.
sed '/slot\.third=/d; /slot\.last=/d; s/void \*b,void \*c,void \*d/void *b/' store.c >pair.c
compare pair.c store
sed -e 's/void \*d)/void *d,void *e,void *f)/' -e 's/slot.third=/slot.gap=/' \
    -e 's/slot.last=/slot.third=/' -e '/slot.third=/a\    slot.reserved=(unsigned long)e; slot.last=(unsigned long)f;' \
    store.c >six.c
compare six.c store
sed -n '1,/^};/p' store.c >check-store.c
cat >>check-store.c <<'SRC'
#include <assert.h>
#include <stdint.h>
char pool[16];
extern struct block slot;
extern void publish(void *,void *,void *,void *);
int main(void) {
    slot.gap=123; slot.reserved=456;
    for (unsigned long i=0;i<128;i++) {
        unsigned long n=i*0x100000003UL;
        publish((void *)n, (void *)~n, (void *)-n, (void *)(n>>3));
        assert(slot.first==n && slot.second==~n && slot.third==-n && slot.last==(n>>3));
        assert(slot.gap==123 && slot.reserved==456 && slot.link==pool && slot.next==&slot);
    }
}
SRC
aarch64-linux-gnu-gcc -O2 -static check-store.c store.c.o -o check-store
timeout 10 qemu-aarch64-static ./check-store
