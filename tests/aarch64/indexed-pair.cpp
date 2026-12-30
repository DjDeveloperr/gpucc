// Exercise the production recorder, pre-allocation fold and both emitter passes.
#include "source-leaf.hpp"

static void check(bool expected, TuEnv& env, TokenStreamSoA& ts, TuDesc& tu, FuncJob& job,
                  IrOp* ops, IrFuncMeta& fm) {
    auto fold=[&] { return a64_indexed_pair::fold(env,ts,tu,job,ops,fm); };
    auto reject=[&] {
        IrOp saved[128];
        unsigned n=fm.ir_len;
        memcpy(saved,ops,n*sizeof(*ops));
        assert(!fold() && n==fm.ir_len && !memcmp(saved,ops,n*sizeof(*ops)));
    };
    if (!expected) return reject();
    for (auto flag:{CF_A64_GNU,CF_A64_OPT,CF_A64_OPT3,CF_STRICT_ALIGN,CF_A64_TINY,CF_A64_COFF}) {
        env.compile_flags^=flag;
        reject();
        env.compile_flags^=flag;
    }
    for (unsigned i=0;i<fm.ir_len;++i) {
        auto saved=ops[i];
        ops[i].op=IR_CALL_SYM; reject(); ops[i]=saved;
        ops[i].flags=16; reject(); ops[i]=saved;
        if (saved.op==IR_JCC || saved.op==IR_JMP || saved.op==IR_MOV_RM32 ||
            saved.op==IR_MOV_RM64 || saved.op==IR_IMUL_RRI64 || saved.op==IR_ADD_RI64) {
            ++ops[i].imm; reject(); ops[i]=saved;
        }
        if (saved.op==IR_LEA_RIP_RELOC) {
            auto& s=env.syms[saved.imm];
            auto sym=s;
            s.is_tls=1; reject(); s=sym;
            s.linkage=LINK_GLOBAL; reject(); s=sym;
            s.is_alias=1; reject(); s=sym;
            s.is_weak=1; reject(); s=sym;
            ops[i].aux=8; reject(); ops[i]=saved;
            ops[i].imm=UINT32_MAX; reject(); ops[i]=saved;
        }
    }
    assert(fold() && fm.ir_len==2 && ops[0].op==IR_A64_INDEXED_PAIR &&
           ops[1].op==IR_LEA_RIP_RELOC && ops[1].imm<env.num_syms);
    unsigned bumps[48]{},positions[128]{};
    uint32_t code[32]{};
    RelocRec rel[4]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                       bumps,sizeof(code),rel,4,ts,&tu,nullptr);
    assert(!job.error_code && job.frame.frameless && job.reloc_count==2);
    const auto& fn=env.syms[job.sym_id];
    const auto& table=env.syms[ops[1].imm];
    std::string name(ts.d_src+fn.name_off,fn.name_len);
    std::string section=".rodata."+std::string(ts.d_src+table.name_off,table.name_len);
    std::cout<<".section .text."<<name<<",\"ax\"\n.global "<<name<<"\n"<<name<<":\n";
    for (unsigned i=0;i<job.code_len/4;++i) std::cout<<".inst "<<code[i]<<"\n";
    for (unsigned i=0;i<2;++i) {
        auto& r=rel[i];
        assert(r.target_kind==REL_SYM && r.target_id==ops[1].imm && !r.addend &&
               (r.type | r.type_hi<<8)==(i ? 277 : 275));
        std::cout<<".reloc "<<r.offset<<", "
                 <<(i ? "R_AARCH64_ADD_ABS_LO12_NC" : "R_AARCH64_ADR_PREL_PG_HI21")
                 <<", "<<section<<"\n";
    }
    auto size=env.types[table.type_id].size;
    assert(table.val>=0 && table.val+size<=env.data_size);
    std::cout<<".section "<<section<<",\"a\"\n.balign 8\n";
    for (unsigned i=0;i<size;++i) std::cout<<".byte "<<unsigned(env.data[table.val+i])<<"\n";
}

int main(int argc,char** argv) {
    assert(argc==2);
    with_leaf_source(CF_AARCH64|CF_A64_GNU|CF_A64_OPT|CF_A64_OPT3|CF_A64_PIC|
                     CF_FUNC_SECTIONS|CF_DATA_SECTIONS|CF_A64_UNWIND,
                     [&](auto&... args) { check(std::atoi(argv[1]),args...); });
}
