#include "source-leaf.hpp"

static void check(unsigned bits, TuEnv& env, TokenStreamSoA& ts, TuDesc& tu, FuncJob& job,
                  IrOp* ops, IrFuncMeta& fm) {
    TypeRec& ft=env.types[job.type_id];
    auto matches=[&] { return a64_sign::clear(env,ft,ops,fm.ir_len); };
    if (bits) {
        assert(matches());
        for (unsigned i=0;i<fm.ir_len;++i) {
            auto saved=ops[i];
            ops[i].op=IR_CALL_SYM;
            assert(!matches());
            ops[i]=saved;
            ops[i].flags=16;
            assert(!matches());
            ops[i]=saved;
            if (saved.imm) {
                ops[i].imm^=1;
                assert(!matches());
                ops[i]=saved;
            }
        }
        ft.is_variadic=1; assert(!matches()); ft.is_variadic=0;
        env.compile_flags|=CF_NO_SSE; assert(!matches()); env.compile_flags&=~CF_NO_SSE;
        OptWarpSmem ws{};
        opt_regalloc_warp(0,0,ws,&job,&env,ts.d_src,ops,&fm);
        ops[fm.ir_len-2].flags|=1;
        assert(matches());
    }
    unsigned bumps[48]{},positions[128]{},code[512]{};
    RelocRec rel[8]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                       bumps,sizeof(code),rel,8,ts,&tu,nullptr);
    assert(!job.error_code && job.code_len && !job.reloc_count);
    if (bits) {
        assert(job.frame.frameless && job.code_len==8 && code[1]==0xd65f03c0);
        assert(code[0]==(bits==32 ? 0x1e20c000 : 0x1e60c000));
    } else assert(!job.frame.frameless && job.code_len>8);
    auto& sym=env.syms[job.sym_id];
    std::string name(ts.d_src+sym.name_off,sym.name_len);
    std::cout<<".global "<<name<<"\n"<<name<<":\n";
    for (unsigned i=0;i<job.code_len/4;++i) std::cout<<".inst 0x"<<std::hex<<code[i]<<"\n";
}

int main(int argc,char** argv) {
    assert(argc==2);
    with_leaf_source(CF_AARCH64|CF_A64_OPT|CF_A64_UNWIND,
                     [&](auto&... args) { check(std::atoi(argv[1]),args...); });
}
