#include "source-leaf.hpp"
#include <array>

static constexpr uint64_t opt=CF_AARCH64|CF_A64_OPT|CF_A64_OPT3;
static constexpr uint64_t gnu=opt|CF_A64_GNU;

static void mutations() {
    using Ops=std::array<IrOp,6>;
    Ops good{{{IR_MOV_RR64,R11,RSP}, {IR_SUB_RI64,RSP,0,0,0,16},
              {IR_AND_RI64,RSP,0,0,0,uint64_t(-16)}, {IR_MOV_MR64,RSP,R11},
              {IR_MOV_RR64,RDI,RAX}, {IR_CALL_R64,R10}}};
    auto selected=[](Ops ops,uint64_t flags=gnu,unsigned n=6) {
        IrFuncMeta fm{0,n};
        A64Emitter a{};
        a.entry(flags,false);
        a.lower(ops[0],n,fm,nullptr);
        return a.folded_ops==3;
    };
    assert(selected(good) && selected(good,gnu|CF_STRICT_ALIGN));
    assert(!selected(good,opt) && !selected(good,gnu|CF_A64_COFF));
    assert(!selected(good,CF_AARCH64|CF_A64_GNU));
    for (unsigned i=1;i<6;++i) assert(!selected(good,gnu,i));
    for (unsigned i=0;i<4;++i) {
        auto bad=good; bad[i].flags=1; assert(!selected(bad));
        bad=good; bad[i].flags=16; assert(!selected(bad));
        bad=good; bad[i].aux=1; assert(!selected(bad));
        bad=good; bad[i].op=IR_NOP; assert(!selected(bad));
        bad=good; ++bad[i].r1; assert(!selected(bad));
        bad=good; ++bad[i].r2; assert(!selected(bad));
        bad=good; ++bad[i].imm; assert(!selected(bad));
    }
    auto bad=good;
    bad[4]={IR_SETCC,CC_B,RAX}; assert(!selected(bad));
    bad[4]={IR_JCC,CC_E,0,0,0,5}; assert(!selected(bad));
    bad[4]={IR_JMP,0,0,0,0,4}; assert(!selected(bad));
    bad[4]={IR_ASM_BARRIER}; assert(!selected(bad));
}

static void check(TuEnv& env, TokenStreamSoA& ts, TuDesc& tu,
                  FuncJob& job, IrOp* ops, IrFuncMeta& fm) {
    OptWarpSmem ws{};
    opt_regalloc_warp(0,0,ws,&job,&env,ts.d_src,ops,&fm);
    uint32_t bumps[48]{},positions[128]{},code[1024]{};
    RelocRec rel[8]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                       bumps,sizeof(code),rel,8,ts,&tu,nullptr);
    assert(!job.error_code && job.code_len && job.reloc_count==1);
    auto& sym=env.syms[job.sym_id];
    std::string name(ts.d_src+sym.name_off,sym.name_len);
    std::cout<<".section .text."<<name<<",\"ax\"\n.global "<<name<<"\n"<<name<<":\n";
    auto r=rel[0];
    assert(r.target_kind==REL_SYM && !r.addend && (r.type | r.type_hi<<8)==283);
    assert(r.offset<job.code_len && code[r.offset/4]==0x94000000);
    auto& target=env.syms[r.target_id];
    std::cout<<".reloc "<<r.offset<<", R_AARCH64_CALL26, "
             <<std::string(ts.d_src+target.name_off,target.name_len)<<"\n";
    unsigned saves=0;
    for (unsigned i=0;i<job.code_len/4;++i) {
        saves+=code[i]==0xf81f0feb;
        std::cout<<".inst "<<code[i]<<"\n";
    }
    assert(saves==1);
}

int main(int argc,char** argv) {
    assert(argc==2);
    mutations();
    uint64_t flags=gnu;
    if (std::string(argv[1])=="strict") flags=(gnu & ~CF_A64_OPT3)|CF_STRICT_ALIGN|CF_NO_SSE;
    else if (std::string(argv[1])=="pac") flags|=CF_A64_PAC_RET;
    with_leaf_source(flags,check);
}
