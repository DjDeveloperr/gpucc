// Replay automatic aggregate initialization through the device recorder and
// both lowering passes. The assembler only packages emitted words and relocs.
#include "source-leaf.hpp"

static void check(unsigned bytes, TuEnv& env, TokenStreamSoA& ts, TuDesc& tu,
                  FuncJob& job, IrOp* ops, IrFuncMeta& fm) {
    OptWarpSmem ws{};
    opt_regalloc_warp(0,0,ws,&job,&env,ts.d_src,ops,&fm);
    int id=tu_find_sym(env,ts.d_src,env.sym_hash,decl_fnv1a_cstr("memset"),"memset",6);
    unsigned calls=0, loops=0;
    for (unsigned i=0;i<fm.ir_len;++i) {
        const auto& op=ops[i];
        loops+=op.op==IR_REP_STOSB;
        if (op.op!=IR_CALL_SYM || op.imm!=unsigned(id)) continue;
        ++calls;
        assert(i>=3 && i+1<fm.ir_len);
        const auto& dst=ops[i-3];
        assert(dst.op==IR_LEA && dst.r1==RDI && dst.r2==RBP && dst.aux==bytes);
        assert(0-dst.imm>=bytes && 0-dst.imm<=ops[2].imm);
        assert(ops[i-2].op==IR_MOV_RI32 && ops[i-2].r1==RSI && !ops[i-2].imm);
        assert(ops[i-1].op==IR_MOV_RI64 && ops[i-1].r1==RDX && ops[i-1].imm==bytes);
        assert(ops[i+1].op==IR_MOV_RM64 && ops[i+1].r1==RSP && ops[i+1].r2==RSP);
    }
    assert(calls==bool(bytes) && loops==!bytes);
    unsigned bumps[48]{},positions[128]{},code[1024]{};
    RelocRec rel[8]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                       bumps,sizeof(code),rel,8,ts,&tu,nullptr);
    assert(!job.error_code && job.code_len && !job.frame.frameless);
    if (env.compile_flags & CF_A64_PAC_RET) {
        assert(bool(job.frame.pac)==bool(bytes));
        assert((code[0]==0xd503233f)==bool(bytes));
    }
    auto& fn=env.syms[job.sym_id];
    std::string name(ts.d_src+fn.name_off,fn.name_len);
    std::cout<<".section .text."<<name<<",\"ax\"\n.global "<<name<<"\n"<<name<<":\n";
    unsigned fills=0;
    for (unsigned i=0;i<job.reloc_count;++i) {
        auto& r=rel[i];
        assert(r.target_kind==REL_SYM && !r.addend && (r.type | r.type_hi<<8)==283);
        assert(r.offset<job.code_len && code[r.offset/4]==0x94000000);
        fills+=r.target_id==unsigned(id);
        auto& target=env.syms[r.target_id];
        std::cout<<".reloc "<<r.offset<<", R_AARCH64_CALL26, "
                 <<std::string(ts.d_src+target.name_off,target.name_len)<<"\n";
    }
    assert(fills==calls);
    for (unsigned i=0;i<job.code_len/4;++i) std::cout<<".inst "<<code[i]<<"\n";
}

int main(int argc,char** argv) {
    assert(argc==3);
    std::string mode=argv[1];
    uint64_t flags=CF_AARCH64|CF_A64_OPT|CF_A64_GNU|CF_A64_PIC|CF_A64_UNWIND;
    if (mode=="strict") flags|=CF_STRICT_ALIGN|CF_NO_SSE;
    else if (mode=="pac") flags|=CF_A64_PAC_RET;
    else if (mode=="free") flags|=CF_FREESTANDING;
    else if (mode=="disabled") flags|=CF_NO_BUILTIN;
    else if (mode=="no-fill") flags|=CF_NO_BUILTIN_MEMSET;
    else if (mode=="no-copy") flags|=CF_NO_BUILTIN_MEMCPY;
    else if (mode=="kernel") flags|=CF_KERNEL_MODEL;
    else if (mode=="coff") flags|=CF_A64_COFF;
    else if (mode=="llvm") flags&=~CF_A64_GNU;
    else if (mode=="unopt") flags&=~CF_A64_OPT;
    else if (mode=="auto") flags|=CF_AUTO_ZERO;
    else { assert(mode=="opt"); flags|=CF_A64_OPT3; }
    with_leaf_source(flags,[&](auto&... args) { check(std::atoi(argv[2]),args...); });
}
