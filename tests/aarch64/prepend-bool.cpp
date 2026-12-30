// Host replay of Boolean-prefixed sibling calls, before and after promotion.
#include "source-leaf.hpp"

static void check(bool expected, TuEnv& env, TokenStreamSoA& ts, TuDesc& tu, FuncJob& job,
                  IrOp* ops, IrFuncMeta& fm) {
    OptWarpSmem ws{};
    opt_regalloc_warp(0,0,ws,&job,&env,ts.d_src,ops,&fm);
    auto& ft=env.types[job.type_id];
    unsigned n=fm.ir_len;
    uint32_t code[512]{};
    RelocRec rel[8]{};
    auto lower=[&](bool tail) {
        unsigned bumps[48]{}, positions[128]{};
        k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                           bumps,sizeof(code),rel,8,ts,&tu,nullptr);
        assert(!job.error_code && job.code_len && bool(job.frame.frameless)==tail);
        if (tail) {
            assert(job.reloc_count==1 && (rel[0].type | rel[0].type_hi<<8)==282);
            assert(rel[0].target_kind==REL_SYM && !rel[0].addend);
            assert(rel[0].offset+4==job.code_len && code[rel[0].offset/4]==0x14000000);
        }
    };
    lower(expected);
    if (!expected) return;
    auto match=[&] {
        a64_forward::Projection moves{};
        return a64_forward::scalar(env,ft,ops,n,moves);
    };
    auto* call=match();
    assert(call && rel[0].target_id==call->imm);
    auto& target=env.syms[call->imm];
    auto& to=env.types[target.type_id];
    auto& flag=env.params[to.members_start];
    flag.type_id=TID_U8; assert(!match()); flag.type_id=TID_BOOL;
    to.is_variadic=1; assert(!match()); to.is_variadic=0;
    target.no_return=1; assert(!match()); target.no_return=0;
    for (unsigned i=0; i<n; ++i) {
        auto saved=ops[i];
        ops[i].flags|=16; assert(!match()); ops[i]=saved;
        auto reject=[&](IrOp bad) {
            ops[i]=bad;
            assert(!match());
            ops[i]=saved;
        };
        if (saved.op==IR_SETCC) reject({IR_SETCC,CC_E,RAX});
        if (saved.op==IR_TEST_RR64) reject({IR_TEST_RR64,RAX,RDI});
        if (saved.op==IR_MOVZX_RR8) reject({IR_MOVZX_RR8,RAX,RCX});
        if (saved.op==IR_CALL_SYM) reject({IR_CALL_R64,R10});
        if (saved.op==IR_MOV_RM64 && saved.r2==RBP) {
            reject({IR_MOV_RM32,saved.r1,RBP,0,0,saved.imm});
            reject({IR_MOV_RM64,saved.r1,RBP,0,0,uint64_t(-4)});
            reject({IR_MOV_RM64,saved.r1,RDI});
        }
    }
    auto flags=env.compile_flags;
    for (auto f:{CF_A64_NO_TAIL,CF_A64_COFF,CF_A64_GNU,CF_A64_OPT3}) {
        env.compile_flags=flags^f;
        lower(false);
    }
    env.compile_flags=flags;
    lower(true);
    unsigned bytes=job.code_len;
    uint32_t before[512];
    memcpy(before,code,bytes);
    // Replace a subset of full-width private slots with callee-save copies.
    constexpr uint8_t regs[]={RBX,R12,R13,R14,R15};
    unsigned promoted=0;
    for (unsigned i=3; i<n; ++i) {
        auto& op=ops[i];
        unsigned slot=unsigned(-op.imm/8);
        if (!slot || slot>5) continue;
        auto reg=regs[slot-1];
        if (op.op==IR_MOV_MR64 && op.r1==RBP) {
            promoted|=1u<<(slot-1);
            op={IR_MOV_RR64,reg,op.r2};
        } else if (op.op==IR_MOV_RM64 && op.r2==RBP) op={IR_MOV_RR64,op.r1,reg};
    }
    assert(ir_reserve_callee_saves(ops,fm,promoted));
    assert(match()==call);
    lower(true);
    assert(bytes==job.code_len && !memcmp(before,code,bytes) && rel[0].target_id==call->imm);
    auto& fn=env.syms[job.sym_id];
    std::string name(ts.d_src+fn.name_off,fn.name_len);
    std::cout<<".section .text."<<name<<",\"ax\"\n.global "<<name<<"\n"<<name<<":\n";
    for (unsigned i=0;i<bytes/4;++i) std::cout<<".inst "<<code[i]<<"\n";
    std::cout<<".reloc "<<rel[0].offset<<", R_AARCH64_JUMP26, "
             <<std::string(ts.d_src+target.name_off,target.name_len)<<"\n";
}

int main(int argc,char** argv) {
    assert(argc==2);
    with_leaf_source(CF_AARCH64|CF_A64_GNU|CF_A64_OPT|CF_A64_OPT3|CF_A64_PIC|
                     CF_FUNC_SECTIONS|CF_A64_UNWIND,
                     [&](auto&... args) { check(std::atoi(argv[1]),args...); });
}
