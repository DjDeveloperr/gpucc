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
#define __noinline__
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
# A long macro expansion must not split the remaining operands onto a new line.
cat >comma.S <<'SRC'
#define BIT_INDEX(n) (((n) & 1) + ((n) & 2) + ((n) & 4) + ((n) & 8) + ((n) & 16))
.text
.global select_bit
select_bit:
    ubfx w0, w1, #BIT_INDEX(7), #3
    ret
SRC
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
# Enumerate all 1,302 W and 5,334 X bitmasks by element, run and rotation.
# Keep each complete object below the 4096-word plan limit.
python3 - <<'PYMASK'
for width, reg in [(32, 'w'), (64, 'x')]:
    masks = []
    for size in (2, 4, 8, 16, 32, 64):
        if size > width:
            break
        element = (1 << size) - 1
        repeat = ((1 << width) - 1) // element
        for length in range(1, size):
            run = (1 << length) - 1
            for r in range(size):
                rotated = ((run >> r) | (run << (size - r))) & element
                masks.append(rotated * repeat)
    assert len(set(masks)) == (1302 if width == 32 else 5334)
    for start in range(0, len(masks), 1800):
        with open(f'masks-{reg}-{start}.S', 'w') as out:
            for mask in masks[start:start+1800]:
                print(f'and {reg}3, {reg}7, #{mask:#x}', file=out)
                print(f'mov {reg}4, #{mask:#x}', file=out)
PYMASK
cp "$root/tests/aarch64/text-asm-logical.S" logical.S
# Header-style declarations have no effect until called. Statements
# between definitions, including register aliases and code, still run.
cat >prefix.S <<'SRC'
.irp reg,x0,x1
mov \reg, #0
.endr
.globl after_prefix
after_prefix:
ret
SRC
cat >macros.S <<'SRC'
.macro op383 dst
    mov \dst, #7
.endm
.macro op422
    op383 x2
    nop
.endm
op422
op383 x0
.macro dormant a:req b:req c:req d:req e:req f:req g:req h:req i:req j:req
    .rept 2
    unsupported \a, \j
    .endr
.endm
.macro define_reg, index:req, prefix=slot
    \prefix\()\index .req w\index
    .equ .Lindex_\index,\index
.endm
.irp n,0,1,2
    define_reg \n
.endr
nop
.macro landing kind=c
    .equ .Lkind_c,34
    .equ .Lkind_j,36
    hint #.Lkind_\kind
.endm
.macro bump dst:req src=slot0 amount=1
    add \dst, \src, #\amount
.endm
.macro wrapper dst:req, src=slot1, step=2, tail=
    bump \dst,\src,\step
    sub \src,\dst,#\step
    \tail
.endm
.macro countdown reg:req
1:  subs \reg,\reg,#1
    b.ne 1b
.endm
.globl entry
entry: landing
    wrapper slot2
    wrapper slot0,,4,nop
    wrapper slot1,step=3,src=slot2
    wrapper slot2,tail="mov w3, w4"
    bump amount=.Lindex_2,dst=slot0
    bump slot2 slot1 (1 << 3)
    countdown slot1
    countdown slot2
    landing j
    ret
SRC
cat >arith.S <<'SRC'
.text
.global entry
entry:
    cmp x3, 4096 - 16
    beq 1f
    subs x1, x2, 128 + 16
    bne 1f
    neg x0, x1, lsl 3
    sub w3, w5, w6, asr 22
    lsr x0, x0, 56
    stp x3, x4, [x0, #160 + 16]
    svc #1
    hvc 0x1234
    smc #0
1:  ret
.type entry STT_NOTYPE
.size entry, .-entry
SRC
# Repeated numeric labels, a forward branch, both PREL32 addends per
# record, a .text call relocation and a later export in the same object.
cat >alternatives.S <<'SRC'
.macro record feature
    .pushsection .altinstructions, "a"
    .word 11f - .
    .word 13f - .
    .hword (\feature)
    .byte 12f-11f
    .byte 14f-13f
    .popsection
11:
.endm
.macro pad words
    .rept \words
    nop
    .endr
.endm
.macro finish
12:
    .if .Lmode==0
        .subsection 1
    .else
        .previous
    .endif
13:
    pad (12b-11b) / 4
14:
    .org . - (14b-13b) + (12b-11b)
    .org . - (12b-11b) + (14b-13b)
    .previous
.endm
.set .Lmode, 0
.global service
service:
    bti c
    record 0x1234
    b .Ldone
    nop
    finish
    bl library
    record 77
    yield
    finish
.Ldone:
    ret
.type service, %function
.size service, .-service
.section ".export_symbol","a"
__export_symbol_service: .asciz ""
.asciz ""
.balign 8
.quad service
.previous
SRC
cat >exceptions.S <<'SRC'
.equ .Lleft, 17
.equ .Lright, 7
.macro recover insn, fixup
    .pushsection __ex_table, "a"
    .align 2
    .long ((\insn) - .)
    .long ((\fixup) - .)
    .short (5)
    .short (( (.Lleft << 0) | (.Lright << 5) ))
    .popsection
.endm
.arch_extension mops
.global transfer
transfer:
1:  cpyfprt [x4]!, [x5]!, x6!
    recover 1b, 2f
1:  cpyfmrt [x4]!, [x5]!, x6!
    recover 1b, 2f
1:  cpyfert [x4]!, [x5]!, x6!
    recover 1b, 2f
    cpyfpwt [x7]!, [x8]!, x9!
    cpyfmwt [x7]!, [x8]!, x9!
    cpyfewt [x7]!, [x8]!, x9!
2:  ret
SRC
cp exceptions.S max-exceptions.S
printf 'recover 1b, 2b\n%.0s' {1..125} >>max-exceptions.S
# Both 12-byte record formats use section-relative relocation offsets.
sed '/^\.global service/i .macro trap pc, fix; .pushsection __ex_table, "a"; .align 2; .long ((\\pc) - .); .long ((\\fix) - .); .short (4); .short (1); .popsection; .endm
     /^\.Ldone:/a 9: ldtr x1, [x2]; trap 9b, 8f; 8:' alternatives.S >combined.S
# KVM uses an aligned pair of PREL32 fields without the typed trailer.
sed '/^\.Ldone:/,$d' alternatives.S >kvm.S
cat >>kvm.S <<'SRC'
.macro fixup source, target
    .pushsection __kvm_ex_table, "a"
    .align 3
    .long (\source - .), (\target - .)
    .popsection
.endm
.Ldone:
    .set .Lmode, 1
    msr daifclr, #4
before:
    mrs x1, isr_el1
after:
    msr daifset, #0xf
    fixup before, 99f
    fixup after, 99f
99:
    mov x3, #.Lmode
    ret
SRC
cat >vector-entries.S <<'SRC'
.macro callback feature, target
    .pushsection .altinstructions, "a"
    .word 10f - .
    .word \target - .
    .hword (\feature)
    .byte 11f-10f
    .byte 0
    .popsection
10:
.endm
.macro entry reg
    .align 5
1:
    callback (1 << 15) | 5, callback_handler
    mov \reg, #2
    b . + 4
11:
    .if ((11b-10b) != (2 * 4))
        .error "bad size"
    .endif
    b destination + (1b - 0b + (2 * 4))
.endm
.macro table reg
0:
    .rept 5
    entry \reg
    .endr
    .org 0b + 160
.endm
.global destination
destination:
    b .
    .ltorg
    .align 5
    table x0
    table x1
1:  .org 1b
    ret
SRC
cat >pool.S <<'SRC'
.pushsection .trampoline, "ax"
.global init
init:
    ldr x0, =first
    ldr x1, =second
    ldr x2, =first
    b.hs outer
    tbz x1, #21, handler
    cbnz w0, handler
    bl helper
    mrs x3, id_aa64mmfr0_el1
    mrs x4, id_aa64pfr1_el1
    mrs x5, id_aa64isar1_el1
    mrs x6, hpfar_el2
    msr hstr_el2, xzr
    msr ttbr0_el2, x2
    msr SPsel, #1
    sbfx x5, x4, #24, 4
    bfi x7, x5, 0, 6
    tlbi alle1
    tlbi alle2
    br x0
    .ltorg
.popsection
SRC
sed '/\.ltorg/d' pool.S >implicit-pool.S
cat >notes.S <<'SRC'
.macro empty flags=0
.endm
.macro version kind, value
    .pushsection .note.version,"a",@note
    .balign 4
    .long 2f - 1f
    .long 4f - 3f
    .long \kind
1:  .asciz "Example"
2:  .balign 4
3:  .long \value
4:  .balign 4
    .popsection
.endm
version 1, 0x10000
version 2, 1234
empty
SRC
cat >records.S <<'SRC'
.data
.pushsection .metadata, "a"
.global data_begin
.global data_end
.word 0
.reloc 0, R_AARCH64_PREL32, data_begin + 0x123
.word 0
.reloc 4, R_AARCH64_PREL32, data_end
.popsection
SRC
cat >traps.S <<'SRC'
.macro trap line
    .pushsection __bug_table, "aw"
    .align 2
1:  .long 2f - .
    .pushsection .rodata.str, "aMS", @progbits, 1
3:  .string "fixture.S"
    .popsection
    .long 3b - .
    .short \line
    .short 3
    .align 2
    .popsection
2:  brk 0x400
.endm
.macro adjust
.Lstart\@:
    add sp, sp, x1
    sub x2, sp, x3, lsl #2
    add wsp, w0, w1
.Lend\@:
    .if ((.Lend\@ - .Lstart\@) > 12)
        .error "unexpected length"
    .endif
.endm
adjust
trap 123
again:
adjust
trap 456
ret
SRC
cat >suspend.S <<'SRC'
.global enter
enter:
    bl first_call
.pushsection ".identity", "a"
.global trampoline
.balign 8
trampoline:
    bl switch_state
    ldr x9, =resume
    br x9
    .ltorg
.popsection
.global resume
resume:
    bl last_call
    ret
SRC
cat >nested.S <<'SRC'
.pushsection .early, "ax"
.balign 128
.global vectors
vectors:
    b local_handler
    b .
local_handler:
    bl setup
    b continuation
.pushsection .translation, "ax"
.balign 16
continuation:
    isb
    eret
.popsection
    ret
.popsection
.globl invoke
.balign 8
invoke:
    hvc #1
    ret
SRC
cat >switch.S <<'SRC'
.macro choose n=0
    .ifdef .Lstate
        .if .Lstate != -1
            .error "bad state"
        .endif
    .else
        .if (\n % 2) != 0
            .error "bad alignment"
        .endif
    .endif
    .set .Lstate, ((\n + 2) / 2)
    .if .Lstate==1
        mov w0, #1
    .elseif .Lstate>4
        mov w0, #4
    .elseif .Lstate>1
        mov w0, #.Lstate
    .else
        .error "bad choice"
    .endif
    .set .Lstate, -1
.endm
choose
choose 6
choose 8
.Lskip:
.if ((48-3-1)/11) > 4
    .error "bad quotient"
.else
    .set .Lagain, .Lskip
.endif
b.ne .Lagain
.pushsection .shared, "a"
pointer .req x1
1:  ldaxr w2, [pointer]
    stxr w3, w2, [pointer]
    cbnz w3, 1b
.unreq pointer
.popsection
.pushsection .shared, "a"
ptr .req x4
ldxr x5, [ptr]
stlxr w6, x5, [ptr]
tlbi vaae1, ptr
.unreq ptr
ret
SRC
cat >expressions.S <<'SRC'
.macro high dst, val
    .if (((\val) >> 31) == 0 || ((\val) >> 31) == 0x1ffffffff)
        movz \dst, :abs_g1_s:\val
    .else
        movz \dst, :abs_g2_s:\val
        movk \dst, :abs_g1_nc:\val
    .endif
    movk \dst, :abs_g0_nc:\val
.endm
.global vectors
vectors:
    high x2, (((~0 << 17) & (~0 >> (64 - 19))) | (1 << 11))
    high x3, -0x12345678
    high x4, (1 << 19) | (1 << 23) | (1 << 25)
    high x4, 0x123456789abc
    high x5, -0x123456789abc
    movz x6, :abs_g3:0x8123456789abcdef
    movk x6, :abs_g2_nc:0x8123456789abcdef
    .inst (0xd5200000 | ((3 << 19) | (1 << 16) | (4 << 5)) | 5)
    ldp w5,w6,[x9,#(8 + 8)]
    stp x3,x4,[x5,#((2 * 8) + (8 * 2))]
    add x1,x2,#(1 + 2 << 1)
    mov x0, #0b11011
    mrs x7, esr_el2
    msr vbar_el2, x1
    eret
    .align 7
.type vector_end STT_NOTYPE
vector_end:
 # Require exactly one aligned block.
.org . - (vector_end - vectors) + 128
SRC
cat >serials.S <<'SRC'
.macro named
routine\@: nop
.endm
named
.irp n,1,2,3,4,5,6,7,8,9,10,11
slot\n\@: nop
named
.endr
named
SRC
# These local labels collide with 1 and 2 in the symbol index. Repeated
# forward and backward references must still bind to the nearest occurrence.
cat >symbol-chain.S <<'SRC'
1:  b 1f
.Lhash4049:
    b 1b
    b 1f
    b .Lhash4049
1:  b 2f
    b 1b
2:  b .Lhash5672
    b 2f
    b 2b
.Lhash5672:
2:  b .Lhash4049
    ret
SRC
cat >varargs.S <<'SRC'
.macro foreach op:req, regs:vararg
    .irp r, \regs
        \op \r,\r
    .endr
.endm
.macro ignore regs:vararg
.endm
.macro inner op
    foreach \op, x1, x2, x3
.endm
.set CHUNK, 128
inner rev
ignore x0, x1
ignore
.equ BLOCK_SIZE, 3 * CHUNK
.set MAX_MASK, 0xffffffff00000000
add x4,x3,#BLOCK_SIZE
mov x5,#CHUNK / 4
orr x6,x7,#MAX_MASK
ret
.section ".rodata","a"
.balign 32
.fill 16380,1,7
.long 42
SRC
cat >partial-align.S <<'SRC'
.section ".mixed","ax"
.set OFFSET, 0x1234
.byte 1
.balign 2
.short OFFSET
.byte 2,3,4
.balign 16
ret
.section ".table","a"
.byte 0xff
.align 3
.quad OFFSET + 8
SRC
cat >long-condition.S <<'SRC'
.macro choose_word value
    .if ((\value) == 301) && ((\value) < 512)
        mov x5, #\value
    .else
        nop
    .endif
.endm
SRC
# The substituted condition exceeds 2 KiB even before CPP adds padding.
printf 'choose_word (1%s)\n' "$(printf ' + 1%.0s' {1..300})" >>long-condition.S
cat >resume-text.S <<'SRC'
.section ".only","ax"
    nop
.text
    ret
SRC
cat >section-offsets.S <<'SRC'
.pushsection ".routine","ax"
    .align 4
    .set .Laddr, -0x123400 + finish - .ending
    movz x2,:abs_g2_s:.Laddr
    movk x2,:abs_g1_nc:.Laddr
    movk x2,:abs_g0_nc:.Laddr
    bl other
.popsection
.pushsection ".ending","ax"
other:
    .space 16
    ldr x2,.Laddress
    .pushsection ".constants","a",%progbits
    .align 3
.Laddress:
    .quad callback
    .popsection
finish:
    ret
.popsection
.pushsection ".routine","ax"
    b finish
.popsection
    bl other
    ret
SRC
cat >section-fields.S <<'SRC'
.macro fields
    .short .Lend - .Lfields
    .short .Litems
    .byte 1
    .byte 2
    .short 3
    .long symbol - .Lend
    .long (.Lend - .) / 4
    .ascii "abc\x64"
    .ascii "z\0\0\0"
    .set .Litems, (. - .Lstart) / 4
.endm
.section ".start","ax"
.Lstart:
    b branch
.Lfields:
    fields
    .balign 65536
.Lend:
.section ".body","a"
branch:
    ldr x2, =target
    ret
.section ".more","ax"
target:
    nop
    ret
.section ".body","a"
    b target
SRC
cat >secondary.S <<'SRC'
.section ".secondary.test", "ax"
.global walk
walk:
    bti c
.macro path option, extra=
.Lagain\@:
    .ifc \option, test
        tst x1, x2
    .else
        cmp x0, x1
    .endif
    .pushsection .altinstructions, "a"
    .word 11f - .
    .word 13f - .
    .hword 12
    .byte 12f-11f
    .byte 14f-13f
    .popsection
11: nop
12: .subsection 1
13: cbnz x1, .Lagain\@
    adrp x2, table + 24
    ldr x2, [x2, :lo12:table + 24]
14: .previous
    .ifnc \extra,
        add x0, x0, \extra
    .endif
.endm
    path test
    bl helper
.Lfault:
    sys 3, c7, c12, 1, x0
    sys #0, c15, c0, #7
    .pushsection __ex_table,"a"
    .align 2
    .long ((.Lfault) - .)
    .long ((9f) - .)
    .short (1)
    .short (0)
    .popsection
    path compare, x3
9:  ret
SRC
# Force the tiled preprocessing path. Escaped newlines after a comma
# must not become statement boundaries, even at a worker boundary.
{
    echo '#define DEST x4'
    cat <<'SRC'
.text
.macro update dst, \
              src
    add \dst, \src, #1
.endm
SRC
    for i in {1..320}; do
        printf 'update DEST, \\\n       x5\n'
    done
} >splice.S
clang "${flags[@]}" -c splice.S -o expected.o
assemble splice.S
cmp expected.o actual.o

cat >suffix.S <<'SRC'
#define DEST v4
#define SRC1 v5
#define SRC2 v6
#define ALIAS DEST
mov DEST.d[0], x8
ld1 {SRC1.4s,SRC2.4s},[x1]
add ALIAS.4s,SRC1.4s,SRC2.4s
SRC
cat >vectors.S <<'SRC'
.arch armv8-a+crypto
ld1 {v3.16b}, [x2]
ld1 {v2.4s}, [x0],#16
ld1 {v5.4s,v6.4s}, [x1]
ld1 {v5.4s-v7.4s}, [x1], x4
ld1 {v31.8b,v0.8b}, [x1]
st1 {v0.16b-v3.16b}, [x0]
st1 {v7.2s}, [x2]
mov v3.16b,v1.16b
mov v7.8b,v8.8b
dup v1.4s,w0
dup v3.2d,x4
movi v1.16b,#0
movi v12.16b,#0xff
movi v12.2s,#1
movi v12.4s,#0xff
movi v12.8h,#0xff
movi v4.4h,#8,lsl #8
movi v6.4s,#72,lsl #24
orr v1.2s,#1,lsl #16
orr v10.8h,#33,lsl #8
orr v0.4h,#42
umov w0,v1.s[0]
umov x0,v4.d[1]
mov v4.d[0],x8
mov v4.d[1],x9
ins v4.s[2],w9
uzp1 v16.4s,v16.4s,v16.4s
uzp2 v1.16b,v2.16b,v3.16b
zip1 v1.16b,v2.16b,v3.16b
zip2 v1.16b,v2.16b,v3.16b
add v0.4s,v0.4s,v1.4s
add d7, d7, d16
sub v0.4s,v0.4s,v1.4s
eor v3.16b,v3.16b,v0.16b
rev32 v3.8h,v3.8h
rev64 v3.4s,v3.4s
shl v1.4s,v17.4s,#12
sri v1.4s,v17.4s,#20
ushr v1.4s,v17.4s,#20
sli v1.4s,v17.4s,#20
ext v1.16b,v1.16b,v1.16b,#4
aese v0.16b,v2.16b
aesd v0.16b,v2.16b
aesmc v0.16b,v2.16b
aesimc v0.16b,v2.16b
ld1 {v2.1d}, [sp]
st1 {v30.4s-v1.4s}, [x6], #64
mov v8.h[7], w2
umov w9, v4.b[15]
shl v23.2d, v1.2d, #63
sri v31.8b, v2.8b, #8
and v4.16b, v2.16b, v1.16b
orr v1.8b, v3.8b, v4.8b
bif v7.16b, v4.16b, v2.16b
SRC
cat >vector-alias.S <<'SRC'
pmull v4.8h,v5.8b,v6.8b
pmull2 v4.8h,v5.16b,v6.16b
movi v2.2d,#0xffffffff
movi v7.2d,#0xff000000000000ff
tbl v6.16b,{v7.16b},v8.16b
tbx v6.16b,{v7.16b},v8.16b
mov v1.h[2],v2.h[0]
mov v1.d[1],v2.d[0]
mov v1.d[0],v2.d[1]
mov v1.s[1],v2.s[3]
.arch armv8-a+crypto
sha1c q12,s7,v4.4s
sha1m q12,s7,v4.4s
sha1p q12,s7,v4.4s
sha1h s13,s12
sha1su0 v8.4s,v9.4s,v10.4s
sha1su1 v8.4s,v11.4s
ldr s7,[x0,#16]
str s7,[x0,#16]
str d7,[x0,#16]
ldr q7,[x0,#16]
movz w6,:abs_g0_nc:0x81234567
movk w6,:abs_g1:0x81234567
acc .req q3
word_a .req s2
block .req v3
scratch .req v9
dest .req v13
.macro step variant
    sha1\variant acc,word_a,scratch.4s
.endm
step c
step p
ldr word_a, [sp, #16]
sha1su1 block.4s, scratch.4s
st1 {block.4s}, [x2]
mov dest.h[5], block.h[7]
mov dest.b[15], scratch.b[14]
movi dest.2d, #0xff00ff00ff00ff00
pmull2 dest.8h, scratch.16b, block.16b
SRC
cat >padded-immediate.S <<'SRC'
#define LEVEL ((0b0101))
#define STEPS 7
.macro compare_to label, limit, reg
    cmp \reg, \limit
    b.lo \label
.endm
compare_to 1f, #LEVEL, x2
compare_to 1f, #STEPS, x3
1: ret
SRC
if [[ -z ${GPUCC:-} ]]; then
    # Reproduce spacing inserted by the GPU preprocessor around replacements.
    clang "${flags[@]}" -c padded-immediate.S -o expected.o
    clang "${flags[@]}" -E -P padded-immediate.S | sed 's/#/#   /g' | ./test >actual.o
    cmp expected.o actual.o
fi
cat >vector-more.S <<'SRC'
.text
.arch armv8-a+crypto+sha3
sha256h q0,q1,v2.4s
sha256h2 q0,q1,v2.4s
sha256su0 v0.4s,v1.4s
sha256su1 v0.4s,v1.4s,v2.4s
sha512h q0,q1,v2.2d
sha512h2 q0,q1,v2.2d
sha512su0 v0.2d,v1.2d
sha512su1 v0.2d,v1.2d,v2.2d
ld4r {v0.4s-v3.4s},[x0]
ld3r {v0.4s-v2.4s},[x0]
ld2r {v0.4s-v1.4s},[x0]
tbl v0.16b,{v1.16b-v4.16b},v5.16b
trn1 v1.2d,v2.2d,v3.2d
trn2 v1.2d,v2.2d,v3.2d
pmull v0.1q,v1.1d,v2.1d
pmull2 v0.1q,v1.2d,v2.2d
ror w1,w2,#13
ror x1,x2,#24
fmov d16,x8
fmov s1,w2
ld2r {v31.2d,v0.2d},[x2],#16
ld4r {v8.4s-v11.4s},[sp],x3
tbx v0.8b,{v31.16b,v0.16b,v1.16b},v2.8b
sshr v1.16b,v2.16b,#7
pmul v0.8b,v1.8b,v2.8b
sminv b4,v31.16b
sminv h4,v31.4h
sminv s4,v31.4s
smov w0,v3.b[5]
smov x5,v8.s[3]
mov w6,v1.s[2]
mov x4,v13.d[0]
cmeq v3.16b,v1.16b,v2.16b
mvn v4.8b,v3.8b
stp d8,d9,[sp,#-64]!
ldp d8,d9,[sp],#64
cmp w3,#64 - (5 << 4)
sub x7,x2,#-4096
cmp x3,#-16
cmp x1,1-2
adr x12,1f
adr x13,external
1: adr x11,1b
.macro repeat_ops mode
    .ifeq \mode
        .irp reg, v1.16b v2.16b, v3.16b
            mov \reg, v0.16b
        .endr
    .endif
2: .ifne \mode
    b 3f
    .subsection 1
    .equ .Lnumber, 2
3:  mov x2, #.Lnumber
    b .Lreturn\@
.Lreturn\@: ret
    .previous
    .endif
.endm
repeat_ops 0
repeat_ops 1
.if 0
.Lskip: nop
.ifne 1
    nop
.endif
    nop
.endif
.Lskip: ret
SRC
cat >vector-constants.S <<'SRC'
.equ VECTOR_BYTES, 16
.section ".rodata", "a"
.align 4
.Lfirst: .octa 0x0123456789abcdef9876543210fedcba
.text
adrp x0,.Lfirst
ldr q4,[x0,:lo12:.Lfirst]
.section ".rodata", "a"
.Lsecond: .word 1,2
.previous
ldr s2,[x0,:lo12:.Lsecond]
str d1,[x0,:lo12:.Lsecond]
add x0,x0,#VECTOR_BYTES
ret
SRC
cat >extensions.S <<'SRC'
.arch_extension lse
stset x4,[x7]
stsetl w9,[sp]
stadd w0,[x1]
stclrl x1,[sp]
steor w3,[x4]
stsmaxl x2,[x3]
stsmin w2,[x3]
stumax x1,[x2]
stuminl w0,[x1]
.arch_extension nolse
.arch armv8-a+lse
stset x3,[x5]
tlbi vae1, x8
tlbi vale1, xzr
movk x5, #:abs_g2_nc:(-0x12340000 >> 12)
movk x5, #:abs_g1_nc:(-0x12340000 >> 12)
movk x5, #:abs_g0_nc:(-0x12340000 >> 12)
SRC
cat >literal-vectors.S <<'SRC'
.text
.align 4
table: .octa 0x112233445566778899aabbccddeeff00
ldr q16, table
ldr d2, table
ldr s9, table
ldr q30, external
ldr q7,[sp,#-112]!
str q7,[x3],#16
ldr q12,[sp,#-16]
ldr s4,[x5,#3]
str d3,[x2,#8]!
cmtst v1.16b,v2.16b,v3.16b
cmtst v30.2d,v31.2d,v0.2d
not v7.8b,v5.8b
bsl v0.16b,v4.16b,v3.16b
bit v8.8b,v7.8b,v3.8b
adc x7,x7,xzr
adcs w1,w2,w3
sbc w2,wzr,w4
sbcs x23,x0,x19
.macro choose a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w,x:req
    mov \a,\x
.endm
choose x0,x=x1
ret
SRC
cat >inline-data.S <<'SRC'
.text
.extern unused
.extern call_target
.Lentry:
    adr x3,.Ltable
    bl call_target
    ret
    .align 4
.type .Ltable,%object
.Ltable:
    .quad 0x2a,0x100000000
    .long 11,12
    .size .Ltable,.-.Ltable
    .asciz "abc"
    .align 4
    mov d3,v2.d[1]
    mov s5,v8.s[2]
    ret
.macro add_constant value
    .word \value
    nop
.endm
add_constant 3
SRC
cat >inline-start.S <<'SRC'
.text
first: .octa 0x80000102030405060011223344556677
second: .word -17
    adr x2,first
    ret
SRC
cat >inline-only.S <<'SRC'
.text
.word 7
SRC
cat >table.S <<'SRC'
.text
adrp x0, shorts
ldr s2,[x0,:lo12:shorts]
adrp x1, bytes
add x1,x1,:lo12:bytes
ret
.section ".rodata","a",%progbits
.align (5)
bytes:
.set .Li,0
.rept 128
    .byte (.Li - 64)
    .set .Li,.Li + 1
.endr
shorts: .short -32768,32767
other: .word -2147483648,2147483647
SRC
cat >readonly.S <<'SRC'
.text
.globl entry
entry:
    adrp x0, .Lbytes
    add x0, x0, :lo12:.Lbytes
    ldr w9,[x0,:lo12:.Lword]
    bl work
    ret
.section ".rodata", "a"
.align 6
.fill 15, 1, 0xff
.Lbytes:
.byte 0,1,2,3,4
.align 2
.Lword: .word 123,456,789
.quad 0x123456789abcdef0
SRC
cat >replicate.S <<'SRC'
ld1r {v23.2d},[x8],#8
ld1r {v16.16b},[x0]
ld1r {v0.2s},[sp],x4
ldp s13,s14,[x8]
stp d4,d6,[x5,#-16]
ldp q3,q4,[x9,#32]
    ret
.section .rodata,"a"
.byte 7
.short 0x1234
SRC
cat >extended.S <<'SRC'
add x0,x1,w2,sxtw
sub x3,x4,w5,sxtw #4
subs x9,x10,w11,uxtw #3
add x2,x4,w0,sxtb #2
cmp x2,w0,uxth
add w1,w2,w3,sxtw #1
prfm pldl1strm, [x1]
prfm pstl3keep, [sp,#64]
add x9,sp,w10,uxtw #4
subs xzr,x3,w9,sxth
cmp w2,w3,uxtb
add x3,x4,x5,sxtx
prfm plil2keep, [x2, #32760]
.macro combine dst, src
    eor \dst\().16b, \dst\().16b, \src\().16b
.endm
.macro reduce dst, first, last
    cbz w9,.Lskip\@
    combine \dst, \first
.Lskip\@: .irp item, v3, v4, v5
        combine \dst, \item
    .endr
    combine \dst, \last
.endm
reduce v0, v1, v2
reduce v8, v9, v10
SRC
cat >memtag.S <<'SRC'
.arch armv8.5-a+memtag
.global tagged
tagged:
    stgm xzr, [x0]
    stgm x4, [x2]
    ldgm x3, [x1]
    stg x4, [x1]
    stg sp, [x1, #-16]
    stg x4, [x1], #((16))
    stg x4, [x1, #16]!
    stzg x4, [x1]
    st2g x4, [x1, #-4096]
    stz2g x0, [x0], #(((16)) * 2)
    ldg x4, [x1]
    ldg x3, [sp, 4080]
    dc gzva, x3
    ret
SRC
cat >system.S <<'SRC'
    mrs x0, ctr_el0
    mrs x1, MPIDR_EL1
    msr ttbr1_el1, x4
    msr S3_0_C2_C0_3, x5
    msr sctlr_el1, xzr
    tlbi vmalle1
    dsb nsh
    dmb ishst
    dsb ish
    isb sy
    dc civac, x1
    dc cvac, x2
    dc cvau, x3
    dc ivac, x4
    ic ialluis
    ic iallu
    ic ivau, x5
    add w3,w5,#4096
    add x1,x10,#(1 << 14)
    sub x1,x2,0,lsl 12
    cmp x9, #4095, lsl #12
    ubfm x3,x4,#16,#19
    sbfm w5,w6,28,7
    bfm x9,x8,#63,#2
SRC
cat >mops.S <<'SRC'
.arch_extension mops
helper:
    mrs x2, dczid_el0
    tbz x2, 4, 1f
    tst x3, #((1 << 14) - 1)
    ret
1:  dc zva, x0
    ret
.type helper, %function
.size helper, .-helper
.p2align (5)
.global bulk
bulk:
    b helper
    cpypwn [x4]!, [x5]!, x6!
    cpymwn [x4]!, [x5]!, x6!
    cpyewn [x4]!, [x5]!, x6!
    cpyp [x12]!, [x3]!, x7!
    cpym [x12]!, [x3]!, x7!
    cpye [x12]!, [x3]!, x7!
    setp [x0]!, x1!, x2
    setm [x0]!, x1!, x2
    sete [x0]!, x1!, x2
    setpt [x3]!, x4!, xzr
    setmt [x3]!, x4!, xzr
    setet [x3]!, x4!, xzr
    ret
.type bulk, %function
.size bulk, .-bulk
.global strong
.set strong, bulk
.weak fallback
.set fallback, strong
later:
    b later
.arch_extension nomops
SRC
cat >address.S <<'SRC'
.macro page_load dst:req, sym:req, tmp=
    .ifb \tmp
        adrp \dst, \sym
        ldr \dst, [\dst, :lo12:\sym]
    .else
        .ifnb \tmp
            adrp \tmp, \sym
            ldr \dst, [\tmp, :lo12:\sym]
        .else
            nop
        .endif
    .endif
.endm
.global entry
entry:
    page_load x16, slot
    page_load x17, slot + 8
    page_load x18, slot- 16
    add x0, x0, #:lo12:entry+1
    ubfiz w1, w2, #2, #8
    ubfiz x3, x4, #60, #4
    .inst (0xd503201f | ((!!1) << 8))
    mov x5,#(-1 < 0)
    mov x6,#(3 > (1 << 3))
    bl work
    page_load w1, count, x2
    adrp x0, entry
    add x0, x0, :lo12:entry
    ldrsh x3, [x2, :lo12:offset]
    ldrsw x4, [x2, :lo12:next]
    strb w5, [x6, :lo12:flag]
    strh w7, [sp, :lo12:data]
    str x0, [x16, :lo12:slot]
    b finish
SRC
cat >idle.S <<'SRC'
.pushsection .hot.idle, "ax", %progbits
.balign 128
.global wait_for_event
wait_for_event:
    yield
    sevl
    wfe
    bl service_event
    wfi
    sev
    .balign 16
    ret
.type wait_for_event, %function
.size wait_for_event, .-wait_for_event
.popsection
SRC
cat >wakeup.S <<'SRC'
.pushsection ".early.wakeup", "aw"
.balign 64
.global wakeup
wakeup:
    movz x0, #0x1234
    movk x0, #0xabcd, lsl #48
    movn w1, 65535, lsl 16
    movz x2, 9, lsl 32
    movk w3, #0
    .balign 32
1:  cbz x0, 1b
    ret
.size wakeup, .-wakeup
.popsection
SRC
for src in comma.S suffix.S padded-immediate.S vector-more.S vector-constants.S extensions.S literal-vectors.S inline-data.S inline-start.S inline-only.S table.S extended.S readonly.S replicate.S vector-alias.S vectors.S serials.S varargs.S symbol-chain.S long-condition.S partial-align.S resume-text.S section-offsets.S section-fields.S secondary.S memtag.S expressions.S system.S exceptions.S max-exceptions.S kvm.S pool.S implicit-pool.S notes.S records.S traps.S suspend.S nested.S switch.S vector-entries.S combined.S alternatives.S mops.S address.S idle.S wakeup.S arith.S stack.S bits.S crc.S loop.S prefix.S macros.S logical.S masks-*.S "$root/tests/aarch64/text-asm-memory.S"; do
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
for gap in ' ' '/**/'; do
    printf '#define DEST v4\nmov DEST%s.d[0], x8\n' "$gap" >bad.S
    reject
done
for change in 's/\.align 3/.align 2/' 's/fixup before, 99f/fixup missing, 99f/' \
              's/), (/), 4 + (/' 's/mrs x1, isr_el1/msr isr_el1, x1/' \
              's/daifclr, #4/daifclr, #16/' 's/daifset, #0xf/daifset, x0/' \
              's/\.set \.Lmode, 1/.set .Ldone, 1/'; do
    sed "$change" kvm.S >bad.S
    reject
done
for change in 's/\.rept 5/.rept 65/' 's/\.endr/.endr extra/' 's/\.byte 0/.byte 4/' \
              's/1b - 0b/1b - 9b/' 's/\.org 0b + 160/.org 0b + 16/' \
              's/\.org 0b + 160/.org 0b + 165/' 's/11b-10b/11b-1b+4/' \
              's/b \. + 4/b . + 6/' 's/\.ltorg/.ltorg 4/' 's/\.rept 5/.rept 0/'; do
    sed "$change" vector-entries.S >bad.S
    reject
done
for change in 's/\.long 2f/.long 5f/' 's/\.asciz/.asciiz/' 's/\.balign 4/.balign 5/' \
              's/\.popsection/.text/' 's/@note/@unknown/' 's/^empty$/nop/'; do
    sed "$change" notes.S >bad.S
    reject
done
for change in 's/PREL32/PREL64/' 's/\.reloc 4/.reloc 8/' 's/\.reloc 4/.reloc 1/' \
              's/\.reloc 4/.reloc 0/' 's/data_begin +/unknown +/' 's/\.word 0/nop/'; do
    sed "$change" records.S >bad.S
    reject
done
for change in 's/\.string/.byte/' 's/aMS/aM/' 's/progbits, 1/progbits, 2/' \
              's/3b -/4b -/' 's/\.long 2f/.long 1b/' 's/\.short 3/.short 65536/' \
              's/brk 0x400/brk 65536/' 's/> 12/> 8/' 's/\.align 2/.align 4/'; do
    sed "$change" traps.S >bad.S
    reject
done
cp max-exceptions.S bad.S
echo 'recover 1b, 2b' >>bad.S
reject
for change in 's/\.align 2/.align 3/' 's/\.short (5)/.short (65536)/' \
              's/\.Lright << 5/.Lright << 16/' 's/\.Lleft << 0/.Lleft << 15/' \
              's/\.Lleft << 0/.Lmissing << 0/' 's/recover 1b, 2f/recover 1b, 3f/' \
              's/\.long/\.quad/' 's/ - \.)/ - . + 1)/' 's/\.popsection/.text/' \
              's/cpyfprt/cpyfpxx/' 's/cpyfmrt/cpyf/'; do
    sed "$change" exceptions.S >bad.S
    reject
done
# Refuse malformed records, incomplete subsections, invalid .org changes
# and unsupported repetition bodies instead of shortening the section.
for change in 's/\.word 13f/\.word 15f/' 's/\.byte 14f-13f/\.byte 14f-11f/' \
              's/\.byte 12f-11f/.byte 12f-11f+1/' 's/record 77/record 65536/' \
              's/\.word 11f - \./.word 11f/' 's/\.popsection/.text/' \
              's/\.subsection 1/.subsection 2/' 's/12b-11b) \/ 4/12b-11b) \/ 2/' \
              's/12b-11b) \/ 4/12b-11b) \/ 0/' 's/^    nop$/    wfe/' \
              's/\.org \./.org . + 4/' 's/\.previous/.align 2/'; do
    sed "$change" alternatives.S >bad.S
    reject
done
for stmt in '.pushsection ".more","ax"; nop' '.section ".other","aw"; .text; .section ".other","a"' \
            '.long .Lend - .Lmissing' '.byte 1; ret' '.balign 131072' '.ascii "bad\y"' \
            '.set .Lalias, -32 + target - .other; target: ret' '.word .Lunknown' \
            '.space 65536' '.short 0x10000' '.quad missing + 3'; do
    printf '.section ".first","ax"\nnop\n%s\n' "$stmt" >bad.S
    reject
done
# Reject conflicting sections, unfinished pushes and unsupported nesting.
for stmt in '.section ".only","ax"; nop; .popsection' '.section ".only","ax"; nop; .text; .popsection' \
            '.macro x; .ifc one; nop; .endif; .endm; x' '.macro x; .ifnc one,two; bad; .endif; .endm; x' \
            '.popsection' '.pushsection .x,"ax"; nop' '.pushsection .x,"az"; ret; .popsection' \
            '.pushsection .x,"ax"; ret; .popsection; nop' '.pushsection .x,"ax"; .text; nop; .popsection' \
            '.pushsection .x,"ax"; .pushsection .y,"ax"; ret; .popsection; .popsection' \
            'nop; .pushsection .x,"ax"; ret; .pushsection .y,"ax"; ret; .popsection; .popsection' \
            'nop; .pushsection .x,"ax"; ret; .popsection; .pushsection .x,"a"; ret; .popsection' \
            'nop; .pushsection .x,"ax"; ret; .popsection; .section .rodata,"a"; .word 1' '.pushsection .text,"ax"; ret; .popsection' \
            '.pushsection .x,"aw",%nobits; nop; .popsection' 'movz w2, 65536' 'movk sp, #1' \
            'movn w3, #1, lsl 32' 'movz x1, 1, lsl 64' 'movk x2, #1, lsl #8' 'wfi x0'; do
    printf '%s\n' "$stmt" >bad.S
    reject
done
# Invalid addressing modes must be rejected by both assemblers.
for stmt in 'ldp x0,x1,[x1,16]!' 'stp w2,w3,[x2],-8' 'ldp w0,w1,[x3],256' \
            'stp x1,x2,[sp,-520]!' 'ldpsw w0,w1,[sp]' 'ldpsw x0,x1,[sp,2]' \
            'ldnp x0,x1,[sp],16' 'stnp w0,w1,[sp,4]!' 'ldp x0,x1,[sp,x2]' \
            'ldrsw w0,[x1]' 'ldrsb w0,[x0],1' 'ldrsh x1,[sp,8192]' 'ldrsw x2,[sp,257]' \
            'ldrsb x0,[sp,-257]' 'ldrsw x2,[sp,256]!' 'ldur x0,[sp,256]' \
            'ldursb x0,[sp],1' 'sttrb w0,[x1,x2]' 'ldtrsw w0,[x1]' 'strsb w0,[x1]' \
            'ldr x0,[sp,w1]' 'ldr x0,[sp,sp]' 'str x0,[x1,x2]!' 'ldrh w0,[x1,x2],2' \
            'ldrb w0,[x1,x2,lsl #1]' 'ldrsw x0,[x1,x2,lsl #3]' 'str w0,[x1,x2,lsl]' \
            'ldr x0,[x1,x2,uxtw]' 'strh w0,[x1,w2,sxtx]' 'ldrsb x0,[x1,w2,lsl #0]'; do
    printf '.text\nnop\n%s\n' "$stmt" >bad.S
    if clang "${flags[@]}" -c bad.S -o expected.o 2>clang.log; then
        echo "clang accepted $stmt" >&2
        exit 1
    fi
    reject
done

# Pre-expanded weak function alias and Linux export directives. Compare the
# complete ELF, including local mapping symbols, weak size and ABS64 target.
cat >alias.S <<'SRC'
.text
.globl impl ; .balign 8 ; impl:
    nop
    ret
.type impl STT_FUNC ; .set .Llen, .-impl ; .size impl,.Llen
.weak entry ; .set entry,impl
SRC
record='.section ".export_symbol","a" ; __export_symbol_entry: ; .asciz "" ; .ascii "" "\0" ; .balign 8 ; .quad entry ; .previous'
cat alias.S >export.S
printf '%s\n' "$record" >>export.S

# Both relocation sections, nonzero alias address, two export records, and
# code resumed after .previous. Exercise the older .asciz namespace too.
cat >exports.S <<'SRC'
.text
    bl external
.global worker
.type worker,%function
worker: ret
.weak action
.set action,worker
.size worker,.-worker
.section ".export_symbol","a"
__export_symbol_action: .asciz "GPL"
.ascii "SUBSYSTEM" "\0"
.balign 8
.quad action
.previous
    bl action
.section ".export_symbol","a"
__export_symbol_worker:
.asciz ""
.asciz "API"
.balign 8
.quad worker
.previous
    ret
SRC

# Fill both the export table and the 128-byte string payload exactly.
printf -v ns '%0126d' 0
export_function() {
    printf '.global fn%s ; .type fn%s,%%function ; fn%s: ret\n' "$1" "$1" "$1"
    printf '.section ".export_symbol","a" ; __export_symbol_fn%s: .asciz "" ; .asciz "%s" ; .balign 8 ; .quad fn%s ; .previous\n' "$1" "$2" "$1"
}
for i in {1..64}; do export_function "$i" "$ns"; done >full.S
for src in alias.S export.S exports.S full.S; do
    clang "${flags[@]}" -c "$src" -o expected.o
    assemble "$src"
    cmp expected.o actual.o
done

cat full.S >bad.S
export_function 65 "" >>bad.S
reject
export_function 1 "${ns}X" >bad.S
reject

for stmt in '.weak x' '.weak x ; x: ret' '.weak x ; .set x,missing' \
            '.weak x ; .set x,entry' '.weak x ; .set x,x' '.weak x ; .set x,.Llen' \
            '.weak x ; .set x,impl+4' '.weak x ; .equ x,impl' '.set entry,impl' \
            '.global entry' '.weak impl' '.set x,impl' '.weak .Lx ; .set .Lx,impl' \
            '.global raw ; raw: nop ; .weak x ; .set x,raw' \
            '.previous' '.quad impl' "${record/entry:/impl:}" "${record/quad entry/quad missing}" \
            "${record/balign 8/balign 4}" "${record/quad entry/quad entry+4}" \
            "${record/.asciz/nop ; .asciz}" "${record/previous/text}" "${record% ; .previous}" \
            "${record/\\0/\\1}" "${record/\\0/}" "${record/\",\"a\"/\",\"aw\"}" \
            "$record ; $record" "$record ; bl __export_symbol_entry"; do
    cat alias.S >bad.S
    printf '%s\n' "$stmt" >>bad.S
    reject
done

for stmt in '.rept 2; .byte 0' '.rept 16385; .byte 0; .endr' '.rept 2; invalid; .endr' \
            '.byte -129' '.short -32769' '.word -2147483649' '.quad missing' '.fill 16385,1,0' '.fill 16384,1,0; .byte 0' '.byte 256' \
            '.octa 0x1ffffffffffffffffffffffffffffffff' '.octa 0x' '.align 32' '.short 65536' '.word 0x100000000' '.text; ret' '.Litem: nop' \
            '.Litem: .quad 0; .Litem: .quad 1' '.fill 1,1,256' '.word 1,'; do
    printf 'ret\n.section ".rodata","a"\n%s\n' "$stmt" >bad.S
    reject
done
for stmt in 'add x0,x1,x2,sxtw' 'add x1,x2,w3,uxtw 5' 'add x1,x2,w3,lsl #1' \
            'sub w1,w2,x3,sxtx' 'cmp x1,w2,foo' 'sub x1,xzr,w3,uxtw' \
            'prfm pldl1strm,[xzr]' 'prfm pldl4keep,[x1]' 'prfm pstl1keep,[x1,#4]' \
            'prfm plil2keep,[x2,#32768]' 'prfm pldl1strm,[x3],#8' \
            '.macro f; .irp n,0,1; nop; .endm; f' '.macro f; .irp n,0,; nop; .endr; .endm; f' \
            '.macro f; .irp n,0,1; unsupported; .endr; .endm; f' 'ldp d1,s2,[x3]' 'stp q1,q2,[x3,8]' 'ldp s1,s1,[sp]' 'ldp d1,d2,[sp,512]' \
            'ld1r {v0.2d}, [x1], #16' 'ld1r {v0.2d,v1.2d}, [sp]' 'ld1r {v2.4s}, [xzr]' \
            'b .Ldata; .section ".rodata","a"; .Ldata: .word 7' 'scratch .req v0; add x1,scratch,x2' 'tmp .req v0; tmp .req v1' \
            'tmp .req x0; add tmp.4s,v2.4s,v3.4s' 'tmp .req s0; mov tmp.16b,v1.16b' \
            'ldr s4,[x5, #257]' 'ldr s3,[x4, #16384]' 'ldr q1,[xzr]' 'str d3,[x2,#256]!' \
            'sha256h q1,q2,v3.4s' '.arch armv8-a+crypto; sha512h q1,q2,v3.2d' \
            '.arch armv8-a+sha3; sha512h q1,q2,v3.4s' '.arch armv8-a+sha3; sha256su0 v0.2s,v1.2s' \
            'ld2r {v2.8b},[x0]' 'ld3r {v0.4s-v2.4s},[x0],#16' 'ld4r {v0.4s-v4.4s},[x0]' \
            'tbl v1.8b,{v2.16b-v6.16b},v1.8b' 'tbx v0.8b,{v31.16b,v2.16b},v2.8b' \
            'trn1 v1.2d,v1.2d,v2.4s' 'ld1 {v0.1q},[x1]' 'pmull v0.1q,v1.1d,v2.1d' \
            '.arch armv8-a+aes; pmull2 v1.1q,v2.1d,v3.1d' 'pmul v0.4h,v0.4h,v1.4h' \
            'fmov s0,x0' 'mov w0,v0.h[1]' 'mov sp,v0.d[1]' 'smov x0,v1.d[1]' 'smov w1,v1.s[0]' \
            'sminv s0,v0.2s' 'sminv b1,v2.8h' 'sshr v2.4s,v1.4s,#33' 'ror x1,x2,#64' \
            'cmp x3,#-4097' 'stp d0,d1,[sp,8],16' 'ldp s2,s3,[sp],#6' 'adr w2,1f; 1: ret' \
            'sha1c q0,s1,v2.4s' '.arch armv8-a+aes; sha1m q1,s2,v3.4s' \
            '.arch armv8-a+crypto; sha1c q0,d1,v2.4s' '.arch armv8-a+crypto; sha1p q0,s1,v2.2s' \
            '.arch armv8-a+crypto; sha1su0 v0.8h,v1.8h,v2.8h' \
            'mov v0.h[1],v1.b[0]' 'mov v2.h[3],v1.h[8]' 'movi v2.2d,#0xfe' \
            'pmull2 v3.8h,v2.8b,v1.8b' 'pmull v3.4h,v2.8b,v1.8b' 'tbl v0.16b,{v1.8b},v2.16b' \
            'ld1 {v0.16b,v2.16b}, [x1]' 'ld1 {v1.4s-v5.4s}, [x0]' 'ld1 {v0.4s-v3.4s}, [x0], #16' \
            'ld1 {v1.4s,v2.16b}, [x0]' 'st1 {v1.8h}, [xzr]' 'st1 {v2.4s}, [x0], w1' \
            'add v32.4s,v0.4s,v0.4s' 'add v0.1d,v0.1d,v0.1d' 'mov v0.d[2], x0' \
            'mov v1.s[1], x2' 'umov x0,v1.s[1]' 'umov w1,v2.b[16]' 'dup v0.2d,w0' \
            'movi v2.16b,#7,lsl #8' 'movi v0.4h,#1,lsl #16' 'orr v1.8h,#2,lsl #3' \
            'orr v2.4s,#0x100' 'orr v3.2d,#2' 'orr v1.2s,#3,lsl #32' \
            'movi v1.4s,#256' 'add v1.8h,v2.8h,v3.4s' 'sri v1.4s,v2.4s,#0' \
            'shl v1.2d,v1.2d,#64' 'ext v1.8b,v2.8b,v3.8b,#8' 'rev32 v1.4s,v2.4s' \
            'aese v0.16b,v1.16b' '.arch armv8-a+crypto; aesmc v1.8b,v2.8b' \
            '.arch armv8-a+crypto; .arch armv8-a; aesd v1.16b,v2.16b'; do
    printf '.text\nnop\n%s\n' "$stmt" >bad.S
    reject
done
for stmt in 'stg xzr,[x1]' 'ldg sp,[x1]' 'ldg x1,[xzr]' 'stgm sp,[x2]' 'ldg x1,[x2],#16' \
            'stgm x1,[x0,#0]' 'ldgm x1,[x2,#16]' 'stg x0,[x1]!' 'ldg x0,[x1,#16]!' \
            'stzg x1,[x2,#4096]' 'stg x0,[x1],#8' 'st2g w0,[x1]' 'dc gzva, sp' \
            '.arch_extension nomemtag; stgm x0,[x1]' '.arch armv8-a; ldg x0,[x1]'; do
    printf '.arch armv8.5-a+memtag\n%s\n' "$stmt" >bad.S
    reject
done
for stmt in 'stg x1,[x0]' 'dc gzva, x0' 'movz x1,:abs_g1_s:0x80000000' 'movk x0,:abs_g3:1' 'movz w0,:abs_g1_s:2' \
            'movz x0,:abs_g2_s:missing' 'movk x0,:abs_g0_nc:3,lsl 16' 'mov x0,0b123' \
            '.inst 0x100000000' '.inst 1+2 extra' 'add x0,x1,#(4 +)' 'mov x0,#(1 >> 64)' \
            'mov x1,#(1 < )' 'mov x2,#(0 && )' 'mov x2,#((2 << 1)' 'mov x2,#(2 << 1))' \
            '.type undefined STT_NOTYPE' 'x: nop; y: ret; .org . - (y - x) + 8' \
            'msr ctr_el0, x0' 'msr MPIDR_EL1, x2' 'mrs w0, ctr_el0' 'mrs x0, oslar_el1' \
            'msr sctlr_el1, sp' 'msr S3_8_C2_C0_3, x0' 'ic iallu, x1' 'dc civac, w1' \
            'tlbi vmalle1, x0' 'dsb nonsense' 'isb ish' 'dmb' 'ubfm w0,w1,32,2' \
            'bfm x0,x1,0,64' 'sbfm w0,x1,0,2' 'cpyp [x0]!, [x1]!, x2!' '.arch_extension mops; cpyp [x0], [x1]!, x2!' \
            '.arch_extension mops; setp [x0]!, x0!, x1' '.arch_extension mops; cpym [x0]!, [x1]!, x1!' \
            '.arch_extension mops; cpyewn [x0]!, [x0]!, x2!' '.arch_extension mops; setp [x0]!, x2!, x0' \
            '.arch_extension mops; setmt [x0]!, w1!, x2' '.arch_extension mops; sete [xzr]!, x1!, x2' \
            '.arch_extension mops; .arch_extension nomops; sete [x0]!, x1!, x2' \
            'sys 8,c1,c2,3' 'sys 3,c1,c16,3,x0' 'sys 1,c0x7,c0,1' 'sys 1,c0,c2,1,w1' \
            'sys 0,c0,c2,8' 'sys 0,c1,,2' 'sys 3,c1,c2,1,' 'sys 0,c2,c4,2,sp' \
            'mrs w0, dczid_el0' 'dc zva, w1' 'tst x0, #((1 << 14) - 1' \
            'adrp w0, target' 'adrp sp, target' 'adrp x4, .Llocal' 'adrp x0, 5f' \
            'adrp x0, sym+missing' 'adrp x0, sym+-8' 'ubfiz w1,w2,#25,#8' 'ubfiz x2,x1,#8,#0' 'ldr x0,[x0,:lo12:slot]!' 'ldr x0,[x0,:got_lo12:slot]' \
            'ldp w1,w2,[x3,:lo12:slot]' 'ldur x1,[x2,:lo12:slot]' 'str x1,[x2,:lo12:]' \
            'sub x0,x0,:lo12:slot' 'add xzr,x0,:lo12:slot' 'add x0,x1,:lo12:.Llocal' \
            '.macro bad; .ifb; ret; .endm; bad' '.macro bad; .endif; .endm; bad' \
            '.macro bad; .ifb; .else; .else; .endif; .endm; bad' \
            '.macro bad; .ifnb yes; invalid; .endif; .endm; bad' \
            '.macro bad; .ifnb yes; .if undefined; .endif; .endif; .endm; bad' \
            '.if 1; .else; .elseif 2; .endif' '.if 1; nop' '.if 1; .else; .else; .endif' \
            '.if 0; .ifzz 1; .endif; .endif' '.ifdef; .endif' 'mov x0, #(1/0)' 'mov x0, #(4%0)' \
            'stxr w1,w1,[x2]' 'stlxr w0,x1,[x0]' 'ldaxr x2,[x3,#8]' 'ldxr w2,[xzr]' \
            'stxr x1,x2,[x3]' '.unreq absent' '.set .Lab, .Lmissing' 'tlbi vaae1, w0' \
            'neg w0,w1,lsl 32' 'cmp x1,1-4098' 'add x0,x0,4294967295+2' \
            'smc #65536' 'svc -1' 'hvc #4 extra' 'bne .Lmissing' 'b .Lmissing' 'cbnz x3,1f' 'b 2b' '.Lx: nop; .Lx: ret' 'b.eq .Lmissing' \
            'ldr x1, =123' 'ldr x2, =.Lmissing' 'ldr w3, =bare' 'ldr x0, =foo; .ltorg; ret' \
            'msr id_aa64mmfr1_el1,x0' 'msr oslsr_el1,x2' 'msr spsel,#2' 'sbfx w1,w2,1,32' \
            'sbfx x0,x1,#3,0' 'ldr x0, =foo+4' 'ldr x0, =foo; foo: ret' \
            'add x1,x2,w3' 'sub x3,sp,x0,lsl #5' 'add sp,sp,x1,asr #1' 'sub sp,xzr,x2' 'add x0,xzr,#3' 'add w3,w5,#4097' 'add x0,x1,#1,lsl 13' 'sub x0,x1,#16777216' \
            'add x1,x2,#1 junk' 'ldp x0,x0,[sp]' 'ldr x2,[x2],#8' 'str w1,[xzr]' \
            'stp w0,w2,[x3,#3]' 'mov sp,xzr' 'mov w1,#0x12340001' 'mov x0,#4294967299' \
            'mov x1,#(1 << 64)' 'lsr w1,w2,#32' 'bfi x0,x1,#63,#2' 'tbz w0,#32,1f; 1: nop' 'ret w1' \
            'crc32b w0,w1,w2' '.arch armv8-a+crc; crc32cx w0,w1,w2' \
            '.macro wrap, a,b; nop; .endm; wrap x0,x1,x2' '.macro f; ret' \
            '.macro f a:vararg,b; nop; .endm' '.macro f a:vararg=1; nop; .endm' \
            '.set COUNT,unknown' '.set COUNT,1; .equ COUNT,2' '.set A,2; A: nop' \
            '.macro f a:req,b=1; nop; .endm; f ,2' '.macro f a:req; nop; .endm; f' \
            '.macro f a,b; nop; .endm; f c=x0' '.macro f a,b; nop; .endm; f a=x0,x1' \
            '.macro f a,b; nop; .endm; f x0,a=x1' '.macro f a,a; nop; .endm' \
            '.macro f a; mov x0,\ab; .endm; f x1' '.macro f a; nop; .endm; f (1' \
            '.macro f a; nop; .endm; f x0,' '.macro f; nop; .endm; .word missing; f' \
            '.macro f; nop; .word 0x100000000; .endm; f' '.macro f; nop; .endm; f; bad' \
            '.macro f a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w,x,y; nop; .endm' \
            '.macro f; g; .endm; .macro g; f; .endm; f' \
            '.macro f; f; .endm; f' '.irp x,1,2; nop' 'pmull v0.1q,v1.1d,v2.1d' \
            '.section .data' '.word 7,' '.balign 3' '.p2align 13' '.size missing,.-missing'; do
    printf '.text\nnop\n%s\n' "$stmt" >bad.S
    reject
done
for stmt in 'stset x0,[x1]' '.arch_extension lse; .arch_extension nolse; stadd x2,[sp]' \
            '.arch_extension lse; stset x1,[xzr]' '.arch_extension lse; stclr x1,[x2,#3]' \
            '.arch_extension lse; stsetl sp,[x3]' 'tlbi vae1,w2' 'tlbi vale1' \
            'ldr q1,[x2],#-257'  'str q1,table' 'ldr d1,[x2,#4],#8' \
            'cmtst v1.2d,v2.4s,v3.2d' 'bsl v0.2d,v1.2d,v2.2d' 'not v0.4s,v1.4s' \
            'adc w1,w2,x3' 'adcs sp,x2,x3' 'sbc x0,x1,#4' 'sbcs x1,x2,x3,lsl #1' \
            '.extern' '.extern 1' '.extern a,b' '.type .Lbad, %unknown' \
            '.quad 0x10000000000000000' '.long -2147483649' '.asciz "bad\\n"' \
            'mov d3,v4.s[1]' 'mov s2,v1.s[4]' 'mov q0,v1.d[1]'; do
    printf '.text\nnop\n%s\n' "$stmt" >bad.S
    reject
done
for stmt in 'and x1,x2,#0'  'tst w1,#-1' 'orr x0,x1,#0xffffffffffffffff' \
            'bic w0,w1,#0' 'eor x0,x1,#0x101' 'ands w3,w4,#0x83838381' \
            'and w1,w2,#0x100000001' 'orr x1,x2,#0x10000000000000001' \
            'mov x1,#18446744073709551616' 'mov x1,#(1 << )' 'mov sp,#0' \
            'mov xzr,#0x0101010101010101' 'and xzr,x1,#7' 'ands sp,x1,#7' \
            'orr sp,x0,x1' 'bic x0,sp,#7' 'tst wsp,#1' 'mvn x0,#1' \
            'bics x0,x1,w2' 'orn w0,w1,w2,lsl #32' 'eon x0,x1,x2,ror 64' \
            'tst x0,x1,rol #1' 'and x0,x1,#1,lsl #2' 'and x0,x1,##1' \
            'ccmp x0,#32,#0,eq' 'ccmn w0,#-1,#1,mi' 'ccmp w0,w1,#16,eq' \
            'ccmn x0,x1,-1,ne' 'ccmp x0,w1,0,eq' 'ccmp sp,x0,0,eq' \
            'ccmn x0,sp,0,eq' 'ccmp x0,#1,#0,xx' 'ccmp x0,#1,eq' \
            'csinc x1,w2,x3,eq' 'csinv x1,x2,w3,ne' 'csneg sp,x1,x2,cc' \
            'csel x1,x2,sp,lo' 'cset w0,al' 'csetm x1,nv' 'cneg w0,w1,al' \
            'cinv x0,x1,nv' 'cinc w1,w2,bad' 'cneg x0,w1,eq' 'cset w1,eq,ne'; do
    printf '.text\nnop\n%s\n' "$stmt" >bad.S
    reject
done
printf 'mov x0,#%s1%s\n' "$(printf '(%.0s' {1..65})" "$(printf ')%.0s' {1..65})" >bad.S
reject
# op383 and op422 collide with nop in the macro index.
printf '.macro op383; nop; .endm\n.macro op422; ret; .endm\n.macro op383; ret; .endm\n' >bad.S
reject
printf '.macro m%s; nop; .endm\n' {1..129} >bad.S
echo ret >>bad.S
reject
printf '.macro f arg; \\arg; .endm\nnop\nf "%4094snop"\n' '' >bad.S
reject
printf 'nop\n%.0s' {1..4097} >bad.S
reject
printf 'b .Ltarget\n%.0s' {1..513} >bad.S
echo '.Ltarget: ret' >>bad.S
reject
printf '.L%s: nop\n' {1..641} >bad.S
reject
echo 'AArch64 text assembler parity and rejection tests passed'
