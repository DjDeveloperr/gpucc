#pragma once
#include "gpu_a64_forward.cuh"
#include "gpu_a64_subtract.cuh"

namespace a64_global_store {
// One page pair addresses the first field. Subsequent offsets count
// doublewords from it and must fit a signed STP immediate.
struct Plan {
    unsigned symbol, base;
    uint8_t count, delta[6];

    __device__ void emit(A64Emitter& a) const {
        IrOp address{IR_MOV_SYM_32S,RAX,REL_SYM,0,base,symbol};
        constexpr unsigned ptr=8;
        a.reloc(address,275);
        a.emit(0x90000000 | ptr);
        a.reloc(address,277);
        a.emit(0x91000000 | ptr<<5 | ptr);
        for (unsigned j=0;j<count;++j) {
            unsigned off=delta[j];
            if (j+1<count && delta[j+1]==off+1) {
                a.emit(0xa9000000 | off<<15 | (j+1)<<10 | ptr<<5 | j);
                ++j;
            } else a.emit(0xf9000000 | off<<10 | ptr<<5 | j);
        }
        a.emit(0xd65f03c0);
    }
};

// Accept both the private spills from the recorder and the corresponding
// register moves after promotion. Each value must still name its incoming
// pointer when the store consumes it.
__device__ __noinline__ bool select(const TuEnv& env, const TypeRec& ft,
                                    const IrOp* ops, unsigned n, Plan& plan) {
    constexpr uint64_t flags=CF_KERNEL_MODEL|CF_A64_OPT;
    unsigned count=ft.members_count;
    if ((env.compile_flags&flags)!=flags ||
        (env.compile_flags&(CF_A64_GNU|CF_A64_COFF|CF_A64_PIC|CF_A64_UNWIND|CF_A64_DWARF4|
                            CF_A64_TINY|CF_STRICT_ALIGN)) ||
        ft.base!=TID_VOID || count<2 || count>6 || !a64_forward::pointer_params(env,ft) ||
        n<16 || n>48 || ops[2].imm>128 || (ops[2].imm&15)) return false;
    for (unsigned i=0;i<n;++i) if (ops[i].flags || ops[i].aux) return false;
    a64_subtract::Reader r{ops,n};
    if (!r.take(IR_PUSH,RBP) || !r.take(IR_MOV_RR64,RBP,RSP) ||
        !r.take(IR_PROLOGUE_SUB_RSP,RSP,0,ops[2].imm)) return false;
    r.take(IR_NOP);
    constexpr unsigned args[]={RDI,RSI,RDX,RCX,R8,R9};
    uint64_t slots[6]{};
    unsigned saved=0;
    for (unsigned j=0;j<count;++j) {
        const auto& op=ops[r.i];
        if (env.types[env.params[ft.members_start+j].type_id].size!=8) return false;
        if (op.op==IR_MOV_MR64) {
            if (!r.spill(slots[j],args[j])) return false;
        } else {
            unsigned reg=op.r1;
            if ((reg!=RBX && (reg<R12 || reg>R15)) || (saved & (1u<<reg)) ||
                !r.take(IR_MOV_RR64,reg,args[j])) return false;
            saved|=1u<<reg;
            slots[j]=reg;
        }
    }
    if (ops[r.i].imm>=env.num_syms || ops[r.i].imm>=env.max_syms) return false;
    plan.symbol=ops[r.i].imm;
    const auto& dest=env.syms[plan.symbol];
    if (dest.kind!=SYM_VAR || dest.linkage!=LINK_GLOBAL || !dest.is_defined ||
        dest.is_tls || dest.is_alias || dest.is_weak || dest.read_only || dest.explicit_section ||
        dest.retain_object || dest.asm_name_len || (dest.section!=SEC_DATA && dest.section!=SEC_BSS) ||
        dest.type_id>=env.num_types) return false;
    const auto& type=env.types[dest.type_id];
    if (type.kind!=TY_STRUCT || !type.is_complete || type.is_packed || type.is_atomic ||
        type.addr_space || type.size<8 || (dest.object_align ? dest.object_align : type.align)<8)
        return false;
    for (unsigned j=0;j<count;++j) {
        if (!r.take(IR_MOV_SYM_32S,RAX,REL_SYM,plan.symbol) || r.i>=n) return false;
        uint64_t offset=0;
        if (ops[r.i].op==IR_ADD_RI64) {
            offset=ops[r.i].imm;
            if (!r.take(IR_ADD_RI64,RAX,0,offset)) return false;
        }
        if (offset>type.size-8 || offset>INT32_MAX || (offset&7)) return false;
        if (!j) plan.base=offset;
        unsigned delta=unsigned(offset)-plan.base;
        if (delta>63*8 || (j && delta/8<=plan.delta[j-1])) return false;
        plan.delta[j]=delta/8;
        bool promoted=slots[j]<16;
        if (promoted) {
            if (!r.take(IR_MOV_RR64,RCX,RAX) || !r.take(IR_MOV_RR64,RAX,slots[j]) ||
                !r.take(IR_NOP,RCX)) return false;
        } else if (!r.take(IR_PUSH,RAX) || !r.take(IR_MOV_RM64,RAX,RBP,slots[j]) ||
                   !r.take(IR_POP,RCX)) return false;
        if (!r.take(IR_MOV_MR64,RCX,RAX)) return false;
    }
    if (!r.take(IR_LEAVE) || !r.take(IR_RET) || r.i!=n) return false;
    plan.count=count;
    return true;
}

// IR lacks member qualifiers. Only pair ordinary integer fields declared
// directly in the record or in one unqualified anonymous struct.
__device__ __noinline__ bool plain(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                   const FuncJob& job, const Plan& plan) {
    if (!ts.d_match || !ts.d_off || !ts.d_val || !ts.d_len || !ts.d_src ||
        !a64_forward::plain_slots(env,ts,tu,job)) return false;
    const auto* k=ts.d_kind;
    auto token=[&](unsigned off) {
        unsigned lo=tu.tok_start,hi=job.body_start;
        while (lo<hi) {
            unsigned mid=lo+(hi-lo)/2;
            if (ts.d_off[mid]<off) lo=mid+1;
            else hi=mid;
        }
        return lo<job.body_start && ts.d_off[lo]==off && k[lo]==TK_IDENT ? lo : 0u;
    };
    const auto& dest=env.syms[plan.symbol];
    unsigned name=token(dest.name_off);
    if (name<tu.tok_start+2 || k[name-1]!=TK_IDENT || k[name-2]!=TK_STRUCT) return false;
    unsigned start=name-2;
    if (start>tu.tok_start && k[start-1]==TK_EXTERN) --start;
    if (start>tu.tok_start && k[start-1]!=TK_SEMI && k[start-1]!=TK_RBRACE) return false;
    unsigned found=0;
    auto fields=[&](const TypeRec& t,unsigned base) {
        if (t.members_start>env.num_fields || t.members_count>env.num_fields-t.members_start)
            return false;
        for (unsigned j=0;j<t.members_count && found<plan.count;++j) {
            const auto& f=env.fields[t.members_start+j];
            if (f.is_anon || uint64_t(base)+f.offset!=plan.base+8u*plan.delta[found]) continue;
            if (f.bit_width || f.type_id>=env.num_types || a64_forward::scalar_width(env,f.type_id)!=8 ||
                !ty_is_int(env.types[f.type_id])) return false;
            unsigned pos=token(f.name_off);
            if (!pos || (k[pos+1]!=TK_COMMA && k[pos+1]!=TK_SEMI)) return false;
            while (pos>=tu.tok_start+2 && k[pos-1]==TK_COMMA && k[pos-2]==TK_IDENT) pos-=2;
            if (pos<=tu.tok_start || !a64_forward::integer_spec(k[pos-1])) return false;
            while (pos>tu.tok_start && a64_forward::integer_spec(k[pos-1])) --pos;
            if (pos<=tu.tok_start || (k[pos-1]!=TK_SEMI && k[pos-1]!=TK_LBRACE)) return false;
            ++found;
        }
        return true;
    };
    const auto& outer=env.types[dest.type_id];
    if (!fields(outer,0)) return false;
    if (found) return found==plan.count;
    for (unsigned j=0;j<outer.members_count;++j) {
        const auto& f=env.fields[outer.members_start+j];
        if (!f.is_anon || f.offset>plan.base || f.type_id>=env.num_types) continue;
        const auto& t=env.types[f.type_id];
        if (t.kind!=TY_STRUCT || t.is_atomic || t.is_packed || plan.base-f.offset>=t.size) continue;
        unsigned end=t.definition_end;
        if (end<=tu.tok_start || end>=job.body_start || k[end-1]!=TK_RBRACE || k[end]!=TK_SEMI)
            return false;
        unsigned open=ts.d_match[end-1];
        return open>=tu.tok_start+2 && open<end && k[open-1]==TK_STRUCT &&
               (k[open-2]==TK_LBRACE || k[open-2]==TK_SEMI) && fields(t,f.offset) && found==plan.count;
    }
    return false;
}
} // namespace a64_global_store
