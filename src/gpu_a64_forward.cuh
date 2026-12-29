#pragma once

// Prove a pointer wrapper can branch to its callee with x0 unchanged.
// Only the original pointer and a null pointer may flow through registers
// and aligned frame slots. Never elide an access through the argument.
namespace a64_forward {
struct Values {
    unsigned pointer, zero;

    __device__ void copy(unsigned dst, Values src, unsigned bit) {
        pointer = (pointer & ~dst) | ((src.pointer & bit) ? dst : 0u);
        zero = (zero & ~dst) | ((src.zero & bit) ? dst : 0u);
    }
};

__device__ inline bool pointer_params(const TuEnv& env, const TypeRec& f) {
    if (f.kind!=TY_FUNC || f.is_variadic || f.members_start>env.num_params ||
        f.members_count>env.num_params-f.members_start) return false;
    for (unsigned i=0; i<f.members_count; ++i) {
        unsigned id=env.params[f.members_start+i].type_id;
        if (id>=env.num_types || env.types[id].kind!=TY_PTR || env.types[id].is_atomic ||
            env.types[id].addr_space) return false;
    }
    return true;
}

__device__ __noinline__ const IrOp* match(const TuEnv& env, const TypeRec& ft,
                                         const IrOp* ops, unsigned n, bool& second) {
    if (n<10 || n>64 || ft.members_count!=1 || !pointer_params(env,ft) ||
        (ft.base!=TID_I32 && ft.base!=TID_U32 && ft.base!=TID_I64 && ft.base!=TID_U64) ||
        ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
        ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP) return nullptr;

    Values regs{1u<<RDI,0}, slots{};
    const IrOp* call=nullptr;
    bool frame=false, restored=false;
    for (unsigned i=3; i<n; ++i) {
        const IrOp& op=ops[i];
        unsigned a=op.r1, b=op.r2;
        if (a>=16 || b>=16 || (op.flags & 0x30)) return nullptr;
        if (op.op==IR_NOP) continue;
        if (call) {
            if (!restored) {
                if (op.op!=IR_MOV_RM64 || a!=RSP || b!=RSP || op.imm) return nullptr;
                restored=true;
                continue;
            }
            // AAPCS64 leaves the high half of a 32-bit result unspecified.
            if ((ft.base==TID_I32 || ft.base==TID_U32) && a==RAX && b==RAX &&
                (op.op==IR_MOVSXD_RR || op.op==IR_MOV_RR32)) continue;
            if (op.op==IR_JMP && op.imm>i && op.imm<n) {
                i=unsigned(op.imm)-1;
                continue;
            }
            return op.op==IR_LEAVE && i+1<n && ops[i+1].op==IR_RET ? call : nullptr;
        }

        // Consume the recorder's stack alignment sequence as a unit. A
        // stack argument, second call frame or stack guard must stay intact.
        if (!frame && op.op==IR_MOV_RR64 && a==R11 && b==RSP && i+3<n) {
            const IrOp *s=ops+i;
            if (s[1].op!=IR_SUB_RI64 || s[1].r1!=RSP || s[1].imm!=16 ||
                s[2].op!=IR_AND_RI64 || s[2].r1!=RSP || int(s[2].imm)!=-16 ||
                s[3].op!=IR_MOV_MR64 || s[3].r1!=RSP || s[3].r2!=R11 || s[3].imm ||
                ((s[1].flags | s[2].flags | s[3].flags) & 0x30)) return nullptr;
            regs.copy(1u<<R11,{},0);
            frame=true;
            i+=3;
            continue;
        }
        if (op.op==IR_CALL_SYM) {
            if (!frame || b!=REL_SYM || op.aux || op.imm>=env.num_syms ||
                !(regs.pointer & (1u<<RDI))) return nullptr;
            const auto& sym=env.syms[op.imm];
            if (sym.kind!=SYM_FUNC || sym.no_return || sym.type_id>=env.num_types) return nullptr;
            const auto& to=env.types[sym.type_id];
            if (to.base!=ft.base || (to.members_count!=1 && to.members_count!=2) ||
                !pointer_params(env,to)) return nullptr;
            second=to.members_count==2;
            if (second && !(regs.zero & (1u<<RSI))) return nullptr;
            call=&op;
            continue;
        }
        unsigned dst=1u<<a, src=1u<<b;
        if (op.op==IR_MOV_MR64 || op.op==IR_MOV_RM64 || op.op==IR_LEA) {
            bool store=op.op==IR_MOV_MR64;
            unsigned off=0u-unsigned(op.imm);
            if ((store ? a : b)!=RBP || !off || (off&7) || off>256 ||
                off>ops[2].imm || (!store && (a==RSP || a==RBP))) return nullptr;
            unsigned slot=1u<<((off-1)/8);
            // Addressing a first field can materialize &param on the way
            // to reloading param. Require an immediate, full-width reload
            // into the same register so that the slot address never escapes.
            if (op.op==IR_LEA) {
                if (++i>=n || ops[i].op!=IR_MOV_RM64 || ops[i].r1!=a ||
                    ops[i].r2!=a || ops[i].imm || (ops[i].flags & 0x30)) return nullptr;
            }
            if (store) slots.copy(slot,regs,src);
            else regs.copy(dst,slots,slot);
        } else if (a==RSP || a==RBP) return nullptr;
        else if (op.op==IR_MOV_RR64) regs.copy(dst,regs,src);
        else if ((op.op==IR_MOV_RI64 || op.op==IR_MOV_RI32) && !op.imm)
            regs.copy(dst,{0,1},1);
        else return nullptr;
    }
    return nullptr;
}
} // namespace a64_forward
