#pragma once

namespace a64_rust {
// Rust 1.100 v0 paths for <str as Display>::fmt and panic_fmt. Rebuild
// the selected core crate's base-62 identifier without a host symbol table.
__device__ inline int core_function(TuEnv& env, const char* src, uint64_t id, bool panic) {
    char name[64], digits[11];
    unsigned n=0, len=0;
    do {
        unsigned d=id%62;
        digits[n++]=char(d<10 ? '0'+d : d<36 ? 'a'+d-10 : 'A'+d-36);
        id/=62;
    } while (id);
    auto append=[&](const char* p) { while (*p) name[len++]=*p++; };
    append(panic ? "_RNvNtCs" : "_RNvXsi_NtCs");
    while (n) name[len++]=digits[--n];
    append(panic ? "_4core9panicking9panic_fmt" : "_4core3fmteNtB5_7Display3fmt");
    name[len]=0;
    SymRec sym{};
    sym.name_hash=fnv1a_hash(name,len);
    sym.name_len=len;
    // Never allow a source export to substitute for a core function.
    if (tu_find_sym_ro(env,src,env.sym_hash,sym.name_hash,name,len)>=0 ||
        env.num_syms>=env.max_syms || env.num_types>=env.max_types ||
        env.max_params<3 || env.num_params>env.max_params-3) return -1;
    unsigned off=tu_alloc_synth(env,len+1);
    if (off==UINT32_MAX) return -1;
    memcpy(env.synth_names+off,name,len+1);
    sym.name_off=off|0x80000000u;
    sym.kind=SYM_FUNC;
    sym.linkage=LINK_EXTERN;
    sym.section=SEC_UNDEF;
    sym.no_return=panic;
    TypeRec ft{};
    ft.kind=TY_FUNC;
    ft.is_complete=1;
    ft.size=ft.align=8;
    ft.base=panic ? TID_VOID : TID_U8;
    // This phase has one declaration thread per TU. Both core entries
    // take three machine words. Display takes (&str, &mut Formatter),
    // panic_fmt takes (template, args, &Location).
    ft.members_start=env.num_params;
    ft.members_count=3;
    for (unsigned i=0; i<3; ++i)
        env.params[env.num_params++]={0,0,0,!panic && i==1 ? TID_U64 : TID_VOIDPTR};
    sym.type_id=tu_alloc_type(env,ft);
    return tu_add_sym(env,env.sym_hash,sym);
}

// Resolve once per TU, before parallel body compilation. Replace the crate
// ID on each checked intrinsic with its two direct call targets.
struct Bindings {
    uint64_t core, targets;

    __device__ bool bind(const TokenStreamSoA& ts, TuEnv& env, FuncJob& job) {
        unsigned at=job.body_start+1;
        if (at+1!=job.body_end || ts.d_kind[at]!=TK_RUST_PANIC_STR || !ts.d_val[at] ||
            (env.compile_flags & CF_A64_UNWIND)) return false;
        if (!core) {
            core=ts.d_val[at];
            int display=core_function(env,ts.d_src,core,false);
            if (display<0) return false;
            int panic=core_function(env,ts.d_src,core,true);
            if (panic<0) return false;
            targets=(uint64_t(panic)<<32)|unsigned(display);
        }
        if (core!=ts.d_val[at]) return false;
        ts.d_val[at]=targets;
        env.syms[job.sym_id].no_return=1;
        job.func_flags|=FJ_RUST_PANIC;
        return true;
    }
};

__device__ inline bool valid(const TokenStreamSoA& ts, const TuEnv& env, const FuncJob& job,
                             const IrOp* ops, unsigned n) {
    if (n!=3 || ops[0].op!=IR_A64_RUST_PANIC_STR || !env.syms[job.sym_id].no_return ||
        job.body_end>=ts.total_tokens || job.body_start+2!=job.body_end ||
        ts.d_kind[job.body_start+1]!=TK_RUST_PANIC_STR) return false;
    // The warp declaration pass can defer the signature until after
    // binding. Check the resolved ABI here, before emitting either call.
    if (job.type_id>=env.num_types || env.syms[job.sym_id].type_id!=job.type_id) return false;
    const TypeRec& ft=env.types[job.type_id];
    if (ft.kind!=TY_FUNC || ft.base!=TID_VOID || ft.is_variadic || ft.members_count!=3 ||
        env.num_params<3 || ft.members_start>env.num_params-3) return false;
    const FuncParamRec* args=env.params+ft.members_start;
    auto ptr=[&](unsigned i,unsigned base) {
        unsigned tid=args[i].type_id;
        return tid<env.num_types && env.types[tid].kind==TY_PTR &&
               env.types[tid].size==8 && env.types[tid].base==base;
    };
    if (!ptr(0,TID_U8) || args[1].type_id!=TID_U64 || !ptr(2,TID_U32)) return false;
    uint64_t targets=ts.d_val[job.body_start+1];
    for (unsigned i=0; i<2; ++i) {
        const IrOp& op=ops[i+1];
        if (op.op!=IR_CALL_SYM || op.r2!=REL_SYM || op.aux ||
            op.imm!=uint32_t(targets>>(32*i)) || op.imm>=env.num_syms) return false;
        const SymRec& sym=env.syms[op.imm];
        if (sym.kind!=SYM_FUNC || sym.is_defined || sym.linkage!=LINK_EXTERN ||
            sym.no_return!=i) return false;
    }
    return true;
}

// The soft-float subset emits only integer loads/stores, integer data
// processing and branch/system instructions. Check final words, including
// optimized leaves and hand-emitted sequences that bypass ordinary IR checks.
// A64 bits 28:25 distinguish these groups from SIMD/FP, SVE and reserved ones.
__device__ inline bool integer_code(const A64Emitter& a) {
    for (unsigned i=0; i<a.pos; ++i) {
        unsigned group=(a.code[i]>>25)&15;
        if (group!=4 && group!=5 && (group<8 || group>13)) return false;
    }
    return true;
}

// The callback is an independently called leaf. It must authenticate its
// own saved LR before tail-branching to Display, using its incoming SP.
__device__ inline void emit_formatter(A64Emitter& a, const IrOp& display, bool frame, bool pac) {
    if (frame) {
        if (pac) a.emit(0xd503233f); // paciasp
        a.emit(0xa9bf7bfd); // stp x29,x30,[sp,#-16]!
        a.emit(0xa9402408); // ldp x8,x9,[x0] (&&str -> &str)
        a.addr(29,31,0);
        a.emit(0xaa0103e2); // mov x2,x1 (&mut Formatter)
        a.emit(0xaa0803e0); // mov x0,x8
        a.emit(0xaa0903e1); // mov x1,x9
        a.emit(0xa8c17bfd); // ldp x29,x30,[sp],#16
        if (pac) a.emit(0xd50323bf); // autiasp
    } else {
        a.emit(0xd503245f); // bti c
        a.emit(0xaa0103e2); // mov x2,x1 (&mut Formatter)
        a.emit(0xa9400400); // ldp x0,x1,[x0]
    }
    a.reloc(display,282);
    a.emit(0x14000000); // b <str as Display>::fmt
}

// A single default Display placeholder, Rust 1.100 AArch64, panic=abort.
// Both the template and the erased argument live through the diverging call.
// x2 already holds &Location. Only the separate formatter entry changes it.
__device__ inline void emit(A64Emitter& a, const IrOp* ops, bool frame) {
    unsigned skip=a.pos;
    a.emit(0);
    unsigned formatter=a.pos;
    emit_formatter(a,ops[1],frame,a.sign_return);
    if (a.code) a.code[skip]=0x14000000 | (a.pos-skip);
    a.emit(0xa9bc7bfd); // stp x29,x30,[sp,#-64]!
    a.addr(29,31,0);
    a.emit(0xa90107e0); // stp x0,x1,[sp,#16]  (&str)
    a.addr(9,31,16);
    a.emit(0x1000000a | (((formatter-a.pos)&0x7ffffu)<<5)); // adr x10,formatter
    a.emit(0xa9022be9); // stp x9,x10,[sp,#32]  (value, formatter)
    a.imm(9,0xc0);
    a.emit(0x790063e9); // strh w9,[sp,#48]  (default placeholder, end)
    a.addr(0,31,48);
    a.addr(1,31,32);
    a.reloc(ops[2],283);
    a.emit(0x94000000); // bl core::panicking::panic_fmt, no normal successor
}
} // namespace a64_rust
