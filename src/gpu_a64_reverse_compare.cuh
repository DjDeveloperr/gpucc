#pragma once
#include "gpu_a64_forward.cuh"
#include "gpu_a64_subtract.cuh"

namespace a64_reverse_compare {
// Compare two integer arrays from the last element down. Bind distinct
// stack slots before promotion and check both exits and every backedge.
struct Reader : a64_subtract::Reader {
    uint64_t index=0, left=0, right=0;
    unsigned load, order=0;

    __device__ Reader(const IrOp* code, unsigned length, unsigned kind)
        : a64_subtract::Reader{code,length,0,0,0,0,0,kind==TY_I32 || kind==TY_U32},
          load(narrow ? (kind==TY_I32 ? IR_MOVSXD_RM : IR_MOV_RM32) : IR_MOV_RM64) {}

    __device__ bool store(uint64_t& slot, bool word) {
        return slot ? take(word ? IR_MOV_MR32 : IR_MOV_MR64,RBP,RAX,slot)
                    : spill(slot,RAX,word);
    }

    __device__ bool element(uint64_t ptr, uint64_t& value) {
        // Subscript fast path computes the offset first. The ordinary
        // recorder saves the pointer while evaluating the same offset.
        if (take(IR_MOV_RM64,RAX,RBP,ptr)) {
            if (!take(IR_PUSH,RAX) || !take(IR_MOVSXD_RM,RAX,RBP,index) ||
                !take(IR_IMUL_RRI64,RAX,RAX,narrow ? 4 : 8) || !take(IR_POP,RCX)) return false;
        } else if (!take(IR_MOVSXD_RM,RAX,RBP,index) || !take(IR_SHL_I64,RAX,narrow ? 2 : 3) ||
                   !take(IR_MOV_RM64,RCX,RBP,ptr)) return false;
        return take(IR_ADD_RR64,RAX,RCX) && take(load,RAX,RAX) && store(value,narrow);
    }

    __device__ bool compare() {
        return take(load,RAX,RBP,left) && take(IR_MOV_RR64,RCX,RAX) &&
               take(load,RAX,RBP,right) && take(narrow ? IR_CMP_RR32 : IR_CMP_RR64,RCX,RAX);
    }

    __device__ bool mismatch() {
        if (!compare() || i>=n) return false;
        order=ops[i].r1;
        return (order==CC_A || order==CC_B || order==CC_G || order==CC_L) &&
               take(IR_SETCC,order,RAX) && take(IR_TEST_RR64,RAX,RAX) &&
               take(IR_JCC,CC_E,0,i+3) && take(IR_MOV_RI64,RAX,0,1) &&
               take(IR_JMP,0,0,i+2) && take(IR_MOV_RI64,RAX,0,uint64_t(-1)) &&
               take(IR_JMP,0,0,n-2);
    }

    __device__ bool match() {
        if (n<55 || n>69) return false;
        for (unsigned k=0;k<n;++k) if (ops[k].flags || ops[k].aux) return false;
        if (!take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
            ops[2].imm>128 || (ops[2].imm&15) || !take(IR_PROLOGUE_SUB_RSP,RSP,0,ops[2].imm))
            return false;
        take(IR_NOP);
        uint64_t a,b,len;
        if (!spill(a,RDI) || !spill(b,RSI) || !spill(len,RDX,true)) return false;
        // Optional automatic zero initialization of the three private slots.
        if (take(IR_XOR_RR32,RAX,RAX) &&
            (!spill(index,RAX,true) || !take(IR_XOR_RR32,RAX,RAX) || !spill(left,RAX,narrow) ||
             !take(IR_XOR_RR32,RAX,RAX) || !spill(right,RAX,narrow))) return false;
        if (!take(IR_MOVSXD_RM,RAX,RBP,len) || !take(IR_SUB_RI32,RAX,0,1) ||
            !take(IR_MOVSXD_RR,RAX,RAX) || !store(index,true)) return false;
        unsigned head=i;
        if (!take(IR_MOVSXD_RM,RAX,RBP,index) || !take(IR_CMP_RI32,RAX) ||
            !take(IR_SETCC,CC_GE,RAX) || !take(IR_TEST_RR64,RAX,RAX) || i>=n) return false;
        uint64_t equal=ops[i].imm;
        if (!take(IR_JCC,CC_E,0,equal) || !element(a,left) || !element(b,right) ||
            !compare() || !take(IR_SETCC,CC_NE,RAX) || !take(IR_TEST_RR64,RAX,RAX) ||
            i>=n) return false;
        uint64_t next=ops[i].imm;
        if (!take(IR_JCC,CC_E,0,next) || i>=n) return false;
        bool jump=ops[i].op==IR_JMP;
        uint64_t target=ops[i].imm;
        if (!(jump ? take(IR_JMP,0,0,target) : mismatch()) || i!=next ||
            !take(IR_MOVSXD_RM,RAX,RBP,index) || !take(IR_MOV_RR64,R11,RAX) ||
            !take(IR_ADD_RI64,RAX,0,uint64_t(-1)) || !take(IR_MOVSXD_RR,RAX,RAX) ||
            !take(IR_MOV_MR32,RBP,RAX,index) || !take(IR_MOV_RR64,RAX,R11) ||
            !take(IR_JMP,0,0,head) || i!=equal || !take(IR_MOV_RI64,RAX) ||
            !take(IR_JMP,0,0,n-2)) return false;
        if (jump && (i!=target || i>=n || !take(IR_CLABEL,0,0,ops[i].imm) || !mismatch()))
            return false;
        return take(IR_LEAVE) && take(IR_RET) && i==n;
    }
};

// IR omits volatile qualifiers. Check the parameter declarations and
// body, including typedefs of pointers and their pointees.
__device__ inline bool plain(const TuEnv& env, const TokenStreamSoA& ts,
                              const TuDesc& tu, const FuncJob& job) {
    const auto* k=ts.d_kind;
    unsigned first=tu.tok_start, start=job.body_start;
    if (env.pch_src || !env.sym_hash || start<=first || start>=job.body_end ||
        job.body_end>=ts.total_tokens || k[start-1]!=TK_RPAREN) return false;
    while (start>first && k[start-1]!=TK_SEMI && k[start-1]!=TK_RBRACE) --start;
    for (unsigned i=start;i<job.body_end;++i) {
        if (k[i]==TK_VOLATILE || k[i]==TK_ASM || k[i]==TK_TYPEDEF || k[i]==TK_TYPEOF ||
            k[i]==TK_ATTRIBUTE) return false;
        if (k[i]!=TK_IDENT) continue;
        if (ts.d_val[i]==decl_fnv1a_cstr("_Atomic")) return false;
        int id=tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[i],ts.d_src+ts.d_off[i],ts.d_len[i]);
        if (id<0 || env.syms[id].kind!=SYM_TYPEDEF) continue;
        if (a64_forward::plain_alias(env,ts,first,i,8)) continue;
        unsigned p=a64_forward::alias_declaration(env,ts,first,i);
        if (p==UINT32_MAX || p<=first+2 || k[--p]!=TK_STAR) return false;
        if (k[p-1]==TK_IDENT) {
            if (!a64_forward::plain_alias(env,ts,first,--p,8)) return false;
        } else {
            if (!a64_forward::integer_spec(k[p-1])) return false;
            while (p>first && a64_forward::integer_spec(k[p-1])) --p;
        }
        if (p<=first || k[p-1]!=TK_TYPEDEF ||
            (p>first+1 && k[p-2]!=TK_SEMI && k[p-2]!=TK_RBRACE)) return false;
    }
    return true;
}

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                   const FuncJob& job, IrOp* ops, IrFuncMeta& fm) {
    constexpr uint64_t flags=CF_KERNEL_MODEL|CF_A64_OPT;
    if ((env.compile_flags&flags)!=flags ||
        (env.compile_flags&(CF_A64_GNU|CF_A64_COFF|CF_A64_PIC|CF_A64_UNWIND|CF_A64_DWARF4)) ||
        job.error_code || (job.func_flags&(16u|64u|256u|512u|1024u)) ||
        job.type_id>=env.num_types) return false;
    const auto& ft=env.types[job.type_id];
    if (!a64_forward::fixed_signature(env,ft) || ft.base!=TID_I32 || ft.members_count!=3)
        return false;
    const auto* args=env.params+ft.members_start;
    if (args[2].type_id!=TID_I32) return false;
    unsigned kind=0;
    for (unsigned a=0;a<2;++a) {
        unsigned id=args[a].type_id;
        if (a64_forward::scalar_width(env,id)!=8 || env.types[id].kind!=TY_PTR) return false;
        unsigned base=env.types[id].base;
        if (!a64_forward::scalar_width(env,base)) return false;
        unsigned t=env.types[base].kind;
        if ((t!=TY_I32 && t!=TY_U32 && t!=TY_I64 && t!=TY_U64) || (a && t!=kind)) return false;
        kind=t;
    }
    Reader reader(ops,fm.ir_len,kind);
    if (!reader.match() || !plain(env,ts,tu,job)) return false;
    ops[0]={IR_A64_REVERSE_COMPARE,uint8_t(reader.narrow ? 2 : 3),uint8_t(reader.order)};
    fm.ir_len=1;
    return true;
}

__device__ inline unsigned select(const IrOp& op, uint32_t* code) {
    constexpr unsigned idx=8, off=9, lhs=10, rhs=9;
    unsigned i=0;
    code[i++]=0x2a0203e0 | idx; // clear unspecified high half of length
    unsigned decrement=0xd1000400 | idx<<5 | idx;
    code[i++]=decrement;
    unsigned guard=i++;
    // Test bit 31 after wrapping subtraction, then scale the low 31 bits.
    code[i++]=0xd3400000 | (64u-op.r1)<<16 | 30u<<10 | idx<<5 | off;
    code[i++]=decrement;
    unsigned load=(op.r1==3 ? 0xf8606800 : 0xb8606800) | off<<16;
    code[i++]=load | 0u<<5 | lhs;
    code[i++]=load | 1u<<5 | rhs;
    code[i++]=(op.r1==3 ? 0xeb00001f : 0x6b00001f) | rhs<<16 | lhs<<5;
    unsigned back=(guard-i)&0x7ffff;
    code[i++]=0x54000000 | back<<5; // b.eq
    code[i++]=0x52800020 | idx;
    unsigned cc=op.r2==CC_A ? 8 : op.r2==CC_B ? 3 : op.r2==CC_G ? 12 : 11;
    code[i++]=0x5a800400 | idx<<16 | cc<<12 | idx<<5; // csneg w0,w8,w8,cc
    code[i++]=0xd65f03c0;
    code[guard]=0x37f80000 | (i-guard)<<5 | idx;
    code[i++]=0x2a1f03e0; // equal
    return i;
}
} // namespace a64_reverse_compare
