#!/bin/bash
# Compare complete little-endian AArch64 objects. Default: run the device
# routines as ordinary C++ in a test-only harness. Set GPUCC for end-to-end .S.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ -n ${GPUCC:-} ]]; then cc=$(realpath "$GPUCC"); fi
cd "$tmp"
flags=(--target=aarch64-linux-gnu -fintegrated-as)
if [[ -z ${GPUCC:-} ]]; then
    # Only declarations needed by common.cuh. No CUDA runtime or gpucc binary.
    cat >cuda_runtime.h <<'CPP'
#pragma once
#include <stddef.h>
#define __host__
#define __device__
#define __forceinline__ inline
struct cudaDeviceProp { int multiProcessorCount,major,minor; size_t totalGlobalMem; };
int cudaGetDevice(int*);
int cudaGetDeviceProperties(cudaDeviceProp*,int);
constexpr int cudaFuncAttributePreferredSharedMemoryCarveout=0,cudaSharedmemCarveoutMaxL1=0;
int cudaFuncSetAttribute(const void*,int,int);
CPP
    cat >test.cpp <<'CPP'
#include "gpu_a64_text_asm.cuh"
#include <iostream>
#include <iterator>
int main() {
    std::string s(std::istreambuf_iterator<char>(std::cin),{});
    a64_text_asm::Plan plan{};
    a64_text_asm::Parser parser{{},plan};
    if (!parser.parse({s.data(),s.data()+s.size()})) {
        std::cerr << "rejected at line " << plan.line << "\n";
        return 1;
    }
    alignas(8) uint8_t dst[a64_text_asm::capacity]{};
    unsigned n=a64_text_asm::layout(plan,dst,sizeof(dst));
    std::cout.write((const char*)dst,n);
    return n ? 0 : 2;
}
CPP
    "${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -Wno-unknown-pragmas \
        -I. -I"$root/src" test.cpp -o test
fi
assemble() {
    if [[ -n ${GPUCC:-} ]]; then
        "$cc" "${flags[@]}" --elf-layout=llvm -c "$1" -o actual.o
    else
        clang "${flags[@]}" -E -P "$1" | ./test >actual.o
    fi
}
cat >stack.S <<'SRC'
#define FRAME 48
.text
.globl dispatch
.p2align 4
.type dispatch, %function
dispatch:
    bti c
    stp x29,x30,[sp,#-FRAME]!
    mov x29,sp
    stp w0,w1,[sp,#16]
    str x9,[sp,#32]
    bl callee
    ldr x9,[sp,#32]
    ldp w2,w3,[sp,#16]
    ldp x29,x30,[sp],#FRAME
    cbz x0,1f
    b tail_call
1:  ret
.size dispatch, .-dispatch
SRC
cat >bits.S <<'SRC'
.macro landing, kind
    .equ .Lhint_a,34
    .equ .Lhint_b,36
    hint #.Lhint_\kind
.endm
.irp i,0,1,2
    arg\i .req w\i
    .equ .Lindex\i,\i
.endr
.balign 64
.globl bits ; .balign 8 ; bits: landing a
    mov x4,#(1 << 22)
1:  ldr arg1,[x3]
    bfi arg1,arg0,#2,#5
    dsb sy ; isb
    str arg1,[x3]
    tbz arg1,#31,2f
    subs x4,x4,#1
    b.ne 1b
2:  ubfx arg2,arg1,#2,#5
    neg w0,arg2
    ret
.type bits STT_FUNC ; .set .Llen, .-bits ; .size bits,.Llen
.p2align 5
.global shifts
shifts: landing b
    cbz x2,1f
    mov x3,#64
    sub x3,x3,x2
    cmp x3,#0
    b.le 2f
    lsl x5,x6,x2
    lsr x7,x8,x3
    orr x0,x5,x7
1:  ret
2:  asr x1,x5,#63
    asr x2,x6,x7
    add x0,x1,x2,asr #2
    ret
SRC
cat >crc.S <<'SRC'
.arch armv8-a+crc
.global update
update:
    crc32b w0,w1,w2
    crc32h w0,w0,w3
    crc32w w0,w0,w4
    crc32x w0,w0,x5
    crc32cb w1,w2,w3
    crc32ch w1,w1,w4
    crc32cw w1,w1,w5
    crc32cx w1,w1,x6
    eor w0,w0,w1
    rbit w0,w0
    rev w0,w0
    ret
SRC
cat >loop.S <<'SRC'
.section .text,"ax",%progbits
.globl scan
scan:
    and w3,w1,#0xff
    mov x4,x0
.Lagain:
    ldrb w5,[x4],#1
    cmp w5,w3
    ccmp w5,wzr,#4,ne
    b.ne .Lagain
    sub x4,x4,#1
    cmp w5,w3
    csel x0,x4,xzr,eq
    ret
SRC
for src in stack.S bits.S crc.S loop.S; do
    clang "${flags[@]}" -c "$src" -o expected.o
    assemble "$src"
    cmp expected.o actual.o
done

reject() {
    rm -f actual.o
    if assemble bad.S 2>error.log; then
        echo "unexpected success" >&2
        head bad.S >&2
        exit 1
    fi
    test ! -s actual.o
    grep -Eq 'rejected at line|unsupported or invalid' error.log
}
for stmt in 'b .Lmissing' 'cbnz x3,1f' 'b 2b' '.Lx: nop; .Lx: ret' 'b.eq external' \
            'add x1,x2,w3' 'sub x3,sp,x0' 'add x0,xzr,#3' 'add w3,w5,#4096' \
            'add x1,x2,#1 junk' 'ldp x0,x0,[sp]' 'ldr x2,[x2],#8' 'str w1,[xzr]' \
            'stp w0,w2,[x3,#3]' 'mov sp,xzr' 'mov w1,#0x10001' 'mov x0,#4294967296' \
            'lsr w1,w2,#32' 'bfi x0,x1,#63,#2' 'tbz w0,#32,1f; 1: nop' 'ret w1' \
            'crc32b w0,w1,w2' '.arch armv8-a+crc; crc32cx w0,w1,w2' \
            '.macro wrap, a,b; nop; .endm; wrap x0,x1' '.macro f; ret' \
            '.macro f; f; .endm; f' '.irp x,1,2; nop' 'pmull v0.1q,v1.1d,v2.1d' \
            '.section .data' '.word 7' '.balign 3' '.p2align 13' '.size missing,.-missing'; do
    printf '.text\nnop\n%s\n' "$stmt" >bad.S
    reject
done
printf 'nop\n%.0s' {1..4097} >bad.S
reject
printf 'b .Ltarget\n%.0s' {1..513} >bad.S
echo '.Ltarget: ret' >>bad.S
reject
printf '.L%s: nop\n' {1..257} >bad.S
reject
echo 'AArch64 text assembler parity and rejection tests passed'
