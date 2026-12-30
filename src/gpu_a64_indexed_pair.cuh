#pragma once
#include "gpu_a64_subtract.cuh"

// A guarded lookup of two fields from the same private array. Prove both
// short-circuit expressions before promotion, while the index and the two
// output pointers still have distinct, non-escaping stack slots.
namespace a64_indexed_pair {
struct Reader : a64_subtract::Reader {
    uint64_t index, first, second, bound;
    const IrOp* table;
    unsigned scale;

    __device__ Reader(const IrOp* p, unsigned length) : a64_subtract::Reader{p,length} {}

    // The preceding Boolean in RAX and the pointer's null test share
    // the same true edge. Check both targets and the join.
    __device__ bool or_null(uint64_t slot) {
        unsigned yes=i+9;
        return take(IR_TEST_RR64,RAX,RAX) && take(IR_JCC,CC_NE,0,yes) &&
               take(IR_MOV_RM64,RAX,RBP,slot) && take(IR_TEST_RR64,RAX,RAX) &&
               take(IR_SETCC,CC_E,RAX) && take(IR_TEST_RR64,RAX,RAX) &&
               take(IR_JCC,CC_NE,0,yes) && take(IR_MOV_RI32,RAX) &&
               take(IR_JMP,0,0,yes+1) && take(IR_MOV_RI32,RAX,0,1);
    }

    __device__ bool result(unsigned value) {
        return take(IR_MOV_RI64,RAX,0,value) && take(IR_TEST_RR64,RAX,RAX) &&
               take(IR_SETCC,CC_NE,RAX) && take(IR_JMP,0,0,n-2);
    }

    __device__ bool address(uint64_t slot) {
        return take(IR_MOV_RM64,RAX,RBP,slot) && take(IR_PUSH,RAX) &&
               take(IR_LEA_RIP_RELOC,RAX,REL_SYM,table->imm) && take(IR_PUSH,RAX) &&
               take(IR_MOV_RM32,RAX,RBP,index) && take(IR_IMUL_RRI64,RAX,RAX,16) &&
               take(IR_POP,RCX) && take(IR_ADD_RR64,RAX,RCX);
    }

    __device__ bool store() {
        return take(IR_POP,RCX) && take(IR_MOV_MR64,RCX,RAX);
    }

    __device__ bool match() {
        if (n!=64 && n!=65) return false;
        for (unsigned k=0;k<n;++k) if (ops[k].flags || ops[k].aux) return false;
        if (!take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
            ops[2].imm>128 || (ops[2].imm&15) || !take(IR_PROLOGUE_SUB_RSP,RSP,0,ops[2].imm))
            return false;
        take(IR_NOP);
        if (!spill(index,RDI,true) || !spill(first,RSI) || !spill(second,RDX) ||
            !take(IR_MOV_RM32,RAX,RBP,index)) return false;
        bound=ops[i].imm;
        if (!bound || bound>65536 || !take(IR_CMP_RI32,RAX,0,bound) || !take(IR_SETCC,CC_AE,RAX) ||
            !or_null(first) || !or_null(second) || !take(IR_TEST_RR64,RAX,RAX) ||
            !take(IR_JCC,CC_E,0,i+5) || !result(0)) return false;
        table=ops+i+2;
        if (!address(first) || !take(IR_MOV_RM64,RAX,RAX) || !store() ||
            !address(second) || !take(IR_ADD_RI64,RAX,0,8)) return false;
        if (take(IR_MOVZX_RM8,RAX,RAX)) scale=0;
        else if (take(IR_MOVZX_RM16,RAX,RAX)) scale=1;
        else if (take(IR_MOV_RM32,RAX,RAX)) scale=2;
        else if (take(IR_MOV_RM64,RAX,RAX)) scale=3;
        else return false;
        return store() && result(1) && take(IR_LEAVE) && take(IR_RET) && i==n;
    }
};

// The shared IR does not encode volatile private slots. Require an
// explicit unsigned index and plain outer pointer declarators.
__device__ inline bool plain(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                             const FuncJob& job, const FuncParamRec* args) {
    const auto* k=ts.d_kind;
    unsigned pos=job.body_start;
    if (env.pch_src || !k || !ts.d_off || pos<=tu.tok_start || job.body_end<=pos+1 ||
        job.body_end>=ts.total_tokens || k[--pos]!=TK_RPAREN) return false;
    for (unsigned j=2;j>0;--j) {
        if (pos-tu.tok_start<2 || k[pos-1]!=TK_IDENT || k[pos-2]!=TK_STAR ||
            ts.d_off[pos-1]!=args[j].name_off) return false;
        pos-=2;
        while (pos>tu.tok_start && k[pos-1]!=TK_COMMA && k[pos-1]!=TK_LPAREN) --pos;
        if (pos==tu.tok_start || k[--pos]!=TK_COMMA) return false;
    }
    if (pos<=tu.tok_start || k[--pos]!=TK_IDENT || ts.d_off[pos]!=args[0].name_off) return false;
    while (pos>tu.tok_start && (k[pos-1]==TK_UNSIGNED || k[pos-1]==TK_INT_KW)) --pos;
    if (pos==tu.tok_start || k[pos-1]!=TK_LPAREN) return false;
    // The common leaf guard runs again after folding. Reject here too
    // so any ineligible function keeps the complete original IR.
    while (pos>tu.tok_start && k[pos-1]!=TK_SEMI && k[pos-1]!=TK_RBRACE) --pos;
    for (;pos<job.body_end;++pos)
        if (k[pos]==TK_VOLATILE || k[pos]==TK_ASM || k[pos]==TK_ATTRIBUTE) return false;
    return true;
}

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                   const FuncJob& job, IrOp* ops, IrFuncMeta& fm) {
    constexpr uint64_t required=CF_AARCH64|CF_A64_GNU|CF_A64_OPT|CF_A64_OPT3;
    if ((env.compile_flags&required)!=required ||
        (env.compile_flags&(CF_A64_COFF|CF_A64_TINY|CF_STRICT_ALIGN)) || job.error_code ||
        (job.func_flags&(16u|64u|256u|512u|1024u)) || job.type_id>=env.num_types) return false;
    const auto& ft=env.types[job.type_id];
    if (ft.kind!=TY_FUNC || ft.base!=TID_BOOL || ft.is_variadic || ft.members_count!=3 ||
        env.num_params<3 || ft.members_start>env.num_params-3) return false;
    const auto* args=env.params+ft.members_start;
    if (args[0].type_id!=TID_U32) return false;
    for (unsigned j=1;j<3;++j) {
        if (args[j].type_id>=env.num_types) return false;
        const auto& ptr=env.types[args[j].type_id];
        if (ptr.kind!=TY_PTR || ptr.size!=8 || ptr.is_atomic || ptr.addr_space ||
            ptr.base>=env.num_types || env.types[ptr.base].size!=8 || env.types[ptr.base].is_atomic)
            return false;
    }
    Reader r(ops,fm.ir_len);
    if (!r.match() || r.table->imm>=env.num_syms || r.table->imm>=env.max_syms) return false;
    const auto& s=env.syms[r.table->imm];
    if (s.kind!=SYM_VAR || s.linkage!=LINK_STATIC || !s.is_defined || !s.read_only ||
        s.is_tls || s.is_alias || s.is_weak || s.explicit_section || s.asm_name_len ||
        s.type_id>=env.num_types) return false;
    const auto& array=env.types[s.type_id];
    if (array.kind!=TY_ARRAY || array.array_len<r.bound || array.base>=env.num_types) return false;
    const auto& row=env.types[array.base];
    if (row.kind!=TY_STRUCT || row.size!=16 || row.align<8 || row.is_packed ||
        !plain(env,ts,tu,job,args)) return false;
    // Leave the symbolic address visible to the normal reachability and
    // relocation passes. No table contents are needed for selection.
    ops[0]={IR_A64_INDEXED_PAIR,uint8_t(r.scale),0,0,unsigned(r.bound)};
    ops[1]=*r.table;
    fm.ir_len=2;
    return true;
}

__device__ inline void emit(A64Emitter& a, const IrOp* ops) {
    unsigned last=ops[0].aux-1, scale=ops[0].r1;
    // A null first pointer forces Z=1 on the next comparison. Either
    // null pointer then forces C=1,Z=0, the unsigned out-of-range case.
    a.emit(0xf100003f); // cmp x1,#0
    if (last>31) a.emit(0x52800003 | last<<5); // mov w3,last
    a.emit(0xfa401844); // ccmp x2,#0,#4,ne
    a.emit(last>31 ? 0x7a431002 : 0x7a401802 | last<<16); // ccmp w0,last,#2,ne
    unsigned branch=a.pos;
    a.emit(0);
    a.emit(0xd37c7c03); // ubfiz x3,x0,#4,#32
    a.reloc(ops[1],275); a.emit(0x90000004); // adrp x4,table
    a.reloc(ops[1],277); a.emit(0x91000084); // add x4,x4,:lo12:table
    a.emit(0x52800020); // mov w0,#1
    a.emit(0x8b030085); // add x5,x4,x3
    a.emit(0xf8636883); // ldr x3,[x4,x3]
    a.emit(0xf9000023); // str x3,[x1]
    a.emit(0x394000a1 | scale<<30 | (8u>>scale)<<10); // unsigned load at [x5,#8]
    a.emit(0xf9000041); // str x1,[x2]
    a.emit(0xd65f03c0);
    if (a.code) a.code[branch]=0x54000008 | (a.pos-branch)<<5; // b.hi failure
    a.emit(0x52800000); // mov w0,#0
    a.emit(0xd65f03c0);
}
} // namespace a64_indexed_pair
