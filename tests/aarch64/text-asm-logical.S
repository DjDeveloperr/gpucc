.text
.globl masks
masks:
    mov x0, 0x0101010101010101
    mov x1, #0x8080808080808080
    mov x2, #~0
    mov w3, -1
    mov w4, #0x10001
    mov x5, #4294967296
    mov x6, #(1 << 63)
    mov x7, #0xffffabcdffffffff
    mov w8, #0xffff0000
    mov xzr, #0
    mov wsp, #0x0f0f0f0f
    and sp, x0, #-16
    and x1, x2, 4096 - 1
    orr x3, x4, 0x7f7f7f7f7f7f7f7f
    eor w5, wzr, #0x80000001
    ands xzr, x6, #0xff00000000000007
    tst w7, #~15
    bic x8, x9, 15
    bics w10, w11, #0xff00ff00
    orn w12, w13, #0x55555555
    eon x14, x15, #0x1111111111111111
    bic x16, x17, x18
    bics w19, w20, w21, lsr #31
    orn x22, x23, x24, asr 63
    eon w25, w26, w27, ror #12
    mvn x28, x29, lsl #5
    tst x30, x0, lsl 7
    orr x1, x2, x3, lsl #32
    ret

.globl predicates
predicates:
    ccmp w0, wzr, #4, ne
    ccmp x1, 0, 0, eq
    ccmp xzr, #31, #15, pl
    ccmn x2, x3, 8, al
    ccmn w4, #1, #2, nv
    csel x5, x6, xzr, cc
    csinc w7, w8, w9, hs
    csinv x10, x11, xzr, hi
    csneg w12, w13, w14, ls
    csel x15, x16, x17, nv
    cset w18, ne
    csetm x19, cs
    cinc w20, w21, gt
    cinv x22, x23, le
    cneg w24, w24, lo
    cneg x25, xzr, vs
    ret
