#pragma once

namespace a64_sign {
__device__ inline bool unary_type(const TuEnv& e, const TypeRec& ft) {
    if (!(e.compile_flags & CF_AARCH64) || (e.compile_flags & CF_NO_SSE) ||
        ft.kind!=TY_FUNC || ft.base>=e.num_types || ft.base>=e.max_types ||
        ft.is_variadic || ft.members_count!=1 || ft.members_start>=e.num_params ||
        ft.members_start>=e.max_params || (ft.base!=TID_F32 && ft.base!=TID_F64) ||
        e.params[ft.members_start].type_id!=ft.base) return false;
    const bool wide=ft.base==TID_F64;
    const TypeRec& type=e.types[ft.base];
    return type.kind==(wide ? TY_F64 : TY_F32) && type.size==(wide ? 8 : 4) &&
           !type.addr_space && !type.is_atomic;
}

// A scalar Windows argument and result share V0. Eliminate only an
// unobserved spill/reload pair around an identity or one sign operation.
// The caller also checks for volatile, complex and asm tokens.
__device__ inline bool coff_unary(const TuEnv& e, const TypeRec& ft, const IrOp* ops,
                                  unsigned n, unsigned& word) {
    if ((n!=8 && n!=9) || !(e.compile_flags & CF_A64_COFF) || !unary_type(e,ft)) return false;
    const bool single=ft.base==TID_F32;
    auto match=[&](unsigned i, unsigned op, unsigned a=0, unsigned b=0, uint64_t imm=0) {
        const IrOp& o=ops[i];
        return o.op==op && o.r1==a && o.r2==b && o.imm==imm && !o.aux &&
               (!o.flags || (i==n-2 && o.flags==1));
    };
    if (!match(0,IR_PUSH,RBP) || !match(1,IR_MOV_RR64,RBP,RSP) ||
        !match(2,IR_PROLOGUE_SUB_RSP,RSP,0,16) ||
        !match(3,single ? IR_MOVSS_MX : IR_MOVSD_MX,RBP,XMM0,-8) ||
        !match(4,single ? IR_MOVSS_XM : IR_MOVSD_XM,XMM0,RBP,-8) ||
        !match(n-3,IR_JMP,0,0,n-2) || !match(n-2,IR_LEAVE) || !match(n-1,IR_RET)) return false;
    if (n==8) word=0;
    else if (match(5,IR_A64_FP,A64Fp::Neg,single)) word=single ? 0x1e214000 : 0x1e614000;
    else if (match(5,IR_A64_FP,A64Fp::Abs,single)) word=single ? 0x1e20c000 : 0x1e60c000;
    else return false;
    return true;
}

// Prove a bit reinterpretation through two disjoint, private frame slots.
// The only address taken is that of the second slot. It stays on the
// expression stack until the integer store, then dies before the FP reload.
__device__ __noinline__ bool clear(const TuEnv& e, const TypeRec& ft, const IrOp* ops, unsigned n) {
    if (n<16 || n>32 || !unary_type(e,ft)) return false;
    const bool wide=ft.base==TID_F64;
    const unsigned width=wide ? 8 : 4;
    const unsigned spill=wide ? IR_MOVSD_MX : IR_MOVSS_MX;
    const unsigned reload=wide ? IR_MOVSD_XM : IR_MOVSS_XM;
    const unsigned store=wide ? IR_MOV_MR64 : IR_MOV_MR32;
    const unsigned load=wide ? IR_MOV_RM64 : IR_MOV_RM32;
    const uint64_t mask=wide ? UINT64_MAX>>1 : UINT32_MAX>>1;
    unsigned i=0;
    auto take=[&](unsigned op, unsigned a=0, unsigned b=0, uint64_t imm=0, unsigned aux=0) {
        if (i>=n) return false;
        const IrOp& o=ops[i];
        if (o.op!=op || o.r1!=a || o.r2!=b || o.imm!=imm || o.aux!=aux || (o.flags & ~1u))
            return false;
        ++i;
        return true;
    };
    const uint64_t frame=ops[2].imm, input=ops[3].imm;
    if (!frame || frame>INT32_MAX || (frame&15) || !input || (input&7) || -input>frame ||
        !take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
        !take(IR_PROLOGUE_SUB_RSP,RSP,0,frame) || !take(spill,RBP,XMM0,input)) return false;

    // Aggregate initialization zeroes the slot first. Explicit assignment
    // instead saves the slot address across the load of the argument.
    bool init=take(IR_XOR_RR32,RAX,RAX);
    const uint64_t slot=ops[i].imm;
    if (!slot || (slot&7) || -slot>frame || slot==input) return false;
    auto address=[&] { return take(IR_LEA,RAX,RBP,slot,width) && take(IR_PUSH,RAX); };
    if (init) {
        if (!take(store,RBP,RAX,slot) || !take(reload,XMM0,RBP,input) ||
            !take(spill,RBP,XMM0,slot)) return false;
    } else if (!address() || !take(reload,XMM0,RBP,input) ||
               !take(IR_POP,RCX) || !take(spill,RCX,XMM0)) return false;
    if (!address()) return false;
    if (take(IR_MOV_RM64,RAX,RSP)) {
        if (!take(load,RAX,RAX)) return false;
    } else if (!take(load,RAX,RBP,slot)) return false;

    // Allocation can fuse push/constant/pop into an immediate AND (only
    // imm32) or preserve the loaded bits in RCX for a full-width mask.
    while (i<n && ops[i].op==IR_NOP && !ops[i].flags) ++i;
    if (wide || !take(IR_AND_RI32,RAX,0,mask)) {
        bool pushed=take(IR_PUSH,RAX);
        if (!pushed && !take(IR_MOV_RR64,RCX,RAX)) return false;
        if (i>=n) return false;
        uint64_t bits=ops[i].imm;
        if (!take(IR_MOV_RI64,RAX,0,bits)) return false;
        if (take(wide ? IR_NOT64 : IR_NOT32,RAX)) bits=wide ? ~bits : ~uint32_t(bits);
        if (bits!=mask) return false;
        if (pushed) {
            if (!take(IR_POP,RCX)) return false;
        } else if (i<n && ops[i].op==IR_NOP && !ops[i].flags) ++i;
        if (!take(wide ? IR_AND_RR64 : IR_AND_RR32,RAX,RCX)) return false;
    }
    return take(IR_POP,RCX) && take(store,RCX,RAX) && take(reload,XMM0,RBP,slot) &&
           take(IR_JMP,0,0,n-2) && take(IR_LEAVE) && take(IR_RET) && i==n;
}
}
