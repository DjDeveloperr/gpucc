#pragma once

namespace a64_rust {
// Rust's STT_FILE identifies the codegen unit independently of the
// source directory. Only the single-unit library mode is supported.
__device__ inline bool codegen_unit(TuEnv& env, const RustCrate& crate) {
    unsigned n=0;
    while (n<sizeof(crate.name) && crate.name[n]) ++n;
    if (!n || n==sizeof(crate.name) || !env.synth_names || crate.id<=2) return false;
    unsigned off=tu_alloc_synth(env,n+1+16+7);
    if (off==UINT32_MAX) return false;
    char* file=env.synth_names+off;
    memcpy(file,crate.name,n);
    file[n++]='.';
    for (unsigned i=16; i; --i)
        file[n++]="0123456789abcdef"[(crate.id>>(4*(i-1)))&15];
    memcpy(file+n,"-cgu.0",7);
    env.rust_cgu=off+1;
    return true;
}

__device__ inline void base62(char* name, unsigned& len, uint64_t id) {
    char digits[11];
    unsigned n=0;
    do {
        unsigned d=id%62;
        digits[n++]=char(d<10 ? '0'+d : d<36 ? 'a'+d-10 : 'A'+d-36);
        id/=62;
    } while (id);
    while (n) name[len++]=digits[--n];
}

// Rust 1.100 v0 paths for <str as Display>::fmt and panic_fmt. Rebuild
// the selected core crate's base-62 identifier without a host symbol table.
__device__ inline int core_function(TuEnv& env, const char* src, uint64_t id, bool panic,
                                    const RustCrate* instantiation=nullptr) {
    char name[160];
    unsigned len=0;
    auto append=[&](const char* p) { while (*p) name[len++]=*p++; };
    append(instantiation ? "_RNvXs1i_NtCs" : panic ? "_RNvNtCs" : "_RNvXsi_NtCs");
    base62(name,len,id);
    if (instantiation) {
        // <&str as Display>::fmt is monomorphized in the using crate.
        // v0 separates a leading underscore from its decimal byte count.
        const char* crate=instantiation->name;
        unsigned n=0;
        while (n<sizeof(instantiation->name) && crate[n]) ++n;
        if (!n || n==sizeof(instantiation->name) || instantiation->id<=2 || panic) return -1;
        append("_4core3fmtReNtB6_7Display3fmtCs");
        base62(name,len,instantiation->id-2);
        name[len++]='_';
        if (n>=10) name[len++]=char('0'+n/10);
        name[len++]=char('0'+n%10);
        if (*crate=='_') name[len++]='_';
        append(crate);
    } else append(panic ? "_4core9panicking9panic_fmt" : "_4core3fmteNtB5_7Display3fmt");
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
    sym.linkage=instantiation ? LINK_STATIC : LINK_EXTERN;
    sym.section=instantiation ? SEC_TEXT : SEC_UNDEF;
    sym.is_defined=instantiation!=nullptr;
    sym.no_return=panic;
    TypeRec ft{};
    ft.kind=TY_FUNC;
    ft.is_complete=1;
    ft.size=ft.align=8;
    ft.base=panic ? TID_VOID : TID_U8;
    // Both external entries take three machine words. The local shim
    // takes two thin pointers (&&str, &mut Formatter).
    ft.members_start=env.num_params;
    ft.members_count=instantiation ? 2 : 3;
    for (unsigned i=0; i<ft.members_count; ++i)
        env.params[env.num_params++]={0,0,0,!panic && !instantiation && i==1 ? TID_U64 : TID_VOIDPTR};
    sym.type_id=tu_alloc_type(env,ft);
    return tu_add_sym(env,env.sym_hash,sym);
}

// Resolve once per TU, before parallel body compilation. Replace the crate
// ID on each checked intrinsic with its two direct call targets.
struct Bindings {
    uint64_t core, targets;

    __device__ bool bind(const TokenStreamSoA& ts, TuEnv& env, FuncJob& job, const RustCrate& crate) {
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
            if (crate.name[0]) {
                int shim=core_function(env,ts.d_src,core,false,&crate);
                if (shim<0 || !env.rodata) return false;
                env.rust_formatter=unsigned(shim)+1;
                env.rust_display=unsigned(display);
                env.rust_template=tu_alloc_rodata(env,2,1);
                if (env.storage_exhausted) return false;
                env.rodata[env.rust_template]=0xc0; // one default placeholder
                env.rodata[env.rust_template+1]=0; // end of template
            }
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
    if (a.env->rust_formatter) {
        // Two aligned slots hold the string pair and erased argument.
        // Keep the frame record above both so that x29 points at saved FP.
        a.addr(31,31,-48);
        a.emit(0xa90007e0); // stp x0,x1,[sp]
        a.addr(8,31,0);
        auto address=[&](unsigned reg, uint8_t kind, unsigned target) {
            IrOp ref{};
            ref.r2=kind;
            ref.imm=target;
            a.reloc(ref,275); // ADR_PREL_PG_HI21
            a.emit(0x90000000 | reg);
            a.reloc(ref,277); // ADD_ABS_LO12_NC
            a.addr(reg,reg,0);
        };
        address(9,REL_SYM,a.env->rust_formatter-1);
        address(0,REL_RODATA,a.env->rust_template);
        a.addr(1,31,16);
        a.emit(0xa9027bfd); // stp x29,x30,[sp,#32]
        a.addr(29,31,32);
        a.emit(0xa90127e8); // stp x8,x9,[sp,#16]
        a.reloc(ops[2],283);
        a.emit(0x94000000);
        return;
    }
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

// One shared shim per Rust TU. Append after body lowering and before
// section assignment so normal symbol, relocation and code layout apply.
static __global__ void k_formatter(TuEnv* envs, TuDesc* tus, FuncJob* jobs, unsigned count,
        uint8_t* code, unsigned code_cap, RelocRec* rel, unsigned rel_cap, unsigned* bumps, bool frame) {
    const TuEnv& env=envs[0];
    bumps[40]=0;
    if (!env.rust_formatter) return;
    bumps[40]=UINT32_MAX;
    unsigned sym=env.rust_formatter-1;
    if (!count || tus[0].func_start || tus[0].func_count!=count || sym>=env.num_syms ||
        env.rust_display>=env.num_syms || env.syms[sym].linkage!=LINK_STATIC ||
        env.syms[env.rust_display].linkage!=LINK_EXTERN || (env.compile_flags&CF_A64_UNWIND)) return;
    IrOp display{};
    display.r2=REL_SYM;
    display.imm=env.rust_display;
    bool pac=env.compile_flags&CF_A64_PAC_RET;
    A64Emitter a{};
    emit_formatter(a,display,frame,pac);
    unsigned bytes=4*a.pos, co=bumps[2], ro=bumps[3];
    if (bytes>code_cap || co>code_cap-bytes || ro>=rel_cap) return;
    a={};
    a.code=(uint32_t*)(code+co);
    a.rel=rel+ro;
    emit_formatter(a,display,frame,pac);
    if (a.nr!=1 || a.pos*4!=bytes || !integer_code(a)) return;
    FuncJob& job=jobs[count];
    job={};
    job.sym_id=sym;
    job.type_id=env.syms[sym].type_id;
    job.code_off=co;
    job.code_len=bytes;
    job.reloc_off=ro;
    job.reloc_count=1;
    bumps[2]=co+bytes;
    bumps[3]=ro+1;
    ++tus[0].func_count;
    bumps[40]=1;
}
} // namespace a64_rust
