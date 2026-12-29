// Independent Windows unwind description of the optimized A64Emitter sequence
// for int f(void) { return callee() [+ 1]; }. The body temporarily moves SP.
.text
.macro wrapper name, increment
.globl \name
.def \name
.scl 2
.type 32
.endef
\name:
.seh_proc \name
    stp x29, x30, [sp, #-16]!
    .seh_save_fplr_x 16
    mov x15, sp
    .seh_nop
    mov x29, x15
    .seh_set_fp
    .seh_endprologue

    mov x11, x15
    subs x15, x15, #16
    and sp, x15, #-16
    movn x9, #15
    and x15, x15, x9
    and sp, x15, #-16
    stur x11, [x15]
    movz x8, #0, lsl #48
    bl callee
    mov x15, sp
    mov x8, x0
    ldur x15, [x15]
    and sp, x15, #-16
    sxtw x8, w8
.if \increment
    adds w8, w8, #1
    sxtw x8, w8
.endif

    .seh_startepilogue
    mov sp, x29
    .seh_set_fp
    ldp x29, x30, [sp], #16
    .seh_save_fplr_x 16
    mov x0, x8
    .seh_nop
    .seh_endepilogue
    ret
.seh_endproc
.endm

.globl answer
.def answer
.scl 2
.type 32
.endef
answer:
    mov w0, #42
    ret
wrapper increment, 1
wrapper forward, 0
