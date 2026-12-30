#pragma once
#include "gpu_a64_vararg_forward.cuh"

// AAPCS64 direct calls need only a frame record if no locals survive
// a call. Match the complete recorder output before register allocation so
// that displaced helper calls also disappear from the reachability graph.
namespace a64_call_sequence {
__device__ inline bool op(const IrOp& x, unsigned kind, unsigned a=0, unsigned b=0,
                          uint64_t imm=0, unsigned aux=0) {
    return x.op==kind && x.r1==a && x.r2==b && !x.flags && x.imm==imm && x.aux==aux;
}

__device__ inline bool frame(const IrOp* p, unsigned n, unsigned size) {
    return op(p[0],IR_PUSH,RBP) && op(p[1],IR_MOV_RR64,RBP,RSP) &&
           op(p[2],IR_PROLOGUE_SUB_RSP,RSP,0,size) &&
           op(p[n-2],IR_LEAVE) && op(p[n-1],IR_RET);
}

__device__ inline const TypeRec* call(const TuEnv& env, const IrOp* p, bool argument) {
    if (!op(p[0],IR_MOV_RR64,R11,RSP) || !op(p[1],IR_SUB_RI64,RSP,0,16) ||
        !op(p[2],IR_AND_RI64,RSP,0,uint64_t(-16)) || !op(p[3],IR_MOV_MR64,RSP,R11) ||
        !(argument ? op(p[4],IR_MOV_RM64,RDI,RBP,uint64_t(-24)) : op(p[4],IR_MOV_RI32,RAX)) ||
        !op(p[5],IR_CALL_SYM,0,REL_SYM,p[5].imm) || p[5].imm>=env.num_syms ||
        !op(p[6],IR_MOV_RM64,RSP,RSP)) return nullptr;
    const SymRec& s=env.syms[p[5].imm];
    if (s.kind!=SYM_FUNC || s.no_return || s.type_id>=env.num_types) return nullptr;
    const TypeRec& t=env.types[s.type_id];
    if (t.kind!=TY_FUNC || t.is_variadic || t.members_count!=unsigned(argument) ||
        (argument && t.members_start>=env.num_params)) return nullptr;
    return &t;
}

// A pointer typedef could conceal a volatile parameter. Require an explicit
// unqualified pointer declarator in both definitions, and no asm or noinline.
__device__ inline bool pointer_body(const TokenStreamSoA& ts, const TuDesc& tu, const FuncJob& f) {
    unsigned start=f.body_start;
    if (start<tu.tok_start+3 || f.body_end>=ts.total_tokens || f.body_end<=start+1 ||
        ts.d_kind[start-3]!=TK_STAR || ts.d_kind[start-2]!=TK_IDENT ||
        ts.d_kind[start-1]!=TK_RPAREN) return false;
    while (start>tu.tok_start && ts.d_kind[start-1]!=TK_SEMI && ts.d_kind[start-1]!=TK_RBRACE) --start;
    for (unsigned i=start; i<f.body_end; ++i) {
        unsigned k=ts.d_kind[i];
        if (k==TK_VOLATILE || k==TK_ASM ||
            (k==TK_IDENT && (ts.d_val[i]==decl_fnv1a_cstr("noinline") ||
                             ts.d_val[i]==decl_fnv1a_cstr("__noinline__")))) return false;
    }
    return true;
}

__device__ inline bool pointer(const TuEnv& env, unsigned id) {
    return id<env.num_types && env.types[id].kind==TY_PTR && !env.types[id].is_atomic &&
           !env.types[id].addr_space;
}

__device__ __noinline__ unsigned adjustment(const TuEnv& env, const TokenStreamSoA& ts,
                                           const TuDesc& tu, const FuncJob* jobs, const IrOp* ir,
                                           const IrFuncMeta* meta, unsigned j) {
    const FuncJob& wrapper=jobs[j];
    const TypeRec& ft=env.types[wrapper.type_id];
    const IrOp* p=ir+meta[j].ir_off;
    if (meta[j].ir_len!=24 || !frame(p,24,32) || !op(p[3],IR_NOP) ||
        !op(p[4],IR_MOV_MR64,RBP,RDI,uint64_t(-16)) || !op(p[5],IR_MOV_RM64,RAX,RBP,uint64_t(-16)) ||
        !op(p[6],IR_MOV_MR64,RBP,RAX,uint64_t(-24)) || !op(p[14],IR_MOV_MR64,RBP,RAX,uint64_t(-24)) ||
        ft.members_start>=env.num_params || !pointer_body(ts,tu,wrapper)) return 0;
    const TypeRec* inner=call(env,p+7,true);
    const TypeRec* outer=call(env,p+15,true);
    if (!inner || !outer || outer->base!=TID_VOID || !pointer(env,inner->base) ||
        !pointer(env,env.params[outer->members_start].type_id) ||
        !pointer(env,env.params[inner->members_start].type_id) ||
        !pointer(env,env.params[ft.members_start].type_id)) return 0;
    const SymRec& sym=env.syms[p[12].imm];
    if (sym.linkage!=LINK_STATIC || !sym.is_defined || sym.is_weak || sym.is_alias ||
        sym.prior_declaration || sym.asm_name_len) return 0;
    for (unsigned k=tu.func_start; k<tu.func_start+tu.func_count; ++k) {
        const FuncJob& f=jobs[k];
        if (f.sym_id!=p[12].imm) continue;
        if (!(f.func_flags&1u) || (f.func_flags&(16u|32u|64u|256u|512u|1024u)) ||
            f.error_code || f.type_id!=sym.type_id || (meta[k].ir_len!=11 && meta[k].ir_len!=16) ||
            !pointer_body(ts,tu,f) || ts.d_kind[f.body_start+1]!=TK_RETURN) return 0;
        // A field address can trigger the recorder's strong stack guard.
        // The only slot besides the guard must be the private parameter
        // spill. Its address never escapes, and inlining removes it entirely.
        const IrOp* h=ir+meta[k].ir_off;
        unsigned guard=(env.compile_flags>>16)&0x7ff8u;
        unsigned n=meta[k].ir_len;
        if (!frame(h,n,16) || !op(h[3],IR_A64_GUARD_SAVE,0,0,guard,guard) ||
            !op(h[4],IR_MOV_MR64,RBP,RDI,uint64_t(-16)) || !op(h[5],IR_MOV_RM64,RAX,RBP,uint64_t(-16)))
            return 0;
        // An offsetof expression can be recorded as a separate subtraction
        // from the incoming byte pointer. Consume its balanced spill too.
        uint64_t base=0;
        if (n==16) {
            if (!op(h[6],IR_PUSH,RAX) || !op(h[7],IR_MOV_RI64,RAX,0,h[7].imm) ||
                !op(h[8],IR_POP,RCX) || !op(h[9],IR_SUB_RR64,RCX,RAX) ||
                !op(h[10],IR_MOV_RR64,RAX,RCX)) return 0;
            base=h[7].imm;
        }
        const IrOp* tail=h+n-5;
        uint64_t member=tail[0].imm;
        if (!op(tail[0],IR_ADD_RI64,RAX,0,member) || member>INT32_MAX ||
            member<=base || member-base>4095 || !op(tail[1],IR_JMP,0,0,n-3) ||
            !op(tail[2],IR_A64_GUARD_CHECK,0,REL_SYM,tail[2].imm,guard) ||
            tail[2].imm>=env.num_syms) return 0;
        return unsigned(member-base);
    }
    return 0;
}

// A two-pointer wrapper can pass a private array and constants without
// reserving any argument slots. Prove each recorder operation, including
// the complete unsigned division and optional signed size adjustment.
__device__ __noinline__ bool array_call(const TuEnv& env, const TokenStreamSoA& ts,
                                       const TuDesc& tu, const FuncJob& f, IrOp* p, unsigned n) {
    if ((n!=32 && n!=39 && n!=45) || (env.compile_flags & CF_A64_TINY) ||
        !frame(p,n,64) || !op(p[3],IR_NOP) || !pointer_body(ts,tu,f)) return false;
    unsigned comma=f.body_start-3;
    while (comma>tu.tok_start && ts.d_kind[comma]!=TK_COMMA && ts.d_kind[comma]!=TK_LPAREN) --comma;
    if (comma<tu.tok_start+2 || ts.d_kind[comma]!=TK_COMMA || ts.d_kind[comma-2]!=TK_STAR ||
        ts.d_kind[comma-1]!=TK_IDENT) return false;
    const auto& ft=env.types[f.type_id];
    if (env.num_params<2 || ft.members_start>env.num_params-2 ||
        !pointer(env,env.params[ft.members_start].type_id) ||
        !pointer(env,env.params[ft.members_start+1].type_id)) return false;
    if (!op(p[4],IR_MOV_MR64,RBP,RDI,uint64_t(-16)) || !op(p[5],IR_MOV_MR64,RBP,RSI,uint64_t(-24)) ||
        !op(p[6],IR_MOV_RM64,RAX,RBP,uint64_t(-16)) || !op(p[7],IR_MOV_MR64,RBP,RAX,uint64_t(-32)) ||
        !op(p[8],IR_MOV_SYM_32S,RAX,REL_SYM,p[8].imm) || p[8].imm>=env.num_syms ||
        !op(p[9],IR_MOV_MR64,RBP,RAX,uint64_t(-40)) || !op(p[10],IR_MOV_RI64,RAX,0,p[10].imm))
        return false;
    const auto& array=env.syms[p[8].imm];
    if (array.kind!=SYM_VAR || !array.is_defined || !array.read_only || array.is_alias ||
        array.linkage!=LINK_STATIC || array.is_tls || array.is_weak || array.asm_name_len ||
        array.type_id>=env.num_types || env.types[array.type_id].kind!=TY_ARRAY) return false;
    uint64_t count=p[10].imm;
    if (n>=39) {
        if (!op(p[11],IR_PUSH,RAX) || !op(p[12],IR_MOV_RI64,RAX,0,p[12].imm) || !p[12].imm ||
            !op(p[13],IR_POP,RCX) || !op(p[14],IR_MOV_RR64,R10,RAX) || !op(p[15],IR_MOV_RR64,RAX,RCX) ||
            !op(p[16],IR_XOR_RR32,RDX,RDX) || !op(p[17],IR_DIV64,R10)) return false;
        count/=p[12].imm;
    }
    if (n==45) {
        if (!op(p[18],IR_PUSH,RAX) || !op(p[19],IR_MOV_RI64,RAX,0,p[19].imm) ||
            !op(p[20],IR_MOVSXD_RR,RAX,RAX) || !op(p[21],IR_POP,RCX) ||
            !op(p[22],IR_MOVSXD_RR,RAX,RAX) || !op(p[23],IR_ADD_RR64,RAX,RCX)) return false;
        count+=int32_t(p[19].imm);
    }
    const IrOp* q=p+n-21;
    uint64_t delta=q[3].imm, byte=q[5].imm;
    if (count>65535 || delta>4095 || byte>255 ||
        !op(q[0],IR_MOV_RR32,RAX,RAX) || !op(q[1],IR_MOV_MR64,RBP,RAX,uint64_t(-48)) ||
        !op(q[2],IR_MOV_RM64,RAX,RBP,uint64_t(-24)) || !op(q[3],IR_ADD_RI64,RAX,0,delta) ||
        !op(q[4],IR_MOV_MR64,RBP,RAX,uint64_t(-56)) || !op(q[5],IR_MOV_RI64,RAX,0,byte) ||
        !op(q[6],IR_MOVZX_RR8,RAX,RAX) || !op(q[7],IR_MOV_MR64,RBP,RAX,uint64_t(-64)) ||
        !op(q[8],IR_MOV_RR64,R11,RSP) || !op(q[9],IR_SUB_RI64,RSP,0,16) ||
        !op(q[10],IR_AND_RI64,RSP,0,uint64_t(-16)) || !op(q[11],IR_MOV_MR64,RSP,R11) ||
        !op(q[17],IR_CALL_SYM,0,REL_SYM,q[17].imm) || q[17].imm>=env.num_syms ||
        !op(q[18],IR_MOV_RM64,RSP,RSP)) return false;
    constexpr unsigned regs[]={RDI,RSI,RDX,RCX,R8};
    for (unsigned i=0;i<5;++i)
        if (!op(q[12+i],IR_MOV_RM64,regs[i],RBP,uint64_t(-32)-8*i)) return false;
    const auto& target=env.syms[q[17].imm];
    if (target.kind!=SYM_FUNC || target.no_return || target.type_id>=env.num_types) return false;
    const auto& callee=env.types[target.type_id];
    if (callee.kind!=TY_FUNC || callee.base!=TID_VOID || callee.is_variadic || callee.members_count!=5 ||
        env.num_params<5 || callee.members_start>env.num_params-5) return false;
    const auto* args=env.params+callee.members_start;
    if (!pointer(env,args[0].type_id) || !pointer(env,args[1].type_id) || args[2].type_id!=TID_U32 ||
        !pointer(env,args[3].type_id) || args[4].type_id!=TID_U8) return false;
    // Keep the symbolic address and call visible to the liveness pass.
    p[0]={IR_A64_CALL_SEQUENCE,1,uint8_t(byte),0,uint32_t(delta),count};
    p[1]=p[8];
    p[2]=q[17];
    return true;
}

// Store the pointer returned in x0 directly, forwarding it into an
// optional null test. The only call precedes the nonvolatile store.
// Keep the literal, callee and destination visible to liveness.
__device__ __noinline__ bool store_result(const TuEnv& env, const TokenStreamSoA& ts,
                                         const TuDesc& tu, const FuncJob& f, IrOp* p, unsigned n) {
    bool status=n==32;
    if ((env.compile_flags&CF_A64_TINY) || env.pch_src || !ts.d_off || !ts.d_kind ||
        !frame(p,n,32) || !op(p[3],IR_NOP) ||
        !op(p[4],IR_MOV_SYM_32S,RAX,REL_SYM,p[4].imm) || p[4].imm>=env.num_syms ||
        !op(p[5],IR_PUSH,RAX) || !op(p[6],IR_LEA_RIP_RELOC,RAX,REL_RODATA,p[6].imm) ||
        p[6].imm>=env.rodata_size || !op(p[7],IR_MOV_MR64,RBP,RAX,uint64_t(-16)) ||
        !op(p[8],IR_MOV_RI64,RAX) || !op(p[9],IR_MOV_MR64,RBP,RAX,uint64_t(-24)) ||
        !op(p[10],IR_MOV_RR64,R11,RSP) || !op(p[11],IR_SUB_RI64,RSP,0,16) ||
        !op(p[12],IR_AND_RI64,RSP,0,uint64_t(-16)) || !op(p[13],IR_MOV_MR64,RSP,R11) ||
        !op(p[14],IR_MOV_RM64,RDI,RBP,uint64_t(-16)) ||
        !op(p[15],IR_MOV_RM64,RSI,RBP,uint64_t(-24)) ||
        !op(p[16],IR_CALL_SYM,0,REL_SYM,p[16].imm) || p[16].imm>=env.num_syms ||
        !op(p[17],IR_MOV_RM64,RSP,RSP) || !op(p[18],IR_POP,RCX) ||
        !op(p[19],IR_MOV_MR64,RCX,RAX)) return false;
    if (status && (!op(p[20],IR_MOV_SYM_32S,RAX,REL_SYM,p[4].imm) ||
        !op(p[21],IR_MOV_RM64,RAX,RAX) || !op(p[22],IR_TEST_RR64,RAX,RAX) ||
        !op(p[23],IR_SETCC,CC_E,RAX) || !op(p[24],IR_TEST_RR64,RAX,RAX) ||
        !op(p[25],IR_JCC,CC_E,0,28) || !op(p[26],IR_MOV_RI64,RAX,0,p[26].imm) ||
        ~p[26].imm>65535 || !op(p[27],IR_JMP,0,0,30) ||
        !op(p[28],IR_MOV_RI64,RAX) || !op(p[29],IR_JMP,0,0,30))) return false;
    const auto& dest=env.syms[p[4].imm];
    if (dest.kind!=SYM_VAR || !dest.is_defined || dest.linkage!=LINK_GLOBAL ||
        dest.section!=SEC_BSS || dest.is_tls || dest.is_alias || dest.is_weak || dest.read_only ||
        dest.asm_name_len || dest.retain_object || dest.explicit_section ||
        !pointer(env,dest.type_id) || env.types[dest.type_id].size!=8 ||
        (dest.object_align ? dest.object_align : env.types[dest.type_id].align)<8) return false;
    const auto& callee=env.syms[p[16].imm];
    if (callee.kind!=SYM_FUNC || callee.no_return || callee.type_id>=env.num_types) return false;
    const auto& ft=env.types[callee.type_id];
    if (ft.kind!=TY_FUNC || ft.is_variadic || !pointer(env,ft.base) || ft.members_count!=2 ||
        env.num_params<2 || ft.members_start>env.num_params-2 ||
        !pointer(env,env.params[ft.members_start].type_id) ||
        !pointer(env,env.params[ft.members_start+1].type_id)) return false;
    // A typedef may conceal a volatile pointer. Require an explicit
    // unqualified pointer declaration and no volatile or asm in the body.
    unsigned lo=tu.tok_start, hi=f.body_start;
    if (hi>=f.body_end || f.body_end>=ts.total_tokens || (dest.name_off&0xc0000000u)) return false;
    while (lo<hi) {
        unsigned m=lo+(hi-lo)/2;
        if (ts.d_off[m]<dest.name_off) lo=m+1;
        else hi=m;
    }
    if (lo<=tu.tok_start || lo>=f.body_start || ts.d_off[lo]!=dest.name_off ||
        ts.d_kind[lo-1]!=TK_STAR || ts.d_kind[lo]!=TK_IDENT || ts.d_kind[lo+1]!=TK_SEMI) return false;
    // A cast through a volatile typedef also loses its qualifiers in
    // the recorder. Both the assignment and the test must be direct.
    const auto* k=ts.d_kind;
    if (f.body_end-f.body_start<8 || k[f.body_start+1]!=TK_IDENT ||
        k[f.body_start+2]!=TK_ASSIGN) return false;
    bool test=false;
    for (unsigned i=f.body_start+1; i<f.body_end; ++i) {
        if (k[i]==TK_VOLATILE || k[i]==TK_ASM) return false;
        if (k[i]!=TK_IF) continue;
        if (test || f.body_end-i<5 || k[i-1]!=TK_SEMI || k[i+1]!=TK_LPAREN ||
            k[i+2]!=TK_BANG || k[i+3]!=TK_IDENT || k[i+4]!=TK_RPAREN) return false;
        test=true;
    }
    if (test!=status) return false;
    p[0]={IR_A64_CALL_SEQUENCE,2,0,0,0,status ? p[26].imm : 0};
    p[1]=p[6];
    p[2]=p[16];
    p[3]=p[4];
    return true;
}

// Select a constant or zero after comparing the low word of a direct
// call. A local copy, when present, must be a plain nonvolatile integer.
__device__ __noinline__ bool select_result(const TuEnv& env, const TokenStreamSoA& ts,
                                          const TuDesc& tu, const FuncJob& f, IrOp* p, unsigned n) {
    if (env.pch_src || !ts.d_kind || f.body_end>=ts.total_tokens || f.body_start>=f.body_end ||
        !frame(p,n,16) || !op(p[3],IR_NOP)) return false;
    const auto* target=call(env,p+4,false);
    if (!target || (target->base!=TID_I32 && target->base!=TID_U32)) return false;
    bool sign=target->base==TID_I32;
    if (!op(p[11],sign ? IR_MOVSXD_RR : IR_MOV_RR32,RAX,RAX)) return false;
    const auto* q=p+n-10;
    unsigned key=0, cc=0;
    bool local=op(p[12],IR_MOV_MR32,RBP,RAX,uint64_t(-16));
    if (local && !op(p[13],sign ? IR_MOVSXD_RM : IR_MOV_RM32,RAX,RBP,uint64_t(-16)))
        return false;
    if (local && n==22) {
        // Comparing a reloaded local with zero can bypass SETcc. The
        // false edge in that form carries the inverse condition.
        if (!op(q[2],IR_TEST_RR64,RAX,RAX) || (q[3].r1!=CC_E && q[3].r1!=CC_NE) ||
            !op(q[3],IR_JCC,q[3].r1,0,n-4)) return false;
        cc=q[3].r1==CC_NE ? CC_E : CC_NE;
    } else {
        key=unsigned(q[0].imm);
        cc=q[1].r1;
        if (local!=(n==24) || !op(q[0],IR_CMP_RI32,RAX,0,q[0].imm) ||
            (cc!=CC_E && cc!=CC_NE) || !op(q[1],IR_SETCC,cc,RAX) ||
            !op(q[2],IR_TEST_RR64,RAX,RAX) || !op(q[3],IR_JCC,CC_E,0,n-4)) return false;
    }
    if (!op(q[4],IR_MOV_RI64,RAX,0,q[4].imm) ||
        !q[4].imm || (q[4].imm>65535 && ~q[4].imm>65535) ||
        !op(q[5],IR_JMP,0,0,n-2) || !op(q[6],IR_MOV_RI64,RAX) ||
        !op(q[7],IR_JMP,0,0,n-2)) return false;
    const auto* k=ts.d_kind;
    unsigned i=f.body_start+1;
    if (local) {
        if (i==f.body_end) return false;
        if (k[i]==TK_IDENT) {
            if (!a64_forward::plain_alias(env,ts,tu.tok_start,i,8)) return false;
            ++i;
        } else {
            unsigned start=i;
            while (i<f.body_end && a64_forward::integer_spec(k[i])) ++i;
            if (i==start) return false;
        }
        if (f.body_end-i<6 || k[i]!=TK_IDENT || k[i+1]!=TK_ASSIGN || k[i+2]!=TK_IDENT ||
            k[i+3]!=TK_LPAREN || k[i+4]!=TK_RPAREN || k[i+5]!=TK_SEMI) return false;
        i+=6;
    }
    if (i==f.body_end || k[i]!=TK_IF) return false;
    for (; i<f.body_end; ++i) if (k[i]==TK_VOLATILE || k[i]==TK_ASM) return false;
    p[0]={IR_A64_CALL_SEQUENCE,3,uint8_t(cc),0,key,q[4].imm};
    p[1]=p[9];
    return true;
}

// Use a single MOVZ, MOVN or ORR where possible. Otherwise the upper
// halfword follows the low one with MOVK.
__device__ inline void word_constant(A64Emitter& a, unsigned x) {
    if (x<=65535) a.emit(0x52800008 | x<<5);
    else if (!(x&65535)) a.emit(0x52a00008 | (x>>16)<<5);
    else if (~x<=65535) a.emit(0x12800008 | (~x)<<5);
    else if (!(~x&65535)) a.emit(0x12a00008 | (~x>>16)<<5);
    else if (unsigned bits=a64_logical::encode(x,false,1,31,8)) a.emit(bits);
    else {
        a.emit(0x52800008 | (x&65535)<<5);
        a.emit(0x72a00008 | (x>>16)<<5);
    }
}

__device__ inline void emit_select(A64Emitter& a, const IrOp& op) {
    unsigned key=op.aux, result=unsigned(op.imm);
    bool negative=int32_t(key)<0, equal=op.r2==CC_E;
    unsigned magnitude=negative ? 0u-key : key;
    unsigned shift=magnitude>4095 ? 12 : 0;
    bool mask=result==1 || result==UINT32_MAX;
    if (!(magnitude&((1u<<shift)-1)) && (magnitude>>shift)<=4095) {
        if (!mask) word_constant(a,result);
        a.emit((negative ? 0x3100001f : 0x7100001f) |
               (shift ? 1u<<22 : 0) | (magnitude>>shift)<<10); // cmn/cmp w0,#imm
    } else {
        word_constant(a,key);
        a.emit(0x6b08001f); // cmp w0,w8
        if (!mask) word_constant(a,result);
    }
    if (mask) a.emit((result==1 ? 0x1a9f07e0 : 0x5a9f03e0) | unsigned(equal)<<12); // cset/csetm
    else a.emit(equal ? 0x1a9f0100 : 0x1a8803e0); // csel w0,w8,wzr,eq or swapped operands
}

// Preserve the original argument in x19 while testing a shifted copy.
// The second call must run only when the first returns false. Both
// destinations remain ordinary IR calls so reachability sees both.
__device__ __noinline__ bool guarded_call(const TuEnv& env, const TokenStreamSoA& ts,
                                          const TuDesc& tu, const FuncJob& f, IrOp* p) {
    const TypeRec& ft=env.types[f.type_id];
    if (!ts.d_kind || env.pch_src || ft.members_start>=env.num_params ||
        env.params[ft.members_start].type_id!=TID_U64 ||
        !frame(p,40,32) || !op(p[3],IR_NOP) ||
        !op(p[4],IR_MOV_MR64,RBP,RDI,uint64_t(-16)) ||
        !op(p[5],IR_MOV_RM64,RAX,RBP,uint64_t(-16)) ||
        !op(p[6],IR_SHL_I64,RAX,p[6].r2) || !p[6].r2 || p[6].r2>=64 ||
        !op(p[7],IR_MOV_MR64,RBP,RAX,uint64_t(-24)) ||
        !op(p[15],IR_MOVZX_RR8,RAX,RAX) || !op(p[16],IR_TEST_RR64,RAX,RAX) ||
        !op(p[17],IR_JCC,CC_E,0,20) || !op(p[18],IR_MOV_RI64,RAX) ||
        !op(p[19],IR_JMP,0,0,38) || !op(p[20],IR_MOV_RM64,RAX,RBP,uint64_t(-16)) ||
        !op(p[21],IR_MOV_MR64,RBP,RAX,uint64_t(-24)) ||
        !op(p[29],IR_MOVSXD_RR,RAX,RAX) || !op(p[30],IR_TEST_RR64,RAX,RAX) ||
        !op(p[31],IR_SETCC,CC_E,RAX) || !op(p[32],IR_TEST_RR64,RAX,RAX) ||
        !op(p[33],IR_JCC,CC_E,0,36) || !op(p[34],IR_MOV_RI64,RAX,0,1) ||
        !op(p[35],IR_JMP,0,0,38) || !op(p[36],IR_MOV_RI64,RAX) ||
        !op(p[37],IR_JMP,0,0,38)) return false;
    const TypeRec* first=call(env,p+8,true);
    const TypeRec* second=call(env,p+22,true);
    if (!first || !second || first->base!=TID_BOOL || second->base!=TID_I32 ||
        env.params[first->members_start].type_id!=TID_U64 ||
        env.params[second->members_start].type_id!=TID_U64) return false;
    // A volatile or atomic spill cannot be replaced by a saved register.
    // Require a plain integer parameter, with no typedef or qualifiers.
    const auto* k=ts.d_kind;
    unsigned i=f.body_start;
    if (i<tu.tok_start+4 || i>=f.body_end || f.body_end>=ts.total_tokens ||
        k[i-1]!=TK_RPAREN || k[i-2]!=TK_IDENT || !a64_forward::integer_spec(k[i-3])) return false;
    i-=3;
    while (i>tu.tok_start && a64_forward::integer_spec(k[i-1])) --i;
    if (i<=tu.tok_start || k[i-1]!=TK_LPAREN) return false;
    for (i=f.body_start+1; i<f.body_end; ++i)
        if (k[i]==TK_VOLATILE || k[i]==TK_ASM) return false;
    p[0]={IR_A64_CALL_SEQUENCE,4,p[6].r2,0,0,0};
    p[1]=p[13];
    p[2]=p[27];
    return true;
}

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 const FuncJob* jobs, IrOp* ir, IrFuncMeta* meta, unsigned j) {
    const FuncJob& f=jobs[j];
    if (f.type_id>=env.num_types) return false;
    const TypeRec& ft=env.types[f.type_id];
    unsigned n=meta[j].ir_len;
    if (f.error_code || (f.func_flags&(1u|16u|64u|256u|512u|1024u)) || n<13 || n>62 ||
        ft.kind!=TY_FUNC || ft.is_variadic || ft.members_count>2) return false;
    IrOp* p=ir+meta[j].ir_off;
    if (n==40 && ft.members_count==1 && ft.base==TID_I32 && guarded_call(env,ts,tu,f,p)) {
        meta[j].ir_len=3;
        return true;
    }
    if (!ft.members_count && ft.base==TID_I32 && (n==22 || n==24) &&
        select_result(env,ts,tu,f,p,n)) {
        meta[j].ir_len=2;
        return true;
    }
    if (!ft.members_count && ((ft.base==TID_I32 && n==32) || (ft.base==TID_VOID && n==22)) &&
        store_result(env,ts,tu,f,p,n)) {
        meta[j].ir_len=4;
        return true;
    }
    if (ft.base!=TID_VOID) return false;
    if (ft.members_count==2) {
        if (!array_call(env,ts,tu,f,p,n)) return false;
        meta[j].ir_len=3;
        return true;
    }
    unsigned count=(n-6)/7, offset=0;
    if (ft.members_count) {
        offset=adjustment(env,ts,tu,jobs,ir,meta,j);
        if (!offset) return false;
        count=1;
        p[1]=p[20];
    } else {
        if (n!=6+7*count || !frame(p,n,16) || !op(p[3],IR_NOP)) return false;
        for (unsigned i=0; i<count; ++i) {
            const auto* to=call(env,p+4+7*i,false);
            if (!to || to->base!=TID_VOID) return false;
        }
        for (unsigned i=0; i<count; ++i) p[1+i]=p[9+7*i];
    }
    // Preserve normal IR_CALL_SYM records for liveness and relocation.
    p[0]={IR_A64_CALL_SEQUENCE,0,0,0,offset,0};
    meta[j].ir_len=count+1;
    return true;
}

__device__ inline void emit(A64Emitter& a, const IrOp* ops, unsigned n) {
    if (ops[0].r1==5) return a64_vararg_forward::emit(a,ops,n);
    if (ops[0].r1==4) {
        unsigned shift=ops[0].r2;
        a.emit(0xa9be7bfd); // stp x29,x30,[sp,#-32]!
        a.emit(0xf9000bf3); // str x19,[sp,#16]
        a.emit(0xaa0003f3); // mov x19,x0
        a.emit(0xd3400000 | (64-shift)<<16 | (63-shift)<<10); // lsl x0,x0,#shift
        a.emit(0x910003fd); // mov x29,sp
        a.reloc(ops[1],283); a.emit(0x94000000);
        a.emit(0x36000060); // tbz w0,#0,second
        a.emit(0x2a1f03e0); // mov w0,wzr
        a.emit(0x14000005); // b restore
        a.emit(0xaa1303e0); // second: mov x0,x19
        a.reloc(ops[2],283); a.emit(0x94000000);
        a.emit(0x7100001f); // cmp w0,#0
        a.emit(0x1a9f17e0); // cset w0,eq
        a.emit(0xf9400bf3); // restore: ldr x19,[sp,#16]
        a.emit(0xa8c27bfd); // ldp x29,x30,[sp],#32
        if (a.sign_return) a.emit(0xd50323bf);
        a.emit(0xd65f03c0);
        return;
    }
    a.emit(0xa9bf7bfd); // stp x29,x30,[sp,#-16]!
    unsigned first=1, end=n;
    if (ops[0].r1==2) {
        a.reloc(ops[1],275); a.emit(0x90000000); // adrp x0, literal
        a.reloc(ops[1],277); a.emit(0x91000000); // add x0,x0,:lo12:literal
        a.emit(0xaa1f03e1); // mov x1,xzr
        first=2;
        end=3;
    } else if (ops[0].r1==1) {
        if (a.rel) atomicOr((uint32_t*)&a.env->syms[ops[1].imm].is_referenced,REF_ADDRESS_ARG);
        a.reloc(ops[1],275); a.emit(0x90000008); // adrp x8, array
        a.reloc(ops[1],277); a.emit(0x91000108); // add x8, x8, :lo12:array
        a.addr(3,1,ops[0].aux);
        a.emit(0xaa0803e1); // mov x1,x8
        a.emit(0x52800002 | (unsigned(ops[0].imm)<<5)); // movz w2, count
        a.emit(0x52800004 | (unsigned(ops[0].r2)<<5));  // movz w4, byte
        first=2;
    } else if (!ops[0].r1 && ops[0].aux) a.addr(0,0,ops[0].aux);
    a.emit(0x910003fd); // mov x29,sp
    for (unsigned i=first; i<end; ++i) {
        a.reloc(ops[i],283);
        a.emit(0x94000000); // bl
    }
    if (ops[0].r1==3) emit_select(a,ops[0]);
    else if (ops[0].r1==2 && !ops[0].imm) {
        a.reloc(ops[3],275); a.emit(0x90000008); // adrp x8, destination
        a.reloc(ops[3],286); a.emit(0xf9000100); // str x0,[x8,:lo12:destination]
    } else if (ops[0].r1==2) {
        a.emit(0x12800009 | (unsigned(~ops[0].imm)<<5)); // movn w9,#~error
        a.emit(0xf100001f); // cmp x0,#0
        a.emit(0xaa0003e8); // mov x8,x0
        a.emit(0x1a9f0120); // csel w0,w9,wzr,eq
        a.reloc(ops[3],275); a.emit(0x90000009); // adrp x9, destination
        a.reloc(ops[3],286); a.emit(0xf9000128); // str x8,[x9,:lo12:destination]
    }
    a.emit(0xa8c17bfd); // ldp x29,x30,[sp],#16
    if (a.sign_return) a.emit(0xd50323bf);
    a.emit(0xd65f03c0);
}
} // namespace a64_call_sequence
