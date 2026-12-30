#pragma once
#include "gpu_a64_logical.cuh"
#include "gpu_a64_subtract.cuh"

// Specialize a pure static predicate called with one word input and one
// constant. Each Set is an exact membership test, false for every input
// outside [0,63]. We never infer behavior by sampling the input domain.
namespace a64_predicate {
enum Kind : uint8_t { Unknown, Input, Number, Set };
struct Value {
    uint64_t bits;
    Kind kind;
    __device__ static Value number(unsigned v) { return {v,Number}; }
    __device__ Value combine(Value other, bool either) const {
        if (kind==Number && other.kind==Number)
            return number(either ? bits|other.bits : bits&other.bits);
        if (kind==Set && other.kind==Set)
            return {either ? bits|other.bits : bits&other.bits,Set};
        if (kind==Number && other.kind==Set) return other.with_constant(bits,either);
        if (kind==Set && other.kind==Number) return with_constant(other.bits,either);
        return {};
    }
    __device__ Value with_constant(unsigned c, bool either) const {
        if (either) return c ? Value{} : *this;
        return c&1 ? *this : Value{0,Set};
    }
    __device__ Value compare(Value other, bool equal) const {
        if (kind==Number && other.kind==Number) return number((bits==other.bits)==equal);
        if (equal && kind==Input && other.kind==Number && other.bits<64)
            return {1ull<<other.bits,Set};
        if (equal && kind==Number && other.kind==Input && bits<64)
            return {1ull<<bits,Set};
        if (!equal && kind==Set && other.kind==Number && !other.bits) return *this;
        return {};
    }
};

// Reuse the checked, distinct frame-slot bindings of the pre-allocation
// reader. Only the low word of either argument is ever observed.
struct Reader : a64_subtract::Reader {
    __device__ Reader(const IrOp* code, unsigned length)
        : a64_subtract::Reader{code,length,0,0,0,0,0,false} {}
    __device__ bool begin(uint64_t& slot) {
        if (n<8 || n>4096) return false;
        for (unsigned k=0;k<n;++k) if (ops[k].flags) return false;
        if (!take(IR_PUSH,RBP) || !take(IR_MOV_RR64,RBP,RSP) ||
            ops[i].op!=IR_PROLOGUE_SUB_RSP || ops[i].imm>128) return false;
        ++i;
        take(IR_NOP);
        return spill(slot,RDI,true);
    }
    __device__ bool end() {
        return take(IR_JMP,0,0,i+1) && take(IR_LEAVE) && take(IR_RET) && i==n;
    }
    __device__ bool load(uint64_t slot) {
        return take(IR_MOV_RM32,RAX,RBP,slot) || take(IR_MOVSXD_RM,RAX,RBP,slot);
    }
    __device__ const IrOp* wrapper(unsigned& argument) {
        uint64_t slot,a,b;
        if (n>48 || !begin(slot) || !load(slot)) return nullptr;
        take(IR_MOV_RR32,RAX,RAX);
        if (!spill(a,RAX) || i>=n || (ops[i].op!=IR_MOV_RI32 && ops[i].op!=IR_MOV_RI64) ||
            ops[i].r1!=RAX) return nullptr;
        argument=ops[i++].imm;
        take(IR_MOV_RR32,RAX,RAX);
        take(IR_MOVSXD_RR,RAX,RAX);
        if (!spill(b,RAX) || !take(IR_MOV_RR64,R11,RSP) || !take(IR_SUB_RI64,RSP,0,16) ||
            !take(IR_AND_RI64,RSP,0,~uint64_t(15)) || !take(IR_MOV_MR64,RSP,R11) ||
            !take(IR_MOV_RM64,RDI,RBP,a) || !take(IR_MOV_RM64,RSI,RBP,b) || i>=n) return nullptr;
        const IrOp* call=ops+i++;
        if (call->op!=IR_CALL_SYM || call->aux || !take(IR_MOV_RM64,RSP,RSP) ||
            !take(IR_MOVZX_RR8,RAX,RAX) || !end()) return nullptr;
        return call;
    }
    __device__ __noinline__ bool evaluate(unsigned argument, uint64_t& result) {
        uint64_t slot,constant;
        if (!begin(slot) || !spill(constant,RSI,true)) return false;
        Value acc{}, temp{}, stack[8];
        unsigned sp=0;
        while (i<n) {
            if (load(slot)) { acc={0,Input}; continue; }
            if (load(constant)) { acc=Value::number(argument); continue; }
            const IrOp& op=ops[i];
            unsigned k=op.op;
            if (k==IR_JMP) {
                if (sp || acc.kind!=Set || !end()) return false;
                result=acc.bits;
                return true;
            }
            ++i;
            if (k==IR_NOP) continue;
            if (k==IR_PUSH && op.r1==RAX && sp<8 && acc.kind) stack[sp++]=acc;
            else if (k==IR_POP && op.r1==RCX && sp) temp=stack[--sp];
            else if (k==IR_MOV_RR64 && op.r1==RCX && op.r2==RAX) temp=acc;
            else if ((k==IR_MOV_RI64 || k==IR_MOV_RI32) && (op.r1==RAX || op.r1==RCX))
                (op.r1==RAX ? acc : temp)=Value::number(op.imm);
            else if ((k==IR_MOVSXD_RR || k==IR_MOV_RR32) && op.r1==RAX && op.r2==RAX) continue;
            else if ((k==IR_AND_RR32 || k==IR_OR_RR32) && op.r1==RAX && op.r2==RCX)
                acc=acc.combine(temp,k==IR_OR_RR32);
            else if ((k==IR_AND_RI32 || k==IR_OR_RI32) && op.r1==RAX)
                acc=acc.combine(Value::number(op.imm),k==IR_OR_RI32);
            else if ((k==IR_CMP_RI32 && op.r1==RAX) ||
                     (k==IR_CMP_RR32 && op.r1==RCX && op.r2==RAX)) {
                Value rhs=k==IR_CMP_RI32 ? Value::number(op.imm) : temp;
                bool equal=take(IR_SETCC,CC_E,RAX);
                if (!equal && !take(IR_SETCC,CC_NE,RAX)) return false;
                acc=acc.compare(rhs,equal);
            } else if (k==IR_TEST_RR64 && op.r1==RAX && op.r2==RAX && acc.kind==Set &&
                       take(IR_SETCC,CC_NE,RAX)) continue;
            else return false;
            if (!acc.kind) return false;
        }
        return false;
    }
};

__device__ inline bool eligible(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 const FuncJob& job, unsigned arity) {
    if (job.error_code || job.body_end<=job.body_start+1 || (job.func_flags & (16u|64u|256u|512u|1024u)) ||
        job.type_id>=env.num_types || job.body_end>=ts.total_tokens ||
        job.body_start<tu.tok_start || job.body_start>=job.body_end ||
        ts.d_kind[job.body_start+1]!=TK_RETURN) return false;
    const TypeRec& ft=env.types[job.type_id];
    if (ft.kind!=TY_FUNC || ft.is_variadic || ft.members_count!=arity ||
        ft.base>=env.num_types || env.types[ft.base].kind!=TY_BOOL ||
        ft.members_start>env.num_params || arity>env.num_params-ft.members_start) return false;
    for (unsigned a=0;a<arity;++a) {
        unsigned tid=env.params[ft.members_start+a].type_id;
        if (tid>=env.num_types) return false;
        const auto& t=env.types[tid];
        if (!ty_is_int(t) || t.size!=4 || t.is_atomic || t.addr_space) return false;
    }
    // Frame spill qualifiers are absent from IR. Require explicitly
    // spelled word parameters so a typedef cannot hide volatile accesses.
    unsigned pos=job.body_start;
    auto take=[&](unsigned kind) {
        if (pos<=tu.tok_start || ts.d_kind[pos-1]!=kind) return false;
        --pos;
        return true;
    };
    if (!take(TK_RPAREN)) return false;
    for (unsigned a=0;a<arity;++a) {
        if (!take(TK_IDENT)) return false;
        if (take(TK_IDENT)) {
            if (!take(TK_ENUM)) return false;
        } else {
            bool word=take(TK_INT);
            if (!take(TK_UNSIGNED) && !take(TK_SIGNED) && !word) return false;
        }
        if (!take(a+1==arity ? TK_LPAREN : TK_COMMA)) return false;
    }
    unsigned start=job.body_start;
    while (start>tu.tok_start && ts.d_kind[start-1]!=TK_SEMI && ts.d_kind[start-1]!=TK_RBRACE) --start;
    for (unsigned k=start;k<job.body_end;++k) {
        unsigned token=ts.d_kind[k];
        if (token==TK_VOLATILE || token==TK_ASM || token==TK_ATTRIBUTE) return false;
    }
    return true;
}

// Only non-inline unary callers are changed. Other lanes may read the
// immutable static inline binary helpers until the warp synchronizes.
__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 const FuncJob* jobs, IrOp* ir, IrFuncMeta* meta, unsigned j) {
    const auto& job=jobs[j];
    auto& fm=meta[j];
    if ((job.func_flags&1u) || fm.ir_len<16 || fm.ir_len>48 || !eligible(env,ts,tu,job,1)) return false;
    Reader wrapper(ir+fm.ir_off,fm.ir_len);
    unsigned argument;
    auto* call=wrapper.wrapper(argument);
    if (!call || call->imm>=env.num_syms) return false;
    const auto& sym=env.syms[call->imm];
    if (sym.kind!=SYM_FUNC || sym.linkage!=LINK_STATIC || !sym.is_defined || sym.is_alias ||
        sym.prior_declaration || sym.is_weak || sym.asm_name_len || sym.no_return) return false;
    for (unsigned k=tu.func_start;k<tu.func_start+tu.func_count;++k) {
        const auto& helper=jobs[k];
        if (helper.sym_id!=call->imm) continue;
        if (!(helper.func_flags&1u) || helper.tu_id!=job.tu_id || helper.type_id!=sym.type_id ||
            !eligible(env,ts,tu,helper,2)) return false;
        Reader reader(ir+meta[k].ir_off,meta[k].ir_len);
        uint64_t set;
        if (!reader.evaluate(argument,set)) return false;
        ir[fm.ir_off]={IR_A64_MEMBERSHIP,0,0,0,0,set};
        fm.ir_len=1;
        return true;
    }
    return false;
}

// A pure definition can still be interposed. Only publish local and hidden
// summaries, and require any earlier declarations to be plain prototypes.
// In particular, attributes such as noinline can occur on a prototype alone.
__device__ __noinline__ bool publishable(const TuEnv& env, const TokenStreamSoA& ts,
                                        const TuDesc& tu, const FuncJob& job) {
    if (job.sym_id>=env.num_syms || job.body_start<tu.tok_start || job.body_start>=ts.total_tokens) return false;
    const auto& sym=env.syms[job.sym_id];
    bool hidden=sym.elf_visibility ? sym.elf_visibility==3 : (env.compile_flags&CF_VIS_HIDDEN)!=0;
    if (sym.kind!=SYM_FUNC || !sym.is_defined || sym.section!=SEC_TEXT || sym.is_alias ||
        sym.is_weak || sym.asm_name_len || sym.no_return || sym.explicit_section ||
        sym.type_id!=job.type_id || (sym.linkage!=LINK_STATIC &&
        (sym.linkage!=LINK_GLOBAL || !hidden))) return false;
    if (!sym.prior_declaration) return true;
    // eligible() already proved a unary, named, scalar parameter.
    const auto* k=ts.d_kind;
    unsigned end=job.body_start, name=end;
    while (name>tu.tok_start && end-name<6 && k[name-1]!=TK_LPAREN) --name;
    if (name-tu.tok_start<3 || k[name-1]!=TK_LPAREN || k[name-2]!=TK_IDENT ||
        k[name-3]!=TK_BOOL || ts.d_val[name-2]!=sym.name_hash) return false;
    name-=2;
    for (unsigned j=name;j>tu.tok_start && name-j<4096;) {
        --j;
        if (k[j]!=TK_IDENT || ts.d_val[j]!=sym.name_hash) continue;
        if (j==tu.tok_start || k[j-1]!=TK_BOOL ||
            (j>tu.tok_start+1 && k[j-2]!=TK_SEMI && k[j-2]!=TK_RBRACE) ||
            name-j<=end-name || k[j+(end-name)]!=TK_SEMI) return false;
        for (unsigned a=1;a<end-name;++a)
            if (k[j+a]!=k[name+a] || (k[j+a]==TK_IDENT && a+2!=end-name &&
                ts.d_val[j+a]!=ts.d_val[name+a])) return false;
        if (ts.d_off[j]==sym.name_off) return true;
    }
    return false;
}

struct Guard {
    unsigned sym;
    uint64_t set;
};

__device__ inline unsigned width(uint64_t bits) {
#ifdef __CUDA_ARCH__
    return 64-__clzll(bits);
#else
    return 64-__builtin_clzll(bits);
#endif
}

// Match the last operand of "condition || !predicate(argument)". Keep
// evaluation of the argument, both writes of the boolean result, and the
// test that overwrites flags at their join. No other branch may enter
// the private call frame or consume a partially computed predicate.
__device__ __noinline__ void replace_guards(IrOp* ops, unsigned n, const Guard* guards, unsigned count) {
    if (n>1024) return;
    for (unsigned i=5;i+10<n;++i) {
        if (ops[i].op!=IR_CALL_SYM) continue;
        unsigned g=0;
        while (g<count && ops[i].imm!=guards[g].sym) ++g;
        if (g==count) continue;
        unsigned begin=i-5, fail=begin+14;
        uint64_t slot=ops[i-1].imm;
        Reader in(ops+begin,n-begin);
        if (!slot || (slot&7) || 0-slot>INT32_MAX ||
            !in.take(IR_MOV_RR64,R11,RSP) || !in.take(IR_SUB_RI64,RSP,0,16) ||
            !in.take(IR_AND_RI64,RSP,0,~uint64_t(15)) || !in.take(IR_MOV_MR64,RSP,R11) ||
            !in.take(IR_MOV_RM64,RDI,RBP,slot) || !in.take(IR_CALL_SYM,0,0,guards[g].sym) ||
            !in.take(IR_MOV_RM64,RSP,RSP) || !in.take(IR_MOVZX_RR8,RAX,RAX) ||
            !in.take(IR_TEST_RR64,RAX,RAX) || !in.take(IR_SETCC,CC_E,RAX) ||
            !in.take(IR_TEST_RR64,RAX,RAX) || !in.take(IR_JCC,CC_NE,0,fail) ||
            !in.take(IR_MOV_RI32,RAX) || !in.take(IR_JMP,0,0,fail+1) ||
            !in.take(IR_MOV_RI32,RAX,0,1) || !in.take(IR_TEST_RR64,RAX,RAX)) continue;
        bool safe=true;
        for (unsigned j=begin;j<=fail+1;++j) if (ops[j].flags || ops[j].aux) safe=false;
        for (unsigned j=0;j<n && safe;++j) {
            unsigned op=ops[j].op;
            if ((op==IR_JMP || op==IR_JCC || op==IR_A64_JUMP_LABEL) &&
                ops[j].imm>begin && ops[j].imm<begin+12) safe=false;
        }
        if (!safe) continue;
        uint64_t bits=guards[g].set;
        unsigned p=begin;
        ops[p++]=ops[i-1];
        if (!bits) ops[p++]={IR_JMP,0,0,0,0,fail};
        else {
            unsigned lo=a64_logical::first_bit(bits);
            bits>>=lo;
            if (lo) ops[p++]={IR_SUB_RI32,RDI,0,0,0,lo};
            ops[p++]={IR_CMP_RI32,RDI,0,0,0,width(bits)-1};
            ops[p++]={IR_JCC,CC_A,0,0,0,fail};
            if (bits&(bits+1)) {
                ops[p++]={IR_MOV_RR64,RCX,RDI,0,0,0};
                ops[p++]={IR_MOV_RI64,RAX,0,0,0,bits};
                ops[p++]={IR_SHR_CL64,RAX,0,0,0,0};
                ops[p++]={IR_AND_RI32,RAX,0,0,0,1};
                ops[p++]={IR_TEST_RR32,RAX,RAX,0,0,0};
                ops[p++]={IR_JCC,CC_E,0,0,0,fail};
            }
        }
        while (p<begin+12) ops[p++]={};
    }
}

// After subtracting the smallest member, an unsigned bounds check also
// excludes negative inputs. AArch64 masks variable shifts, so a sparse set
// always needs an independent bound, even when its width is 64.
__device__ inline unsigned select(uint64_t set, uint32_t* code) {
    if (!set) { code[0]=0x52800000; return 1; }
    unsigned lo=a64_logical::first_bit(set);
    set>>=lo;
    if (set==1) {
        code[0]=0x7100001f | lo<<10;
        code[1]=0x1a9f17e0; // cset w0,eq
        return 2;
    }
    unsigned n=0;
    unsigned width=a64_predicate::width(set);
    if (lo) code[n++]=0x51000000 | lo<<10;
    if (!(set&(set+1))) {
        code[n++]=0x7100001f | (width-1)<<10;
        code[n++]=0x1a9f87e0; // cset w0,ls
        return n;
    }
    // Use the GNU inverted-mask form when MOVN can materialize it
    // in one word. Wider masks are built directly a halfword at a time.
    if (width<=16) code[n++]=0x92800001 | unsigned(set)<<5; // movn x1,mask
    else {
        code[n++]=0xd2800001 | (unsigned(set)&65535)<<5;
        for (unsigned i=1;i<4;++i) {
            unsigned part=(set>>(i*16))&65535;
            if (part) code[n++]=0xf2800001 | i<<21 | part<<5;
        }
    }
    code[n++]=0x7100001f | width<<10;
    code[n++]=width<=16 ? 0x9ac02820 : 0x9ac02420; // asrv/lsrv x0,x1,x0
    code[n++]=0x12000000; // and w0,w0,#1
    if (width<=16) code[n++]=0x52000000; // undo mask inversion
    code[n++]=0x1a9f3000; // csel w0,w0,wzr,lo
    return n;
}
}
