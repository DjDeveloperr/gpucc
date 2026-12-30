// Run both AArch64 emitter passes and the section splitter on the host.
#include "source-leaf.hpp"

static void check(bool expected, TuEnv& env, TokenStreamSoA& ts, TuDesc& tu, FuncJob& job,
                  IrOp* ops, IrFuncMeta& fm) {
    auto& ft=env.types[job.type_id];
    OptWarpSmem ws{};
    opt_regalloc_warp(0,0,ws,&job,&env,ts.d_src,ops,&fm);
    unsigned n=fm.ir_len;
    auto matches=[&] {
        a64_constant_store::Plan plan{};
        return a64_constant_store::select(env,ft,ops,n,plan);
    };
    if (expected) {
        assert(matches());
        for (unsigned i=0;i<n;++i) {
            auto orig=ops[i];
            ops[i].op=IR_CALL_SYM;
            assert(!matches());
            ops[i]=orig;
            ops[i].flags|=16;
            assert(!matches());
            ops[i]=orig;
            if (orig.op==IR_LEA_RIP_RELOC) {
                auto& sym=env.syms[orig.imm];
                sym.is_tls=1; assert(!matches()); sym.is_tls=0;
                sym.is_weak=1; assert(!matches()); sym.is_weak=0;
                sym.linkage=LINK_GLOBAL; assert(!matches()); sym.linkage=LINK_STATIC;
                ops[i].aux=4; assert(!matches());
                ops[i]=orig;
            }
            if (orig.op==IR_MOV_MR64 && orig.r1==RBP) {
                ops[i].imm=uint64_t(-4); assert(!matches());
                ops[i].imm=uint64_t(-256); assert(!matches());
                ops[i]=orig;
            }
            if (orig.op>=IR_MOV_MR64 && orig.op<=IR_MOV_MR8 && orig.r1!=RBP) {
                ops[i].imm=4; assert(!matches());
                ops[i]=orig;
                ops[i].r2=orig.r1; assert(!matches()); // input, not a constant
                ops[i]=orig;
            }
            if (orig.op==IR_MOV_RM64) {
                ops[i].r2=RDI; assert(!matches());
                ops[i]=orig;
            }
            if (orig.op==IR_POP || orig.op==IR_PUSH || orig.op==IR_LEAVE) {
                ops[i].op=IR_NOP; assert(!matches());
                ops[i]=orig;
            }
        }
        auto flags=env.compile_flags;
        for (auto f:{CF_STRICT_ALIGN,CF_A64_COFF,CF_A64_TINY}) {
            env.compile_flags=flags|f; assert(!matches());
        }
        env.compile_flags=flags & ~CF_A64_GNU; assert(!matches());
        env.compile_flags=flags & ~CF_A64_OPT; assert(!matches());
        env.compile_flags=flags;
        ft.is_variadic=1; assert(!matches()); ft.is_variadic=0;
    }
    uint32_t code[512]{};
    RelocRec rel[8]{};
    auto lower=[&] {
        unsigned bumps[48]{},positions[128]{};
        k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                           bumps,sizeof(code),rel,8,ts,&tu,nullptr);
        assert(!job.error_code && job.code_len && bool(job.frame.frameless)==expected);
    };
    lower();
    if (!expected) return;

    // Replay the allocation pass's full-width rewrite of the parameter slots.
    uint32_t before[512];
    RelocRec refs[8];
    unsigned bytes=job.code_len, nr=job.reloc_count;
    memcpy(before,code,bytes);
    memcpy(refs,rel,nr*sizeof(*rel));
    assert(ir_reserve_callee_saves(ops,fm,(1u<<ft.members_count)-1));
    for (unsigned i=3;i<n;++i) {
        auto& o=ops[i];
        uint8_t r=o.imm==uint64_t(-8) ? RBX : R12;
        if (o.op==IR_MOV_MR64 && o.r1==RBP) o={IR_MOV_RR64,r,o.r2};
        if (o.op==IR_MOV_RM64 && o.r2==RBP) o={IR_MOV_RR64,o.r1,r};
    }
    assert(matches());
    lower();
    assert(job.code_len==bytes && job.reloc_count==nr);
    assert(!memcmp(before,code,bytes) && !memcmp(refs,rel,nr*sizeof(*rel)));

    char names[1024]{};
    CustomSecRec sections[8]{};
    CustomDataItem items[8]{};
    env.synth_names=names; env.synth_cap=sizeof(names);
    env.custom_secs=sections; env.max_custom_secs=8;
    env.cdata_items=items; env.max_cdata_items=8;
    unsigned failed=UINT32_MAX;
    k_a64_split_sections(&env,ts.d_src,&failed,&tu,&job,rel,false);
    assert(failed==UINT32_MAX);
    auto section=[&](const SymRec& sym) {
        assert(sym.section>=SEC_FIRST_CUSTOM);
        auto& sec=sections[sym.section-SEC_FIRST_CUSTOM];
        return std::string(tu_str_ptr(env,ts.d_src,sec.name_off),sec.name_len);
    };
    auto& fn=env.syms[job.sym_id];
    std::string name(ts.d_src+fn.name_off,fn.name_len);
    std::cout<<".section "<<section(fn)<<",\"ax\"\n.global "<<name<<"\n"<<name<<":\n";
    for (unsigned i=0;i<bytes/4;++i) std::cout<<".inst "<<code[i]<<"\n";
    if (!nr) return;
    assert(nr==2 || nr==4);
    for (unsigned i=0;i<nr;++i) {
        auto& ref=rel[i];
        assert(ref.target_kind==REL_SYM && ref.target_id<env.num_syms && !ref.addend);
        assert((ref.type | ref.type_hi<<8)==(i%2 ? 277 : 275));
        if (i%2) assert(ref.target_id==rel[i-1].target_id);
        std::cout<<".reloc "<<ref.offset<<", "
                 <<(i%2 ? "R_AARCH64_ADD_ABS_LO12_NC" : "R_AARCH64_ADR_PREL_PG_HI21")
                 <<", "<<section(env.syms[ref.target_id])<<"\n";
    }
    for (unsigned j=0;j<env.num_cdata_items;++j) {
        auto& item=items[j];
        const auto& sym=env.syms[item.sym_id];
        assert(sym.read_only && item.data_off+item.size<=env.data_cap);
        std::cout<<".section "<<section(sym)<<",\"a\"\n";
        for (unsigned i=0;i<item.size;++i)
            std::cout<<".byte "<<unsigned(env.data[item.data_off+i])<<"\n";
    }
}

int main(int argc,char** argv) {
    assert(argc==2);
    with_leaf_source(CF_AARCH64|CF_A64_GNU|CF_A64_OPT|CF_A64_OPT3|CF_A64_PIC|
                     CF_FUNC_SECTIONS|CF_DATA_SECTIONS|CF_A64_UNWIND,
                     [&](auto&... args) { check(std::atoi(argv[1]),args...); });
}
