// Restoring division. RCX and R10 start as the dividend, and the
// quotient replaces it one bit at a time. RDX:R8 holds the remainder.
// No extra bit is needed, since each partial dividend is a prefix
// of the original 128-bit magnitude.
__device__ __noinline__ void a64_wide_divide(bool modulo, bool is_unsigned) {
    auto negate = [&](uint8_t high, uint8_t low) {
        a.test_rr64(low,low);
        a.setcc(CC_NE,RSI);
        a.neg64(low);
        a.neg64(high);
        a.sub_rr64(high,RSI);
    };
    auto magnitude = [&](uint8_t high, uint8_t low) {
        a.test_rr64(high,high);
        uint32_t done=a.jcc_rel32(CC_NS);
        negate(high,low);
        a.patch_branch(done,a.pos);
    };
    if (!is_unsigned) {
        a.mov_rr64(RDI,R10);
        if (!modulo) a.xor_rr64(RDI,R11);
        magnitude(R10,RCX);
        magnitude(R11,RAX);
    }
    a.xor_rr32(RDX,RDX);
    a.xor_rr32(R8,R8);
    a.mov_ri32(R9,128);
    uint32_t loop=a.pos;
    auto shift_in = [&](uint8_t high, uint8_t low) {
        a.mov_rr64(RSI,low);
        a.shr_i64(RSI,63);
        a.shl_i64(high,1);
        a.or_rr64(high,RSI);
    };
    shift_in(RDX,R8);
    shift_in(R8,R10);
    shift_in(R10,RCX);
    a.shl_i64(RCX,1);
    a.cmp_rr64(RDX,R11);
    uint32_t less=a.jcc_rel32(CC_B);
    uint32_t greater=a.jcc_rel32(CC_A);
    a.cmp_rr64(R8,RAX);
    uint32_t smaller=a.jcc_rel32(CC_B);
    a.patch_branch(greater,a.pos);
    a.sub_rr64(R8,RAX);
    a.setcc(CC_B,RSI);
    a.sub_rr64(RDX,R11);
    a.sub_rr64(RDX,RSI);
    a.or_ri64(RCX,1);
    a.patch_branch(less,a.pos);
    a.patch_branch(smaller,a.pos);
    a.sub_ri64(R9,1);
    a.patch_branch(a.jcc_rel32(CC_NE),loop);
    if (modulo) a.mov_rr64(RAX,R8);
    else {
        a.mov_rr64(RAX,RCX);
        a.mov_rr64(RDX,R10);
    }
    if (!is_unsigned) {
        a.test_rr64(RDI,RDI);
        uint32_t positive=a.jcc_rel32(CC_NS);
        negate(RDX,RAX);
        a.patch_branch(positive,a.pos);
    }
}

// Included inside the function generator. Wide values live in aligned
// temporaries. Keep their two limbs separate until storing the result.
__device__ __noinline__ uint32_t emit_a64_wide(uint8_t op, uint32_t left, uint32_t right) {
    const TypeRec& l = env->types[left];
    const TypeRec& r = env->types[right];
    bool lw = l.kind == TY_I128 || l.kind == TY_U128;
    bool rw = r.kind == TY_I128 || r.kind == TY_U128;
    bool u = l.kind == TY_U128 || r.kind == TY_U128;
    if ((!lw && !ty_is_int(l)) || (!rw && !ty_is_int(r))) {
        err_code = -101;
        return TID_I32;
    }
    if (op == TK_SHL || op == TK_SHR) {
        // Shift result type follows only the promoted left operand.
        if (rw) a.mov_rm64(RAX, RAX, 0);
        if (!lw) return emit_binary_op_fast(op, left, TID_U64);
        u = l.kind == TY_U128;
        a.mov_rr64(R10, RCX);
        a.mov_rr64(RCX, RAX);
        a.mov_rm64(RAX, R10, 0);
        a.mov_rm64(RDX, R10, 8);
        a.cmp_ri64(RCX, 64);
        uint32_t large = a.jcc_rel32(CC_AE);
        a.test_rr64(RCX, RCX);
        uint32_t zero = a.jcc_rel32(CC_E);
        if (op == TK_SHL) {
            a.mov_rr64(R11, RAX);
            a.shl_cl64(RAX);
            a.shl_cl64(RDX);
            a.neg64(RCX);
            a.shr_cl64(R11);
            a.or_rr64(RDX, R11);
        } else {
            a.mov_rr64(R11, RDX);
            a.shr_cl64(RAX);
            if (u) a.shr_cl64(RDX); else a.sar_cl64(RDX);
            a.neg64(RCX);
            a.shl_cl64(R11);
            a.or_rr64(RAX, R11);
        }
        uint32_t done = a.jmp_rel32();
        a.patch_branch(large, a.pos);
        // AArch64 variable shifts mask the count to six bits.
        if (op == TK_SHL) {
            a.mov_rr64(RDX, RAX);
            a.shl_cl64(RDX);
            a.xor_rr32(RAX, RAX);
        } else {
            a.mov_rr64(RAX, RDX);
            if (u) { a.shr_cl64(RAX); a.xor_rr32(RDX, RDX); }
            else { a.sar_cl64(RAX); a.sar_i64(RDX, 63); }
        }
        a.patch_branch(zero, a.pos);
        a.patch_branch(done, a.pos);
    } else {
        // R10:RCX = left, R11:RAX = right. Extend according to the
        // source type even when converting to an unsigned wide value.
        if (lw) { a.mov_rm64(R10, RCX, 8); a.mov_rm64(RCX, RCX, 0); }
        else if (l.is_unsigned) a.xor_rr32(R10, R10);
        else {
            if (l.size < 8) a.movsxd_rr(RCX, RCX);
            a.mov_rr64(R10, RCX); a.sar_i64(R10, 63);
        }
        if (rw) { a.mov_rm64(R11, RAX, 8); a.mov_rm64(RAX, RAX, 0); }
        else if (r.is_unsigned) a.xor_rr32(R11, R11);
        else {
            if (r.size < 8) a.movsxd_rr(RAX, RAX);
            a.mov_rr64(R11, RAX); a.sar_i64(R11, 63);
        }
        if (op == TK_STAR) {
            a.imul_rr64(R10, RAX);
            a.imul_rr64(R11, RCX);
            a.mul64(RCX);
            a.add_rr64(RDX, R10);
            a.add_rr64(RDX, R11);
        } else if (op == TK_SLASH || op == TK_PERCENT) {
            a64_wide_divide(op==TK_PERCENT,u);
        } else if (op == TK_PLUS || op == TK_MINUS) {
            if (op == TK_PLUS) a.add_rr64(RCX, RAX); else a.sub_rr64(RCX, RAX);
            a.setcc(CC_B, RAX); // carry or borrow out of the low limb
            if (op == TK_PLUS) { a.add_rr64(R10, R11); a.add_rr64(R10, RAX); }
            else { a.sub_rr64(R10, R11); a.sub_rr64(R10, RAX); }
            a.mov_rr64(RDX, R10);
            a.mov_rr64(RAX, RCX);
        } else if (op == TK_AMP || op == TK_PIPE || op == TK_CARET) {
            if (op == TK_AMP) { a.and_rr64(RAX, RCX); a.and_rr64(R11, R10); }
            if (op == TK_PIPE) { a.or_rr64(RAX, RCX); a.or_rr64(R11, R10); }
            if (op == TK_CARET) { a.xor_rr64(RAX, RCX); a.xor_rr64(R11, R10); }
            a.mov_rr64(RDX, R11);
        } else if (op >= TK_LT && op <= TK_NE) {
            uint8_t cc = op == TK_EQ ? CC_E : op == TK_NE ? CC_NE :
                         op == TK_LT ? CC_B : op == TK_LE ? CC_BE : op == TK_GT ? CC_A : CC_AE;
            a.cmp_rr64(R10, R11);
            uint32_t equal = a.jcc_rel32(CC_E);
            if (!u && op != TK_EQ && op != TK_NE)
                a.setcc((op == TK_LT || op == TK_LE) ? CC_L : CC_G, RAX);
            else a.setcc(cc, RAX);
            uint32_t done = a.jmp_rel32();
            a.patch_branch(equal, a.pos);
            a.cmp_rr64(RCX, RAX);
            a.setcc(cc, RAX);
            a.patch_branch(done, a.pos);
            return TID_I32;
        } else {
            err_code = -101;
            return TID_I32;
        }
    }
    int32_t slot = alloc_stack(16, 16);
    a.mov_mr64(RBP, slot, RAX);
    a.mov_mr64(RBP, slot + 8, RDX);
    a.lea(RAX, RBP, slot, 16);
    return u ? TID_U128 : TID_I128;
}
