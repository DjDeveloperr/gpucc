#!/bin/bash
# Exercise the device routines on the host, then link and patch their output.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff \
    tests/aarch64/alt-load.cpp -o "$tmp/emit"
"$tmp/emit" >"$tmp/read.o"
if [[ ${1:-} == --gpu ]]; then
    for pass in 1 2 3; do
        "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mgeneral-regs-only \
            -c tests/aarch64/alt-load.c -o "$tmp/read-$pass.o"
        if ((pass > 1)); then cmp "$tmp/read-1.o" "$tmp/read-$pass.o"; fi
    done
    mv "$tmp/read-1.o" "$tmp/read.o"
fi
cat >"$tmp/expected.s" <<'ASM'
.section .rodata
.global expected
expected:
    ldrb w8,[x8]
    ldarb w8,[x8]
    ldrh w8,[x8]
    ldarh w8,[x8]
    nop
    dmb osh
    ldr w8,[x8]
    ldar w8,[x8]
    ldr x8,[x8]
    ldar x8,[x8]
.section .note.GNU-stack,"",%progbits
ASM
cat >"$tmp/check.c" <<'SRC'
#include <assert.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>

extern uint8_t read0(void *,uint8_t);
extern uint16_t read1(void *,uint16_t);
extern uint32_t read2(void *,uint32_t);
extern uint64_t read3(void *,uint64_t);
extern const uint32_t expected[];
struct alt { int32_t pc, replacement; uint16_t cap; uint8_t len, size; };
extern const struct alt begin[], end[];

static void check(void) {
    uint64_t data=0xfedcba9876543210ULL;
    assert(read0(&data,0)==(uint8_t)data);
    assert(read1(&data,0)==(uint16_t)data);
    assert(read2(&data,0)==(uint32_t)data);
    assert(read3(&data,0)==data);
}
int main(void) {
    const unsigned caps[]={0,32767,132,129,7};
    long page=sysconf(_SC_PAGESIZE);
    assert(end-begin==5);
    check();
    for (int i=0; i<5; ++i) {
        const struct alt *a=&begin[i];
        assert(a->cap==caps[i] && a->len==4 && a->size==4);
        uint32_t *pc=(uint32_t *)((uintptr_t)&a->pc+a->pc);
        const uint32_t *new_word=(const uint32_t *)((uintptr_t)&a->replacement+a->replacement);
        assert(*pc==expected[2*i] && *new_word==expected[2*i+1]);
        void *base=(void *)((uintptr_t)pc & -(uintptr_t)page);
        assert(!mprotect(base,page,PROT_READ|PROT_WRITE|PROT_EXEC));
        *pc=*new_word;
        __builtin___clear_cache((char*)pc,(char*)(pc+1));
        assert(!mprotect(base,page,PROT_READ|PROT_EXEC));
        check();
    }
}
SRC
echo 'SECTIONS { .altinstructions : ALIGN(4) { begin = .; *(.altinstructions) end = .; } } INSERT AFTER .rodata;' >"$tmp/check.ld"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/expected.s" "$tmp/read.o" -Wl,-T,"$tmp/check.ld" -o "$tmp/check"
timeout 10 qemu-aarch64-static "$tmp/check"
