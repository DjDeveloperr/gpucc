#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/cap.c" <<'SRC'
extern void alt_cb_patch_nops(void);
static inline __attribute__((always_inline)) int feature(unsigned cap) {
    asm goto("661:\n\tb %l[absent]\n662:\n"
             ".pushsection .altinstructions,\"a\"\n"
             ".word 661b - .\n.word alt_cb_patch_nops - .\n"
             ".hword (1 << 15) | (%[cpucap])\n"
             ".byte 662b-661b\n.byte 664f-663f\n"
             ".popsection\n663:\n\t664:\n"
             : : [cpucap] "i"(cap) : : absent);
    return 1;
absent:
    return 0;
}
int first(void) { return feature(1); }
int second(void) { return feature(32); }
SRC
cat >"$tmp/check.c" <<'SRC'
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>
struct alternative { int32_t pc, cb; uint16_t cap; uint8_t len, repl; };
extern const struct alternative begin[], end[];
extern int first(void), second(void);
void alt_cb_patch_nops(void) {}
int main(void) {
    if (end-begin!=2 || first() || second()) return 1;
    long page=sysconf(_SC_PAGESIZE);
    int seen=0;
    for (const struct alternative *p=begin; p!=end; ++p) {
        if ((uintptr_t)&p->cb+p->cb!=(uintptr_t)&alt_cb_patch_nops ||
            p->len!=4 || p->repl) return 2;
        if (p->cap==0x8001) seen|=1;
        else if (p->cap==0x8020) seen|=2;
        else return 3;
        uint32_t *insn=(uint32_t *)((uintptr_t)&p->pc+p->pc);
        if (((uintptr_t)insn&3) || (*insn>>26)!=5) return 4;
        void *base=(void *)((uintptr_t)insn & -(uintptr_t)page);
        if (mprotect(base,page,PROT_READ|PROT_WRITE|PROT_EXEC)) return 5;
        *insn=0xd503201f;
        __builtin___clear_cache((char*)insn,(char*)(insn+1));
        if (mprotect(base,page,PROT_READ|PROT_EXEC)) return 6;
        if (first()!=(seen&1) || second()!=!!(seen&2)) return 7;
    }
    return seen!=3;
}
SRC
echo 'SECTIONS { .altinstructions : ALIGN(4) { begin = .; *(.altinstructions) end = .; } } INSERT AFTER .rodata;' >"$tmp/test.ld"
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mgeneral-regs-only -fno-PIE -c)
clang --target=aarch64-linux-gnu -O2 -mgeneral-regs-only -fno-PIE -c "$tmp/cap.c" -o "$tmp/ref.o"
aarch64-linux-gnu-objcopy --dump-section .altinstructions="$tmp/ref.bin" "$tmp/ref.o"
for mode in native split llvm; do
    args=()
    if [[ $mode == split ]]; then args+=(-ffunction-sections); fi
    if [[ $mode == llvm ]]; then args+=(--elf-layout=llvm -fpatchable-function-entry=4,2); fi
    "${target[@]}" "${args[@]}" "$tmp/cap.c" -o "$tmp/gpu.o"
    aarch64-linux-gnu-objcopy --dump-section .altinstructions="$tmp/gpu.bin" "$tmp/gpu.o"
    cmp "$tmp/ref.bin" "$tmp/gpu.bin"
    aarch64-linux-gnu-readelf -Wr "$tmp/gpu.o" >"$tmp/relocs"
    test "$(grep -c 'R_AARCH64_PREL32.*alt_cb_patch_nops' "$tmp/relocs")" = 2
    aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/gpu.o" -Wl,-T,"$tmp/test.ld" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
done
# A stringized macro can leave spaces inside the parentheses.
sed 's/(1 << 15) | (%\[cpucap\])/(1 << 15 ) | ( %[cpucap] )/' "$tmp/cap.c" >"$tmp/spaces.c"
grep -F '15 )' "$tmp/spaces.c"
"${target[@]}" "$tmp/spaces.c" -o "$tmp/spaces.o"
aarch64-linux-gnu-objcopy --dump-section .altinstructions="$tmp/spaces.bin" "$tmp/spaces.o"
cmp "$tmp/ref.bin" "$tmp/spaces.bin"
for change in 's/feature(1)/feature(32768)/' 's/662b-661b/662b-661b+4/' 's/1 << 15/1 << 14/' 's/1 << 15/1 << 15 + 1/'; do
    sed "$change" "$tmp/cap.c" >"$tmp/bad.c"
    if "${target[@]}" "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
    grep -F 'unsupported assembly' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
