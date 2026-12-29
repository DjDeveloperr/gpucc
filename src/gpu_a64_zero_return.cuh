#pragma once

// Recognize a scalar constant return after allocation. The only writes allowed
// before the constant are the ABI's incoming argument spills, in order and
// entirely inside the local frame. The caller checks volatile and asm tokens.
namespace a64_zero_return {
__device__ inline unsigned select(const TuEnv& env, const TypeRec& ft,
                                  const IrOp* ops, unsigned n) {
    if (n<6 || n>32 || ft.kind!=TY_FUNC || ft.is_variadic || ft.members_count>8 ||
        ft.members_start>env.num_params || ft.members_count>env.num_params-ft.members_start ||
        ft.base>=env.num_types || ops[0].op!=IR_PUSH || ops[0].r1!=RBP ||
        ops[1].op!=IR_MOV_RR64 || ops[1].r1!=RBP || ops[1].r2!=RSP ||
        ops[2].op!=IR_PROLOGUE_SUB_RSP) return 0;
    const TypeRec& result=env.types[ft.base];
    if ((!ty_is_int(result) && result.kind!=TY_PTR) || result.addr_space ||
        result.is_atomic || (result.size!=1 && result.size!=2 && result.size!=4 && result.size!=8))
        return 0;
    for (unsigned i=0; i<n; ++i) if (ops[i].flags & 0x30) return 0;
    constexpr unsigned args[]={RDI,RSI,RDX,RCX,R8,R9,16,17};
    unsigned arg=0;
    bool loaded=false;
    unsigned value=0;
    unsigned spill_base=0;
    for (unsigned i=3; i<n; ++i) {
        const IrOp& op=ops[i];
        if (op.op==IR_NOP) continue;
        if (!loaded && arg<ft.members_count) {
            unsigned tid=env.params[ft.members_start+arg].type_id;
            if (tid>=env.num_types) return 0;
            const TypeRec& t=env.types[tid];
            // Stack protection reserves the first eight bytes before spills.
            if (!arg) spill_base=0u-uint32_t(op.imm);
            if ((spill_base!=8 && spill_base!=16) || (!ty_is_int(t) && t.kind!=TY_PTR) || t.addr_space || t.is_atomic ||
                (t.size!=4 && t.size!=8) || op.op!=(t.size==8 ? IR_MOV_MR64 : IR_MOV_MR32) ||
                op.r1!=RBP || op.r2!=args[arg] || int64_t(op.imm)!=-int64_t(spill_base+8*arg) ||
                ops[2].imm<spill_base+8*arg) return 0;
            ++arg;
            continue;
        }
        if (!loaded) {
            if ((op.op!=IR_MOV_RI64 && op.op!=IR_MOV_RI32) || op.r1!=RAX ||
                op.imm>0xffff || (op.imm && result.size!=4)) return 0;
            value=unsigned(op.imm);
            loaded=true;
            continue;
        }
        if (!value && op.op==IR_TEST_RR64 && op.r1==RAX && op.r2==RAX && i+1<n &&
            ops[i+1].op==IR_SETCC && ops[i+1].r1==CC_NE && ops[i+1].r2==RAX) {
            ++i;
            continue;
        }
        if (!value && op.op==IR_MOVZX_RR8 && op.r1==RAX && op.r2==RAX) continue;
        if (op.op==IR_JMP && op.imm>i && op.imm<n) { i=op.imm-1; continue; }
        if (op.op!=IR_LEAVE || i+1>=n || ops[i+1].op!=IR_RET) return 0;
        if (value) return 0x52800000u | (value<<5); // mov w0,#imm16
        return result.size==8 ? 0xaa1f03e0u : 0x2a1f03e0u; // mov x0,xzr or mov w0,wzr
    }
    return 0;
}
}
