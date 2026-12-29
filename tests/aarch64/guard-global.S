.data
.balign 8
.global __stack_chk_guard
__stack_chk_guard: .quad 0x12345678

.text
.global _start
_start:
    mov x0, #4
    bl guarded
    cmp x0, #11
    b.ne fail
    mov x0, #42
    bl guarded
fail:
    mov x0, #1
    b exit
.global consume
consume:
    cmp x1, #42
    b.ne 1f
    ldr x2, =__stack_chk_guard
    str xzr, [x2]
1:  ldrb w0, [x0]
    add x0, x0, x1
    ret
.global __stack_chk_fail
__stack_chk_fail:
    ldr x2, =__stack_chk_guard
    ldr x0, [x2]
    cbnz x0, fail
exit:
    mov x8, #93
    svc #0
