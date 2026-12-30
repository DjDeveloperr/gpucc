#pragma once
#include "gpu_a64_subtract.cuh"

// Inline little-endian unsigned word assembly/disassembly before dead
// static-inline pruning. Match the entire helper IR. A partially matched
// expression, a different byte order or an extra access keeps the call.
namespace a64_byte_transfer {
enum Kind : unsigned { None, Load, Store };

struct Reader : a64_subtract::Reader {
    __device__ Reader(const IrOp* code, unsigned length)
        : a64_subtract::Reader{code,length,0,0,0,0,0,false} {}

    __device__ bool match(Kind kind) {
        if (n<24 || n>64) return false;
        for (unsigned j=0;j<n;++j) if (ops[j].flags || ops[j].aux) return false;
        if (!take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
            ops[i].op!=IR_PROLOGUE_SUB_RSP || ops[i].imm>128) return false;
        ++i;
        take(IR_NOP);
        uint64_t ptr,value=0;
        if (!spill(ptr,RDI) || (kind==Store && !spill(value,RSI,true))) return false;
        for (unsigned byte=0;byte<4;++byte) {
            if (kind==Load && byte && !take(IR_PUSH,RAX)) return false;
            if (!take(IR_MOV_RM64,RAX,RBP,ptr)) return false;
            // A cast around p[i] goes through gen_postfix. Before the
            // immediate-ALU peephole it still spills p and evaluates i
            // separately, including the zero subscript. Require the
            // entire balanced sequence and the exact unsigned byte index.
            if (i+1<n && ops[i+1].op==IR_MOV_RI64 && take(IR_PUSH,RAX)) {
                if (!take(IR_MOV_RI64,RAX,0,byte) || !take(IR_POP,RCX) ||
                    !take(IR_ADD_RR64,RAX,RCX)) return false;
            } else if (byte && !take(IR_ADD_RI64,RAX,0,byte)) return false;
            if (kind==Load) {
                if (!take(IR_MOVZX_RM8,RAX,RAX)) return false;
                take(IR_MOV_RR32,RAX,RAX);
                if (byte) {
                    if (!take(IR_SHL_I64,RAX,8*byte)) return false;
                    take(IR_MOV_RR32,RAX,RAX);
                    if (!take(IR_POP,RCX) || !take(IR_OR_RR32,RAX,RCX)) return false;
                }
            } else {
                if (!take(IR_PUSH,RAX) || !take(IR_MOV_RM32,RAX,RBP,value)) return false;
                take(IR_MOV_RR32,RAX,RAX);
                if (byte && !take(IR_SHR_I64,RAX,8*byte)) return false;
                take(IR_MOVZX_RR8,RAX,RAX);
                if (!take(IR_POP,RCX) || !take(IR_MOV_MR8,RCX,RAX)) return false;
            }
        }
        if (kind==Load) return finish();
        return take(IR_LEAVE) && take(IR_RET) && i==n;
    }
};

// Qualifiers do not survive in scalar IR. Prove a plain, file-scope
// unsigned typedef, optionally through another such typedef. Bound each
// search to the beginning of the translation unit and fail closed.
__device__ inline bool same(const TokenStreamSoA& ts, unsigned a, unsigned b) {
    return ts.d_val[a]==ts.d_val[b] &&
           dev_streq(ts.d_src+ts.d_off[a],ts.d_len[a],ts.d_src+ts.d_off[b],ts.d_len[b]);
}

__device__ bool plain(const TokenStreamSoA& ts, unsigned first, unsigned name, unsigned type) {
    const auto* k=ts.d_kind;
    for (unsigned pass=0;pass<2;++pass) {
        unsigned depth=0, prev=name;
        for (unsigned i=first;i<name && i-first<1024;++i) {
            if (k[i]==TK_LBRACE) ++depth;
            if (k[i]==TK_RBRACE && depth) --depth;
            if (depth || k[i]!=TK_TYPEDEF || name-i<4 ||
                (i!=first && k[i-1]!=TK_SEMI && k[i-1]!=TK_RBRACE)) continue;
            if (name-i>=5 && k[i+1]==TK_UNSIGNED && k[i+2]==type &&
                k[i+3]==TK_IDENT && k[i+4]==TK_SEMI && same(ts,name,i+3)) return true;
            if (k[i+1]==TK_IDENT && k[i+2]==TK_IDENT && k[i+3]==TK_SEMI &&
                same(ts,name,i+2)) { name=i+1; break; }
        }
        if (prev==name) break;
    }
    return false;
}

__device__ bool signature(const TokenStreamSoA& ts, const TuDesc& tu, const FuncJob& job, Kind kind) {
    if (job.body_start<tu.tok_start || job.body_start>=job.body_end ||
        job.body_end>=ts.total_tokens || job.body_end-job.body_start>128) return false;
    unsigned pos=job.body_start;
    auto take=[&](unsigned token) {
        if (pos<=tu.tok_start || ts.d_kind[pos-1]!=token) return false;
        --pos;
        return true;
    };
    unsigned value=0, word=0, byte=0;
    auto integer=[&](unsigned type,unsigned& alias) {
        if (take(TK_IDENT)) { alias=pos; return plain(ts,tu.tok_start,pos,type); }
        return take(type) && take(TK_UNSIGNED);
    };
    if (!take(TK_RPAREN)) return false;
    if (kind==Store) {
        if (!take(TK_IDENT)) return false;
        value=pos;
        if (!integer(TK_INT_KW,word) || !take(TK_COMMA)) return false;
    }
    if (!take(TK_IDENT)) return false;
    unsigned pointer=pos;
    if (!take(TK_STAR) || !integer(TK_CHAR_KW,byte)) return false;
    if (kind==Load) take(TK_CONST);
    if (!take(TK_LPAREN) || !take(TK_IDENT) ||
        !(kind==Load ? integer(TK_INT_KW,word) : take(TK_VOID)) ||
        !take(TK_INLINE) || !take(TK_STATIC)) return false;
    if (pos>tu.tok_start && ts.d_kind[pos-1]!=TK_SEMI && ts.d_kind[pos-1]!=TK_RBRACE) return false;
    // Exclude casts through other aliases, including volatile pointers.
    for (unsigned j=job.body_start+1;j<job.body_end;++j) {
        unsigned k=ts.d_kind[j];
        if (k==TK_VOLATILE || k==TK_ATTRIBUTE || k==TK_ASM || k==TK_TYPEOF || k==TK_STAR) return false;
        if (k==TK_IDENT && !same(ts,j,pointer) && !(value && same(ts,j,value)) &&
            !(word && same(ts,j,word)) && !(byte && same(ts,j,byte))) return false;
    }
    return true;
}

__device__ __noinline__ Kind classify(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                      const FuncJob& job, const IrOp* ir, const IrFuncMeta& fm) {
    if (job.error_code || !(job.func_flags&1u) || (job.func_flags&(16u|32u|64u|256u|512u|1024u)) ||
        job.sym_id>=env.num_syms || job.type_id>=env.num_types) return None;
    const auto& sym=env.syms[job.sym_id];
    const auto& ft=env.types[job.type_id];
    if (sym.kind!=SYM_FUNC || sym.linkage!=LINK_STATIC || !sym.is_defined || sym.is_alias ||
        sym.is_weak || sym.asm_name_len || sym.prior_declaration || sym.no_return ||
        sym.type_id!=job.type_id || ft.kind!=TY_FUNC || ft.is_variadic || ft.base>=env.num_types ||
        ft.members_start>env.num_params || ft.members_count>env.num_params-ft.members_start) return None;
    Kind kind=ft.members_count==1 && env.types[ft.base].kind==TY_U32 ? Load :
              ft.members_count==2 && env.types[ft.base].kind==TY_VOID ? Store : None;
    if (!kind) return None;
    auto* params=env.params+ft.members_start;
    if (params[0].type_id>=env.num_types) return None;
    const auto& ptr=env.types[params[0].type_id];
    if (ptr.kind!=TY_PTR || ptr.is_atomic || ptr.addr_space || ptr.base>=env.num_types) return None;
    const auto& byte=env.types[ptr.base];
    if (byte.kind!=TY_U8 || byte.is_atomic || byte.addr_space) return None;
    unsigned word=kind==Load ? ft.base : params[1].type_id;
    if (word>=env.num_types || env.types[word].kind!=TY_U32 || env.types[word].is_atomic ||
        env.types[word].addr_space || !Reader(ir+fm.ir_off,fm.ir_len).match(kind)) return None;
    return signature(ts,tu,job,kind) ? kind : None;
}

// Preserve argument evaluation and the ABI argument loads. Only remove
// the private stack adjustment when no branch can enter its interior.
__device__ __noinline__ void replace(IrOp* ops, unsigned n, unsigned load, unsigned store) {
    if (n>1024) return;
    for (unsigned i=5;i+1<n;++i) {
        if (ops[i].op!=IR_CALL_SYM || ops[i].aux || ops[i].flags || ops[i].imm>=UINT32_MAX) continue;
        bool write=ops[i].imm==store;
        if ((!write && ops[i].imm!=load) || (write && i<6)) continue;
        unsigned begin=i-(write ? 6 : 5);
        Reader in(ops+begin,n-begin);
        if (!in.take(IR_MOV_RR64,R11,RSP) || !in.take(IR_SUB_RI64,RSP,0,16) ||
            !in.take(IR_AND_RI64,RSP,0,~uint64_t(15)) || !in.take(IR_MOV_MR64,RSP,R11) ||
            !in.take(IR_MOV_RM64,RDI,RBP,ops[begin+4].imm) ||
            (write && !in.take(IR_MOV_RM64,RSI,RBP,ops[begin+5].imm)) ||
            !in.take(IR_CALL_SYM,0,0,ops[i].imm) || !in.take(IR_MOV_RM64,RSP,RSP)) continue;
        bool safe=true;
        for (unsigned j=begin;j<=i+1;++j) if (ops[j].flags) safe=false;
        for (unsigned j=0;j<n && safe;++j) {
            unsigned op=ops[j].op;
            if ((op==IR_JCC || op==IR_JMP || op==IR_A64_JUMP_LABEL) &&
                ops[j].imm>begin && ops[j].imm<=i+1) safe=false;
        }
        if (!safe) continue;
        for (unsigned j=begin;j<begin+4;++j) ops[j]={};
        ops[i]=write ? IrOp{IR_MOV_MR32,RDI,RSI,0,0,0} : IrOp{IR_MOV_RM32,RAX,RDI,0,0,0};
        ops[i+1]={};
    }
}
}
