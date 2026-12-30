#pragma once

// Fold identical local function bodies after successful lowering but before
// ELF layout. Each symbol retains a distinct address and an independent FDE.
// Restrict the pass to ordinary code with direct calls and local data addresses.
namespace a64_icf {
constexpr unsigned slots=4096, max_functions=2048;
constexpr uint64_t required=CF_A64_GNU | CF_FUNC_SECTIONS | CF_A64_OPT3;
constexpr uint64_t excluded=CF_A64_COFF | CF_A64_NO_TAIL | CF_A64_NO_ICF | CF_A64_DWARF4 |
                            CF_A64_PATCH_4_2 | CF_A64_PAC_RET | CF_STACK_STRONG |
                            CF_KERNEL_MODEL;
__host__ __device__ inline bool enabled(uint64_t flags) {
    return (flags&required)==required && !(flags&excluded);
}

__device__ inline bool candidate(const TuEnv& env, const TuDesc& tu, const TokenStreamSoA& ts,
                                 const FuncJob& job, const IrFuncMeta& fm,
                                 const IrOp* ir, const uint32_t* words, const RelocRec* relocs) {
    if (job.error_code || (job.func_flags&(16u|32u|64u|256u|512u|1024u)) ||
        job.jump_head || job.bug_head || job.sym_id>=env.num_syms || job.type_id>=env.num_types ||
        job.code_len<=4 || job.code_len>65536 || ((job.code_off|job.code_len)&3) ||
        !job.reloc_count || job.reloc_count>job.code_len/4 || !fm.ir_len || fm.ir_len>32768)
        return false;
    const auto& sym=env.syms[job.sym_id];
    const auto& ft=env.types[job.type_id];
    if (sym.kind!=SYM_FUNC || sym.linkage!=LINK_STATIC || sym.section!=SEC_TEXT ||
        !sym.is_defined || sym.is_weak || sym.is_alias || sym.asm_name_len ||
        sym.is_inline_asm || sym.explicit_section || sym.prior_declaration ||
        ft.kind!=TY_FUNC || ft.is_variadic || ft.members_start>env.num_params ||
        ft.members_count>env.num_params-ft.members_start) return false;
    if (job.body_start<tu.tok_start || job.body_start>=job.body_end ||
        job.body_end>=ts.total_tokens) return false;
    // Exclude attributes such as noipa and no_icf, and assembly which
    // could observe its own PC even when all its encoded words match.
    for (unsigned i=job.body_start;i>tu.tok_start;) {
        unsigned k=ts.d_kind[--i];
        if (k==TK_SEMI || k==TK_RBRACE) break;
        if (k==TK_ATTRIBUTE || k==TK_ASM) return false;
    }
    for (unsigned i=0;i<fm.ir_len;++i) {
        unsigned k=ir[fm.ir_off+i].op;
        if (k==IR_ASM_BARRIER || k==IR_INLINE_ASM || k==IR_RAW_BYTES || k==IR_A64_SYSTEM ||
            k==IR_A64_JUMP_LABEL || k==IR_A64_ALTERNATIVE || k==IR_A64_GUARD_CHECK || k==IR_A64_GUARD_SAVE) return false;
    }
    bool has_call=false;
    for (unsigned i=0;i<job.reloc_count;++i) {
        const auto& r=relocs[job.reloc_off+i];
        if (r.target_kind!=REL_SYM || r.target_id>=env.num_syms ||
            r.target_id==job.sym_id || r.addend || r.src_sec || (r.offset&3) ||
            r.offset>=job.code_len) return false;
        unsigned type=(unsigned(r.type_hi)<<8)|r.type;
        if (type==283) { has_call=true; continue; }
        // Accept only a complete ADRP + ADD materializing the address of
        // one specific static object, never a GOT, TLS or literal reference.
        if (type!=275 || i+1==job.reloc_count || job.code_len-r.offset<8) return false;
        const auto& obj=env.syms[r.target_id];
        if (obj.kind!=SYM_VAR || obj.linkage!=LINK_STATIC || obj.section!=SEC_DATA ||
            !obj.is_defined || obj.is_tls || obj.is_alias || obj.is_weak || obj.explicit_section)
            return false;
        const auto& lo=relocs[job.reloc_off+(++i)];
        if (lo.target_kind!=REL_SYM || lo.target_id!=r.target_id || lo.addend || lo.src_sec ||
            lo.offset!=r.offset+4 || ((unsigned(lo.type_hi)<<8)|lo.type)!=277) return false;
        const auto* pair=words+job.code_off/4+r.offset/4;
        unsigned reg=pair[0]&31;
        if (reg==31 || pair[0]!=(0x90000000u|reg) ||
            pair[1]!=(0x91000000u|(reg<<5)|reg)) return false;
    }
    return has_call;
}

// Only instruction words contribute to the bucket. Arena offsets and
// generated symbol numbers can vary with the GPU allocation order.
__device__ inline unsigned bucket(const FuncJob& job, const uint32_t* words) {
    unsigned h=job.code_len ^ (job.reloc_count*16777619u);
    for (unsigned i=0;i<job.code_len/4;++i)
        h=(h^words[job.code_off/4+i])*16777619u;
    return (h^(h>>16))&(slots-1);
}

__device__ inline bool identical(const TuEnv& env, const FuncJob& a, const FuncJob& b,
                                 const uint32_t* words, const RelocRec* relocs) {
    if (a.tu_id!=b.tu_id || a.sym_id==b.sym_id ||
        a.code_len!=b.code_len || a.reloc_count!=b.reloc_count) return false;
    const auto& x=env.types[a.type_id];
    const auto& y=env.types[b.type_id];
    if (x.base!=y.base || x.members_count!=y.members_count) return false;
    for (unsigned i=0;i<x.members_count;++i)
        if (env.params[x.members_start+i].type_id!=env.params[y.members_start+i].type_id)
            return false;
    // Candidate validation proves REL_SYM and zero addends. Match both
    // halves of each data reference and every call by site, type and symbol.
    for (unsigned i=0;i<a.reloc_count;++i) {
        const auto& lhs=relocs[a.reloc_off+i];
        const auto& rhs=relocs[b.reloc_off+i];
        if (lhs.offset!=rhs.offset || lhs.target_id!=rhs.target_id ||
            lhs.type!=rhs.type || lhs.type_hi!=rhs.type_hi) return false;
    }
    for (unsigned i=0;i<a.code_len/4;++i)
        if (words[a.code_off/4+i]!=words[b.code_off/4+i]) return false;
    return true;
}

__device__ inline void redirect(FuncJob& job, unsigned target, uint32_t* words, RelocRec* relocs) {
    words[job.code_off/4]=0x14000000; // b target
    relocs[job.reloc_off]={0,target,0,282&255,REL_SYM,0,282>>8}; // R_AARCH64_JUMP26
    job.code_len=4;
    job.reloc_count=1;
    job.frame={};
    job.frame.frameless=1;
    job.frame_bytes=0;
}

// Compare original bodies before rewriting any job. Search colliding
// candidates in source order so every fold goes to the earliest equal body.
static __global__ void fold(const TuEnv* envs, const TuDesc* tus, TokenStreamSoA ts,
                            FuncJob* jobs, const IrFuncMeta* meta, const IrOp* ir,
                            uint32_t* words, RelocRec* relocs) {
    const auto& env=envs[blockIdx.x];
    const auto& tu=tus[blockIdx.x];
    if (!enabled(env.compile_flags) || env.num_top_asms || tu.func_count<2 ||
        tu.func_count>max_functions) return;
    __shared__ unsigned first[slots];
    __shared__ unsigned short keys[max_functions], targets[max_functions];
    for (unsigned k=threadIdx.x;k<slots;k+=blockDim.x) first[k]=UINT32_MAX;
    __syncthreads();
    for (unsigned k=threadIdx.x;k<tu.func_count;k+=blockDim.x) {
        unsigned j=tu.func_start+k;
        const auto& job=jobs[j];
        unsigned key=slots;
        if (candidate(env,tu,ts,job,meta[j],ir,words,relocs)) {
            key=bucket(job,words);
            atomicMin(first+key,k);
        }
        keys[k]=key;
    }
    __syncthreads();
    for (unsigned k=threadIdx.x;k<tu.func_count;k+=blockDim.x) {
        unsigned key=keys[k];
        targets[k]=k;
        if (key==slots) continue;
        const auto& job=jobs[tu.func_start+k];
        // Bound full comparisons even for pathological collision chains.
        unsigned budget=8;
        for (unsigned j=first[key];j<k && budget;++j) {
            if (keys[j]!=key) continue;
            --budget;
            if (identical(env,jobs[tu.func_start+j],job,words,relocs)) {
                targets[k]=j;
                break;
            }
        }
    }
    __syncthreads();
    for (unsigned k=threadIdx.x;k<tu.func_count;k+=blockDim.x) {
        unsigned target=targets[k];
        if (target!=k)
            redirect(jobs[tu.func_start+k],jobs[tu.func_start+target].sym_id,words,relocs);
    }
}
}
