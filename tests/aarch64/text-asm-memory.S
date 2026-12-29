.text
.globl transfer
transfer:
    from_ptr .req x5
    to_ptr .req x6
    idx .req x7
    narrow .req w8
    ldp x0,x1,[from_ptr,64]!
    stp x0,x1,[to_ptr],16
    ldp x2,x3,[from_ptr],-512
    stp x2,x3,[to_ptr,-64]!
    ldp w0,w1,[sp,#-256]!
    stp w0,w0,[sp],#252
    ldpsw x0,x1,[sp,-256]!
    ldpsw x2,x3,[from_ptr],#252
    ldpsw x9,x10,[sp,4]
    ldnp w0,w1,[from_ptr,-256]
    stnp xzr,xzr,[to_ptr,#24 - 128]
    stnp x2,x3,[sp,504]
    ldr x0,[from_ptr,idx]
    str x0,[to_ptr,idx,lsl #3]
    ldr w0,[sp,narrow,uxtw #2]
    str w0,[to_ptr,narrow,sxtw]
    ldrb w0,[from_ptr,idx]
    strb w0,[to_ptr,idx,lsl #0]
    ldrh w0,[sp,idx,sxtx #1]
    strh w0,[to_ptr,narrow,uxtw]
    ldr x0,[from_ptr,-8]
    str w0,[to_ptr,3]
    ldrb w0,[from_ptr],1
    strh w0,[to_ptr,-2]!
    ldrsb x0,[from_ptr,4095]
    ldrsb w1,[from_ptr,-256]
    ldrsb x2,[from_ptr,narrow,sxtw #0]
    ldrsb w3,[from_ptr,xzr,sxtx]
    ldrsh w0,[from_ptr,#8190]
    ldrsh x1,[from_ptr,255]!
    ldrsh w2,[from_ptr],#-256
    ldrsh x3,[from_ptr,idx,lsl 1]
    ldrsw x0,[from_ptr,16380]
    ldrsw x1,[from_ptr,-5]
    ldrsw x2,[from_ptr,narrow,sxtw #2]
    ldrsw x3,[from_ptr],4
    ldur x0,[sp,8]
    stur x0,[sp]
    ldurb w1,[from_ptr,255]
    sturb w1,[to_ptr,-256]
    ldurh w0,[from_ptr,2]
    sturh w0,[to_ptr,4]
    ldursb w1,[sp,0]
    ldursh x2,[sp,8]
    ldursw x3,[sp,-1]
    ldtr x0,[from_ptr,8]
    sttr w0,[to_ptr,-4]
    ldtrb w1,[from_ptr]
    sttrb wzr,[to_ptr,-1]
    ldtrh w1,[from_ptr,2]
    sttrh w1,[to_ptr]
    ldtrsb x1,[sp,255]
    ldtrsh w2,[sp,-256]
    ldtrsw x3,[sp,0]
    ret
