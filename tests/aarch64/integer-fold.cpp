// Check the unoptimized recorder first, then run both lowering passes.
#include "source-leaf.hpp"

static void check(std::string mode, TuEnv& env, TokenStreamSoA& ts, TuDesc& tu,
                  FuncJob& job, IrOp* ops, IrFuncMeta& fm) {
    unsigned divs=0, reads=0, calls=0;
    for (unsigned i=0;i<fm.ir_len;++i) {
        auto& o=ops[i];
        divs+=o.op==IR_DIV32 || o.op==IR_DIV64 || o.op==IR_IDIV32 || o.op==IR_IDIV64;
        reads+=o.op==IR_MOV_RM32 && o.r2==RAX;
        calls+=o.op==IR_CALL_SYM;
    }
    bool literal=fm.ir_len==7 && (ops[3].op==IR_MOV_RI64 || ops[3].op==IR_MOV_RI32) &&
                 ops[3].r1==RAX && ops[4].op==IR_JMP;
    if (mode=="constant") assert(literal && !divs && !calls);
    else if (mode=="unsafe") { assert(!literal); return; }
    else if (mode=="divide") { assert(divs==1); return; }
    else if (mode=="runtime") assert(!literal && divs==1);
    else if (mode=="volatile") assert(!literal && reads==2 && divs==1);
    else if (mode=="call") assert(!literal && calls==1 && divs==1);
    else { assert(mode=="mixed" && !literal && !divs); }

    OptWarpSmem ws{};
    opt_regalloc_warp(0,0,ws,&job,&env,ts.d_src,ops,&fm);
    unsigned bumps[48]{},positions[128]{},code[1024]{};
    RelocRec rel[8]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                       bumps,sizeof(code),rel,8,ts,&tu,nullptr);
    assert(!job.error_code && job.code_len && job.reloc_count==calls);
    auto& sym=env.syms[job.sym_id];
    std::string name(ts.d_src+sym.name_off,sym.name_len);
    std::cout<<".text\n.balign 4\n.global "<<name<<"\n"<<name<<":\n";
    for (unsigned i=0;i<calls;++i) {
        auto r=rel[i];
        assert(r.target_kind==REL_SYM && !r.addend && (r.type | r.type_hi<<8)==283);
        auto& target=env.syms[r.target_id];
        std::cout<<".reloc "<<name<<"+"<<r.offset<<", R_AARCH64_CALL26, "
                 <<std::string(ts.d_src+target.name_off,target.name_len)<<"\n";
    }
    for (unsigned i=0;i<job.code_len/4;++i) std::cout<<".inst "<<code[i]<<"\n";
}

int main(int argc,char** argv) {
    assert(argc==3);
    uint64_t flags=CF_AARCH64|CF_A64_OPT|CF_A64_OPT3;
    if (std::string(argv[1])=="gnu") flags|=CF_A64_GNU;
    with_leaf_source(flags,[&](auto&... args) { check(argv[2],args...); });
}
