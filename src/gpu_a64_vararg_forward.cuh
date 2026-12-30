#pragma once
#include "gpu_a64_forward.cuh"
#include "gpu_a64_subtract.cuh"

// Inline a private adapter which prepends a constant long to its arguments
// and forwards them unchanged to a variadic function returning long. The
// caller projects its inputs in order, inserting only integer or null
// constants, and narrows the result to int.
namespace a64_vararg_forward {
__device__ inline bool signature(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 const FuncJob& f, const TypeRec& ft) {
    if (f.error_code || (f.func_flags&(16u|32u|64u|256u|512u|1024u)) ||
        !a64_forward::fixed_signature(env,ft) || !ft.members_count ||
        f.body_start<=tu.tok_start || f.body_end<=f.body_start+1 || f.body_end>=ts.total_tokens)
        return false;
    const auto* k=ts.d_kind;
    // Reject an alias hiding a volatile spill. An explicit star proves
    // that a pointee typedef cannot qualify the pointer object itself.
    unsigned i=f.body_start;
    if (k[--i]!=TK_RPAREN) return false;
    for (unsigned a=ft.members_count;a;--a) {
        const auto& arg=env.params[ft.members_start+a-1];
        if (i<=tu.tok_start+1 || k[--i]!=TK_IDENT || ts.d_off[i]!=arg.name_off) return false;
        if (arg.type_id==TID_I32) {
            if (k[i-1]==TK_IDENT) {
                if (!a64_forward::plain_alias(env,ts,tu.tok_start,--i,8)) return false;
            } else {
                while (i>tu.tok_start && (k[i-1]==TK_SIGNED || k[i-1]==TK_INT_KW)) --i;
            }
        } else {
            if (a64_forward::scalar_width(env,arg.type_id)!=8 ||
                env.types[arg.type_id].kind!=TY_PTR || k[i-1]!=TK_STAR) return false;
            while (i>tu.tok_start && k[i-1]!=TK_COMMA && k[i-1]!=TK_LPAREN) --i;
        }
        if (i==tu.tok_start || k[--i]!=(a==1 ? TK_LPAREN : TK_COMMA)) return false;
    }
    while (i>tu.tok_start && k[i-1]!=TK_SEMI && k[i-1]!=TK_RBRACE) --i;
    for (;i<f.body_end;++i)
        if (k[i]==TK_VOLATILE || k[i]==TK_ASM || k[i]==TK_ATTRIBUTE) return false;
    i=f.body_start+1;
    auto take=[&](unsigned token) {
        if (i>=f.body_end || k[i]!=token) return false;
        ++i;
        return true;
    };
    if (!take(TK_RETURN) || !take(TK_IDENT) || !take(TK_LPAREN)) return false;
    if (!(f.func_flags&1u)) return true;
    // The recorder can use the same sign-extending load for an int and
    // an explicit cast to long. Only a bare int argument to the variadic
    // callee permits a W-register move that discards the high word.
    if (!take(TK_INT)) return false;
    for (unsigned a=0;a<ft.members_count;++a)
        if (!take(TK_COMMA) || !take(TK_IDENT)) return false;
    return take(TK_RPAREN) && take(TK_SEMI) && i==f.body_end;
}

struct Reader : a64_subtract::Reader {
    __device__ Reader(const IrOp* p, unsigned length) : a64_subtract::Reader{p,length} {}

    // The recorder uses the six SysV argument names and two extra
    // virtual registers for AAPCS64. Every saved argument has its own
    // eight-byte slot, and no outgoing stack arguments are permitted.
    __device__ bool read(const TuEnv& env, const TypeRec& ft, const TypeRec& adapter,
                         bool prepend, IrOp* moves) {
        constexpr unsigned regs[]={RDI,RSI,RDX,RCX,R8,R9,16};
        unsigned inputs=ft.members_count, outputs=adapter.members_count+unsigned(prepend);
        if (n<17 || n>44 || ops[2].imm!=((inputs+outputs+1)&~1u)*8 ||
            !take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
            !take(IR_PROLOGUE_SUB_RSP,RSP,0,ops[2].imm)) return false;
        for (unsigned k=0;k<n;++k) if (ops[k].flags || ops[k].aux) return false;
        auto slot=[](unsigned pos) { return uint64_t(0)-8ull*(pos+1); };
        const auto* args=env.params+ft.members_start;
        for (unsigned j=0;j<inputs;++j)
            if (!take(args[j].type_id==TID_I32 ? IR_MOV_MR32 : IR_MOV_MR64,RBP,regs[j],slot(j)))
                return false;
        unsigned source=0;
        for (unsigned j=0;j<outputs;++j) {
            if (i>=n) return false;
            bool tag=prepend && j==0;
            unsigned dst=j+unsigned(!prepend);
            bool word=!tag && env.params[adapter.members_start+dst-1].type_id==TID_I32;
            uint64_t v=ops[i].imm;
            if ((tag || !prepend) && take(IR_MOV_RI64,RAX,0,v)) {
                if (word) {
                    take(IR_MOVSXD_RR,RAX,RAX);
                    if (unsigned(v)>65535 && ~unsigned(v)>65535) return false;
                } else if (v>(tag ? 65535u : 0u)) return false;
                moves[dst]={uint8_t(word ? IR_MOV_RI32 : IR_MOV_RI64),uint8_t(dst),0,0,0,v};
            } else {
                if (tag || source>=inputs || word!=(args[source].type_id==TID_I32) ||
                    !take(word ? IR_MOVSXD_RM : IR_MOV_RM64,RAX,RBP,slot(source))) return false;
                if (!prepend)
                    moves[dst]={uint8_t(word ? IR_MOV_RR32 : IR_MOV_RR64),uint8_t(dst),uint8_t(source)};
                ++source;
            }
            if (!take(IR_MOV_MR64,RBP,RAX,slot(inputs+j))) return false;
        }
        if (source!=inputs || !take(IR_MOV_RR64,R11,RSP) || !take(IR_SUB_RI64,RSP,0,16) ||
            !take(IR_AND_RI64,RSP,0,uint64_t(-16)) || !take(IR_MOV_MR64,RSP,R11)) return false;
        for (unsigned j=0;j<outputs;++j)
            if (!take(IR_MOV_RM64,regs[j],RBP,slot(inputs+j))) return false;
        if (prepend && !take(IR_MOV_RI32,RAX)) return false;
        return i==n-(prepend ? 5 : 6) && take(IR_CALL_SYM,0,REL_SYM,ops[i].imm) &&
               take(IR_MOV_RM64,RSP,RSP) && (prepend || take(IR_MOVSXD_RR,RAX,RAX)) &&
               take(IR_JMP,0,0,n-2) && take(IR_LEAVE) && take(IR_RET) && i==n;
    }
};

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                   const FuncJob* jobs, IrOp* ir, IrFuncMeta* meta, unsigned j) {
    constexpr uint64_t flags=CF_AARCH64|CF_A64_GNU|CF_A64_OPT|CF_A64_OPT3;
    const auto& f=jobs[j];
    unsigned n=meta[j].ir_len;
    if ((env.compile_flags&flags)!=flags || env.pch_src || !ts.d_kind || !ts.d_off ||
        (env.compile_flags&(CF_A64_COFF|CF_A64_PATCH_4_2|CF_A64_PAC_RET|CF_STACK_STRONG|CF_KERNEL_MODEL)) ||
        (f.func_flags&1u) || n<17 || n>44 || f.type_id>=env.num_types) return false;
    IrOp* ops=ir+meta[j].ir_off;
    const auto& call=ops[n-6];
    if (call.op!=IR_CALL_SYM || call.imm>=env.num_syms || call.imm>=env.max_syms) return false;
    const auto& s=env.syms[call.imm];
    if (s.kind!=SYM_FUNC || !s.is_defined || s.linkage!=LINK_STATIC || s.is_weak ||
        s.is_alias || s.prior_declaration || s.asm_name_len || s.no_return || s.type_id>=env.num_types)
        return false;
    const auto& ft=env.types[f.type_id];
    const auto& adapter=env.types[s.type_id];
    if (ft.base!=TID_I32 || adapter.base!=TID_I64 || ft.members_count>adapter.members_count ||
        !a64_forward::fixed_signature(env,adapter) || !signature(env,ts,tu,f,ft)) return false;
    IrOp moves[7];
    if (!Reader(ops,n).read(env,ft,adapter,false,moves)) return false;
    // Only non-inline callers are modified in this phase. Inline bodies
    // are immutable across lanes, including when several callers share one.
    for (unsigned k=tu.func_start;k<tu.func_start+tu.func_count;++k) {
        const auto& h=jobs[k];
        if (h.sym_id!=call.imm) continue;
        if (!(h.func_flags&1u) || h.type_id!=s.type_id || !signature(env,ts,tu,h,adapter)) return false;
        const auto* p=ir+meta[k].ir_off;
        unsigned len=meta[k].ir_len;
        if (!Reader(p,len).read(env,adapter,adapter,true,moves)) return false;
        const auto& target=p[len-5];
        if (target.imm>=env.num_syms || target.imm>=env.max_syms) return false;
        const auto& sym=env.syms[target.imm];
        if (sym.kind!=SYM_FUNC || sym.linkage!=LINK_EXTERN || sym.is_defined || sym.no_return ||
            sym.type_id>=env.num_types || sym.is_alias || sym.is_weak || sym.asm_name_len) return false;
        const auto& to=env.types[sym.type_id];
        if (to.kind!=TY_FUNC || !to.is_variadic || to.base!=TID_I64 || to.members_count!=1 ||
            to.members_start>=env.num_params || env.params[to.members_start].type_id!=TID_I64) return false;
        ops[0]={IR_A64_CALL_SEQUENCE,5,uint8_t(ft.members_count)};
        ops[1]=target; // keep the real callee visible to the post-IR scan
        for (unsigned m=0;m<=adapter.members_count;++m) ops[m+2]=moves[m];
        meta[j].ir_len=adapter.members_count+3;
        return true;
    }
    return false;
}

__device__ inline void emit(A64Emitter& a, const IrOp* ops, unsigned n) {
    const auto* moves=ops+2;
    unsigned count=n-2, inputs=ops[0].r2, done=0;
    auto copy=[&](unsigned j) {
        const auto& m=moves[j];
        if (m.op==IR_MOV_RR64 || m.op==IR_MOV_RR32)
            a.emit((m.op==IR_MOV_RR64 ? 0xaa0003e0 : 0x2a0003e0) | unsigned(m.r2)<<16 | j);
        else if (m.op==IR_MOV_RI32 && unsigned(m.imm)>65535)
            a.emit(0x12800000 | (~unsigned(m.imm))<<5 | j);
        else a.emit((m.op==IR_MOV_RI64 ? 0xd2800000 : 0x52800000) | unsigned(m.imm)<<5 | j);
        done|=1u<<j;
    };
    a.emit(0xa9bf7bfd); // stp x29,x30,[sp,#-16]!
    // Schedule up to two independent writes before setting FP. Every
    // other copy moves to a higher register, so reverse order is safe.
    unsigned early=0;
    for (unsigned j=inputs;j<count && early<2;++j)
        if (moves[j].op==IR_MOV_RR64 || moves[j].op==IR_MOV_RR32) { copy(j); ++early; }
    for (unsigned j=count;j>inputs && early<2;) {
        --j;
        if (!(done & (1u<<j))) { copy(j); ++early; }
    }
    a.emit(0x910003fd); // mov x29,sp
    for (unsigned j=count;j--;)
        if (!(done & (1u<<j)) && (moves[j].op==IR_MOV_RR64 || moves[j].op==IR_MOV_RR32)) copy(j);
    for (unsigned j=count;j--;) if (!(done & (1u<<j))) copy(j);
    a.reloc(ops[1],283); a.emit(0x94000000);
    a.emit(0xa8c17bfd); // ldp x29,x30,[sp],#16
    if (a.unwind) {
        a.unwind->fixed_sp=1;
        a.unwind->leave_pc=a.pos;
    }
    a.emit(0xd65f03c0);
}
} // namespace a64_vararg_forward
