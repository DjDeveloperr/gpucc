#include "ir-test.hpp"
#include "gpu_a64_spills.cuh"
#include <cstdio>

int main() {
    IrOp ops[]={
        {IR_PUSH,RAX,0,1}, {IR_MOV_RR32,RAX,R12}, {IR_CMP_RI32,RAX,0,0,0,17},
        {IR_SETCC,CC_E,RAX}, {IR_PUSH,RAX}, {IR_MOV_RI64,RAX,0,0,0,65},
        {IR_MOV_RR64,RCX,RAX}, {IR_MOV_RR32,RAX,R13}, {IR_AND_RR32,RAX,RCX},
        {IR_CMP_RI32,RAX}, {IR_SETCC,CC_NE,RAX}, {IR_POP,RCX},
        {IR_AND_RR32,RAX,RCX}, {IR_MOVSXD_RR,RAX,RAX}, {IR_POP,RCX}
    };
    constexpr unsigned n=sizeof(ops)/sizeof(ops[0]);
    using Spills=A64ExpressionSpills;
    assert(Spills::eligible(ops,n));
    for (unsigned i=0; i<n; ++i) assert(!Spills::eligible(ops,i));
    auto reject=[&](unsigned i, IrOp bad) {
        auto saved=ops[i]; ops[i]=bad;
        assert(!Spills::eligible(ops,n));
        ops[i]=saved;
    };
    for (unsigned i=1; i<n; ++i) {
        IrOp target=ops[i]; target.flags|=1;
        reject(i,target);
    }
    reject(0,{IR_PUSH,RBP});
    reject(5,{IR_PUSH,RAX});
    reject(5,{IR_MOV_RR64,RAX,RSP});
    reject(5,{IR_MOV_RR64,RSP,RAX});
    reject(5,{IR_MOV_RM64,RAX,RDX});
    reject(5,{IR_MOV_RI64,RAX,0,16});
    reject(5,{IR_SETCC,CC_E,RSP});
    reject(5,{IR_CALL_SYM});
    reject(5,{IR_CALL_R64,RAX});
    reject(5,{IR_ASM_BARRIER});
    reject(5,{IR_INLINE_ASM});
    reject(5,{IR_RAW_BYTES});
    reject(5,{IR_CLABEL});
    reject(5,{IR_A64_JUMP_LABEL});
    reject(5,{IR_A64_GUARD_SAVE});
    reject(5,{IR_A64_GUARD_CHECK});
    reject(5,{IR_A64_COPY_PARAM});
    reject(5,{IR_A64_RMW});
    reject(5,{IR_A64_MEMORY});
    reject(5,{IR_MOV_RIP_GOT,RAX});
    reject(5,{IR_MOV_SYM_32S,RAX});
    reject(5,{IR_A64_SYSTEM});
    reject(5,{IR_JMP});
    reject(5,{IR_JCC});
    reject(5,{IR_LEA_RIP_RELOC,RAX});
    reject(11,{IR_POP,RDX});
    reject(14,{IR_POP,RSP});
    IrOp long_expr[49]={{IR_PUSH,RAX}};
    long_expr[48]={IR_POP,RCX};
    assert(!Spills::eligible(long_expr,49));
    Spills stack{};
    const uint32_t words[]={stack.save(),stack.save(),stack.restore(),stack.restore()};
    assert(!stack.depth);
    assert(std::fwrite(words,sizeof(words),1,stdout)==1);
}
