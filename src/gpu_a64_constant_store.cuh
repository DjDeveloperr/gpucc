#pragma once
#include "gpu_a64_forward.cuh"

// Straight-line void leaves that store constants through pointer arguments.
// Preserve each access in IR order, including when the arguments alias.
namespace a64_constant_store {
// IR drops volatile qualifiers on private slots. Check the outer pointer
// declarators directly (pointee typedefs are fine), and decline local types
// that might hide such a qualifier. Explicit volatile and asm are checked
// by the common leaf guard.
__device__ inline bool plain_slots(const TuEnv& env, const TokenStreamSoA& ts,
                                   const TuDesc& tu, const FuncJob& job, const TypeRec& ft) {
    if (env.pch_src || !env.sym_hash || !ts.d_off || !ts.d_src || !ts.d_val || !ts.d_len ||
        job.body_start<=tu.tok_start || job.body_end>=ts.total_tokens) return false;
    const auto* k=ts.d_kind;
    unsigned pos=job.body_start-1;
    if (k[pos]!=TK_RPAREN) return false;
    for (unsigned j=ft.members_count; j; --j) {
        if (pos-tu.tok_start<2 || k[pos-1]!=TK_IDENT || k[pos-2]!=TK_STAR ||
            ts.d_off[pos-1]!=env.params[ft.members_start+j-1].name_off) return false;
        pos-=2;
        while (pos>tu.tok_start && k[pos]!=TK_COMMA && k[pos]!=TK_LPAREN) --pos;
        if (k[pos]!=(j==1 ? TK_LPAREN : TK_COMMA)) return false;
    }
    for (unsigned i=job.body_start+1; i<job.body_end; ++i) {
        if (k[i]==TK_TYPEOF || k[i]==TK_TYPEDEF || k[i]==TK_AUTO_TYPE) return false;
        if (k[i]!=TK_IDENT) continue;
        int id=tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[i],ts.d_src+ts.d_off[i],ts.d_len[i]);
        if (id>=0 && env.syms[id].kind==SYM_TYPEDEF) return false;
    }
    return true;
}

struct Store {
    uint8_t source, base, scale;
};

struct Plan {
    const IrOp* ops;
    Store stores[2];
    uint8_t count, params;

    __device__ void emit(A64Emitter& a) const {
        // GNU allocates equal kinds back to front. For a mixed pair
        // the address gets the lower temporary. Both bases remain live.
        bool address_first=count==2 && ops[stores[0].source].op==IR_LEA_RIP_RELOC &&
                           ops[stores[1].source].op!=IR_LEA_RIP_RELOC;
        for (unsigned i=0; i<count; ++i) {
            const Store& s=stores[i];
            const IrOp& v=ops[s.source];
            unsigned reg=params+(address_first ? i : count-1-i);
            if (v.op==IR_LEA_RIP_RELOC) {
                a.reloc(v,275);
                a.emit(0x90000000 | reg);
                a.reloc(v,277);
                a.emit(0x91000000 | reg<<5 | reg);
            } else if (v.imm) {
                a.emit((s.scale==3 ? 0xd2800000u : 0x52800000u) | unsigned(v.imm)<<5 | reg);
            } else reg=31;
            a.emit(0x39000000u | unsigned(s.scale)<<30 | s.base<<5 | reg);
        }
        a.emit(0xd65f03c0);
    }
};

__device__ __noinline__ bool select(const TuEnv& env, const TypeRec& ft,
                                    const IrOp* ops, unsigned n, Plan& plan) {
    if (n<7 || n>48 || ft.base!=TID_VOID || !ft.members_count || ft.members_count>2 ||
        !a64_forward::pointer_params(env,ft) ||
        (env.compile_flags & (CF_A64_OPT|CF_A64_GNU))!=(CF_A64_OPT|CF_A64_GNU) ||
        (env.compile_flags & (CF_A64_TINY|CF_A64_COFF|CF_STRICT_ALIGN)) ||
        ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
        ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP ||
        ops[2].r1!=RSP || (ops[2].imm&15) || ops[2].imm>UINT32_MAX ||
        ops[n-2].op!=IR_LEAVE || ops[n-1].op!=IR_RET) return false;
    for (unsigned i=0; i<n; ++i) if (ops[i].flags & 0x30) return false;

    // IDs 1 and 2 denote intact incoming pointers. Other nonzero IDs
    // index the defining instruction. Frame slots hold only pointers.
    uint8_t regs[16]{}, saved=0;
    regs[RDI]=1;
    if (ft.members_count==2) regs[RSI]=2;
    a64_forward::Identities slots{};
    unsigned count=0;
    for (unsigned i=3; i<n-2; ++i) {
        const IrOp& op=ops[i];
        if (op.op==IR_NOP) continue;
        unsigned d=op.r1, s=op.r2;
        if (d>=16 || s>=16 || d==RSP) return false;
        if (d==RBP || op.op==IR_MOV_RM64) {
            bool spill=op.op==IR_MOV_MR64;
            uint64_t off=0-op.imm;
            if ((spill ? d : s)!=RBP || !off || (off&7) || off>128 || off>ops[2].imm)
                return false;
            unsigned slot=unsigned(off/8)-1;
            if (spill) {
                if (!regs[s] || regs[s]>2 || slots.get(slot)) return false;
                slots.set(slot,regs[s]);
            } else {
                if (op.op!=IR_MOV_RM64 || d==RBP || !slots.get(slot)) return false;
                regs[d]=slots.get(slot);
            }
        } else if (op.op==IR_MOV_RR64 && regs[s]) {
            regs[d]=regs[s];
        } else if (op.op==IR_PUSH && !saved && regs[d] && regs[d]<=2) {
            saved=regs[d];
        } else if (op.op==IR_POP && saved) {
            regs[d]=saved;
            saved=0;
        } else if (op.op==IR_LEA_RIP_RELOC) {
            if (s!=REL_SYM || op.aux || op.imm>=env.num_syms || op.imm>=env.max_syms)
                return false;
            const SymRec& sym=env.syms[op.imm];
            if (sym.kind!=SYM_VAR || sym.linkage!=LINK_STATIC || !sym.is_defined ||
                sym.is_tls || sym.is_alias || sym.is_weak || sym.explicit_section ||
                (sym.section!=SEC_RODATA && sym.section!=SEC_DATA && sym.section!=SEC_BSS))
                return false;
            regs[d]=i;
        } else if ((op.op==IR_MOV_RI64 || op.op==IR_MOV_RI32) && op.imm<=65535) {
            regs[d]=i;
        } else if (op.op==IR_MOV_RR32 || (op.op>=IR_MOVSX_RR8 && op.op<=IR_MOVSXD_RR)) {
            // Forward a conversion only if the full value is unchanged.
            if (regs[s]<3 || ops[regs[s]].op==IR_LEA_RIP_RELOC) return false;
            unsigned limit=op.op==IR_MOVSX_RR8 ? 127 : op.op==IR_MOVZX_RR8 ? 255 :
                           op.op==IR_MOVSX_RR16 ? 32767 : 65535;
            if (ops[regs[s]].imm>limit) return false;
            regs[d]=regs[s];
        } else if (op.op>=IR_MOV_MR64 && op.op<=IR_MOV_MR8) {
            if (count==2 || op.imm || !regs[d] || regs[d]>2 || regs[s]<3 ||
                (ops[regs[s]].op==IR_LEA_RIP_RELOC && op.op!=IR_MOV_MR64)) return false;
            plan.stores[count++]={regs[s],uint8_t(regs[d]-1),uint8_t(IR_MOV_MR8-op.op)};
        } else return false;
    }
    if (saved || !count) return false;
    plan.ops=ops;
    plan.count=count;
    plan.params=ft.members_count;
    return true;
}
} // namespace a64_constant_store
