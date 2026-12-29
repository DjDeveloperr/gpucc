.global _start
_start:
    ldr x0, =0x41000000
    mov sp, x0
    ldr x2, =0x41100000
    msr sp_el0, x2
    mov x1, #0x1234
    str x1, [x2, #1360]
    mov x0, #4
    bl guarded
    cmp x0, #11
    b.ne fail
    mov x0, #5
    bl unguarded
    cmp x0, #14
    b.ne fail
    mov x0, #3
    bl leaf
    cmp x0, #6
    b.ne fail
    // Change the guard during a call. Returning normally is a failure.
    mov x0, #42
    bl guarded
fail:
    adr x1, error
report:
    mov x0, #4
    hlt #0xf000
    mov x0, #0x18
    adr x1, exit_block
    hlt #0xf000
    b .
.global consume
consume:
    cmp x1, #42
    b.ne 1f
    mrs x2, sp_el0
    str xzr, [x2, #1360]
1:  ldrb w0,[x0]
    add x0,x0,x1
    ret
.global __stack_chk_fail
__stack_chk_fail:
    mrs x2, sp_el0
    ldr x2, [x2, #1360]
    cbnz x2, fail
    adr x1, pass
    b report
pass: .asciz "GUARD_OK\n"
error: .asciz "GUARD_FAILED\n"
.balign 8
exit_block: .quad 0x20026,0
