#pragma once

// AAPCS64 direct void calls need only a frame record if no locals survive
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

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 const FuncJob* jobs, IrOp* ir, IrFuncMeta* meta, unsigned j) {
    const FuncJob& f=jobs[j];
    if (f.type_id>=env.num_types) return false;
    const TypeRec& ft=env.types[f.type_id];
    unsigned n=meta[j].ir_len;
    if (f.error_code || (f.func_flags&(1u|16u|64u|256u|512u|1024u)) || n<13 || n>62 ||
        ft.kind!=TY_FUNC || ft.base!=TID_VOID || ft.is_variadic || ft.members_count>1) return false;
    IrOp* p=ir+meta[j].ir_off;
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
    a.emit(0xa9bf7bfd); // stp x29,x30,[sp,#-16]!
    if (ops[0].aux) a.addr(0,0,ops[0].aux);
    a.emit(0x910003fd); // mov x29,sp
    for (unsigned i=1; i<n; ++i) {
        a.reloc(ops[i],283);
        a.emit(0x94000000); // bl
    }
    a.emit(0xa8c17bfd); // ldp x29,x30,[sp],#16
    if (a.sign_return) a.emit(0xd50323bf);
    a.emit(0xd65f03c0);
}
} // namespace a64_call_sequence
