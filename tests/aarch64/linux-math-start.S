// QEMU virt, EL1. Give kernel stack-protector loads a private task page.
// All bytes in the page are zero, so any fixed offset up to 4088 works.
.global _start
_start:
    ldr x0, =0x41000000
    mov sp, x0
    ldr x2, =0x41100000
    msr sp_el0, x2
    // Identity-map guest RAM as normal memory for unaligned C accesses.
    ldr x0, =0x41200000
    ldr x1, =0x40000701
    str x1, [x0, #8]
    dsb sy
    msr ttbr0_el1, x0
    mov x1, #0xff
    msr mair_el1, x1
    ldr x1, =0x803519
    msr tcr_el1, x1
    isb
    tlbi vmalle1
    dsb sy
    isb
    mrs x1, sctlr_el1
    orr x1, x1, #1
    msr sctlr_el1, x1
    isb
    bl compare
    mov x1, x0
    cbnz x0, report
    adr x1, success
report:
    mov x0, #4
    hlt #0xf000
    mov x0, #0x18
    adr x1, exit_block
    hlt #0xf000
    b .
.global __stack_chk_fail
.global __warn_printk
__stack_chk_fail:
__warn_printk:
    adr x1, error
    b report
success: .asciz "MATH_OK\n"
error: .asciz "stack protector or warning\n"
.balign 8
exit_block: .quad 0x20026,0
