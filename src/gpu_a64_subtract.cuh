#pragma once

// Count unsigned subtractions and store the residual. The tied empty asm
// deliberately hides the dividend from algebraic simplification. Keep the
// loop (including its behavior for a zero divisor) and eliminate its frame.
namespace a64_subtract {

// Before promotion, each parameter, local and temporary has a distinct
// frame slot. Bind slots as they are defined, never by a fixed offset.
struct Reader {
    const IrOp* ops;
    unsigned n, i, used;
    uint64_t x, divisor, output;
    bool narrow;

    __device__ bool take(unsigned op, unsigned a=0, unsigned b=0, uint64_t imm=0) {
        if (i>=n) return false;
        const auto& o=ops[i];
        if (o.op!=op || o.r1!=a || o.r2!=b || o.imm!=imm) return false;
        ++i;
        return true;
    }

    __device__ bool spill(uint64_t& slot, unsigned src, bool word=false) {
        if (i>=n) return false;
        slot=ops[i].imm;
        uint64_t offset=0-slot;
        if (!offset || offset>ops[2].imm || offset>128 || offset%8) return false;
        unsigned bit=1u<<(offset/8-1);
        if (used & bit) return false;
        used |= bit;
        return take(word ? IR_MOV_MR32 : IR_MOV_MR64,RBP,src,slot);
    }

    __device__ bool start() {
        for (unsigned k=0;k<n;++k) if (ops[k].flags & 0x30) return false;
        if (!take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
            i>=n || ops[i].op!=IR_PROLOGUE_SUB_RSP) return false;
        ++i;
        take(IR_NOP); // optional stack protector reservation, never a guard
        return spill(x,RDI) && spill(divisor,RSI,narrow) && spill(output,RDX);
    }

    __device__ bool finish() {
        take(IR_MOV_RR32,RAX,RAX);
        return take(IR_JMP,0,0,i+1) && take(IR_LEAVE) && take(IR_RET) && i==n;
    }

    __device__ bool operands() {
        return take(IR_MOV_RM64,RAX,RBP,x) && take(IR_MOV_RR64,RCX,RAX) &&
               take(narrow ? IR_MOV_RM32 : IR_MOV_RM64,RAX,RBP,divisor);
    }

    __device__ bool loop(IrOp& summary) {
        if (!start() || i>=n) return false;
        uint64_t seed=ops[i].imm, counter, temp;
        if (seed>65535 || !(take(IR_MOV_RI64,RAX,0,seed) || take(IR_MOV_RI32,RAX,0,seed)))
            return false;
        take(IR_MOV_RR32,RAX,RAX);
        if (!spill(counter,RAX,true)) return false;
        unsigned head=i;
        if (!operands() || !take(IR_CMP_RR64,RCX,RAX) || !take(IR_SETCC,CC_AE,RAX) ||
            !take(IR_TEST_RR64,RAX,RAX) || i>=n) return false;
        uint64_t exit=ops[i].imm;
        // The asm's input is saved to a fresh temporary and written back
        // through the address of the very same dividend.
        if (!take(IR_JCC,CC_E,0,exit) || !take(IR_MOV_RM64,RAX,RBP,x) ||
            !spill(temp,RAX) || !take(IR_LEA,RAX,RBP,x) || !take(IR_PUSH,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,temp) || !take(IR_POP,RCX) ||
            !take(IR_MOV_MR64,RCX,RAX) || !take(IR_ASM_BARRIER)) return false;
        if (!operands() || !take(IR_SUB_RR64,RCX,RAX) || !take(IR_MOV_RR64,RAX,RCX) ||
            !take(IR_MOV_MR64,RBP,RAX,x) || !take(IR_MOV_RM32,RAX,RBP,counter) ||
            i>=n) return false;
        uint64_t step=ops[i].imm;
        if (!step || step>4095 || !(take(IR_ADD_RI64,RAX,0,step) ||
                                   take(IR_ADD_RI32,RAX,0,step))) return false;
        if (!take(IR_MOV_MR32,RBP,RAX,counter) || !take(IR_JMP,0,0,head) || i!=exit ||
            !take(IR_MOV_RM64,RAX,RBP,output) || !take(IR_PUSH,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,x) || !take(IR_POP,RCX) ||
            !take(IR_MOV_MR64,RCX,RAX) || !take(IR_MOV_RM32,RAX,RBP,counter) ||
            !finish()) return false;
        summary={IR_A64_SUB_COUNT,(uint8_t)(narrow ? 32 : 64),0,0,(unsigned)step,seed};
        return true;
    }

    // Accept only a direct call that passes all three arguments unchanged
    // and returns the low word of the result without any other effects.
    __device__ const IrOp* forward() {
        uint64_t a,b,c;
        if (!start() || !take(IR_MOV_RM64,RAX,RBP,x) || !spill(a,RAX) ||
            !take(narrow ? IR_MOV_RM32 : IR_MOV_RM64,RAX,RBP,divisor) || !spill(b,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,output) || !spill(c,RAX) ||
            !take(IR_MOV_RR64,R11,RSP) || !take(IR_SUB_RI64,RSP,0,16) ||
            !take(IR_AND_RI64,RSP,0,~uint64_t(15)) || !take(IR_MOV_MR64,RSP,R11) ||
            !take(IR_MOV_RM64,RDI,RBP,a) || !take(IR_MOV_RM64,RSI,RBP,b) ||
            !take(IR_MOV_RM64,RDX,RBP,c) || i>=n) return nullptr;
        const auto* call=ops+i++;
        if (call->op!=IR_CALL_SYM || call->aux || !take(IR_MOV_RM64,RSP,RSP) ||
            !finish()) return nullptr;
        return call;
    }
};

// IR_ASM_BARRIER alone cannot distinguish an identity from clobbers or
// volatile asm. Require the complete empty template and tied constraints.
__device__ inline bool safe(const TokenStreamSoA& ts, const TuDesc& tu, const FuncJob& job,
                             bool loop) {
    unsigned start=job.body_start;
    while (start>tu.tok_start && ts.d_kind[start-1]!=TK_SEMI && ts.d_kind[start-1]!=TK_RBRACE) --start;
    bool tied=false;
    for (unsigned i=start;i<job.body_end;++i) {
        unsigned kind=ts.d_kind[i];
        if (kind==TK_VOLATILE || (kind==TK_IDENT && (ts.d_val[i]==decl_fnv1a_cstr("noinline") ||
            ts.d_val[i]==decl_fnv1a_cstr("__noinline__")))) return false;
        if (kind!=TK_ASM) continue;
        if (!loop || tied || i<=job.body_start || job.body_end-i<15) return false;
        const auto* k=ts.d_kind+i;
        auto literal=[&](unsigned j, const char* s) {
            return k[j]==TK_STR && dev_streq_cstr(ts.d_src+ts.d_off[i+j],ts.d_len[i+j],s);
        };
        if (k[1]!=TK_LPAREN || !literal(2,"\"\"") || k[3]!=TK_COLON || !literal(4,"\"=r\"") ||
            k[5]!=TK_LPAREN || k[6]!=TK_IDENT || k[7]!=TK_RPAREN || k[8]!=TK_COLON ||
            !literal(9,"\"0\"") || k[10]!=TK_LPAREN || k[11]!=TK_IDENT ||
            ts.d_val[i+6]!=ts.d_val[i+11] || k[12]!=TK_RPAREN || k[13]!=TK_RPAREN ||
            k[14]!=TK_SEMI) return false;
        tied=true;
    }
    return loop==tied;
}

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                  const FuncJob* jobs, IrOp* ir, IrFuncMeta* meta,
                                  unsigned j, bool wrapper) {
    const auto& job=jobs[j];
    auto& fm=meta[j];
    if (job.error_code || (job.func_flags & (16u|256u|512u|1024u)) ||
        fm.ir_len<16 || fm.ir_len>64 || job.body_end>=ts.total_tokens ||
        job.body_end<=job.body_start+1 || job.type_id>=env.num_types) return false;
    const auto& ft=env.types[job.type_id];
    if (ft.kind!=TY_FUNC || ft.is_variadic || ft.members_count!=3 ||
        env.types[ft.base].kind!=TY_U32) return false;
    const auto* args=env.params+ft.members_start;
    const auto& out=env.types[args[2].type_id];
    unsigned kind=env.types[args[1].type_id].kind;
    if (env.types[args[0].type_id].kind!=TY_U64 || (kind!=TY_U32 && kind!=TY_U64) ||
        out.kind!=TY_PTR || env.types[out.base].kind!=TY_U64 || env.types[out.base].is_atomic)
        return false;
    auto* ops=ir+fm.ir_off;
    Reader reader{ops,fm.ir_len,0,0,0,0,0,kind==TY_U32};
    IrOp summary{};
    if (wrapper) {
        auto* call=reader.forward();
        if (!call || call->imm>=env.num_syms) return false;
        const auto& sym=env.syms[call->imm];
        if (sym.kind!=SYM_FUNC || sym.linkage!=LINK_STATIC || !sym.is_defined ||
            sym.prior_declaration || sym.is_alias || sym.is_weak || sym.asm_name_len ||
            sym.no_return) return false;
        unsigned k=tu.func_start,end=k+tu.func_count;
        while (k<end && jobs[k].sym_id!=call->imm) ++k;
        if (k==end || !(jobs[k].func_flags & 1u) || jobs[k].tu_id!=job.tu_id ||
            meta[k].ir_len!=1) return false;
        summary=ir[meta[k].ir_off];
        if (summary.op!=IR_A64_SUB_COUNT || summary.r1!=(reader.narrow ? 32 : 64)) return false;
    } else if (!reader.loop(summary)) return false;
    if (!safe(ts,tu,job,!wrapper)) return false;
    ops[0]=summary;
    fm.ir_len=1;
    return true;
}

__device__ inline unsigned select(const IrOp& op, uint32_t* code) {
    constexpr unsigned x=0, out=2, rem=8, zr=31;
    unsigned divisor=op.r1==32 ? 9 : 1;
    unsigned i=0;
    if (op.r1==32) code[i++]=0x2a0003e0 | 1u<<16 | divisor; // zero-extend w1
    code[i++]=0xaa0003e0 | x<<16 | rem;
    code[i++]=0xeb00001f | divisor<<16 | x<<5;
    unsigned guard=i++;
    unsigned seed=op.imm ? 0x52800000 | unsigned(op.imm)<<5 : 0x2a0003e0 | zr<<16;
    unsigned store=0xf9000000 | out<<5 | rem;
    code[i++]=seed;
    code[i++]=store;
    code[i++]=0xd65f03c0;
    code[guard]=0x54000002 | (i-guard)<<5; // b.hs
    code[i++]=seed;
    unsigned head=i;
    code[i++]=0x11000000 | op.aux<<10; // add w0,w0,step
    code[i++]=0xcb000000 | divisor<<16 | rem<<5 | rem;
    code[i++]=0xeb00001f | divisor<<16 | rem<<5;
    unsigned back=(head-i)&0x7ffff;
    code[i++]=0x54000002 | back<<5;
    code[i++]=store;
    return i; // A64Leaf appends ret
}
} // namespace a64_subtract
