#include "ir-test.hpp"
#include "gpu_a64_zero_return.cuh"

int main() {
    TuEnv e{};
    TypeRec types[24]{};
    FuncParamRec params[2]{};
    e.types=types;
    e.max_types=24;
    tu_init_builtin_types(e);
    e.params=params;
    e.num_params=2;
    params[0].type_id=TID_VOIDPTR;
    params[1].type_id=TID_U32;
    TypeRec f{};
    f.kind=TY_FUNC;
    f.members_count=2;
    f.base=TID_BOOL;
    IrOp ops[10]{};
    ops[0]={IR_PUSH,RBP};
    ops[1]={IR_MOV_RR64,RBP,RSP};
    ops[2]={IR_PROLOGUE_SUB_RSP};
    ops[2].imm=32;
    ops[3]={IR_MOV_MR64,RBP,RDI};
    ops[3].imm=-16;
    ops[4]={IR_MOV_MR32,RBP,RSI};
    ops[4].imm=-24;
    ops[5]={IR_MOV_RI64,RAX};
    ops[6]={IR_TEST_RR64,RAX,RAX};
    ops[7]={IR_SETCC,CC_NE,RAX};
    ops[8]={IR_LEAVE};
    ops[9]={IR_RET};
    auto word=[&] { return a64_zero_return::select(e,f,ops,10); };
    assert(word()==0x2a1f03e0);
    f.base=TID_VOIDPTR;
    assert(word()==0xaa1f03e0);
    for (auto& op:ops) {
        IrOp old=op;
        op.op=IR_UD2;
        assert(!word());
        op=old;
        op.flags=0x10;
        assert(!word());
        op=old;
    }
    ops[2].imm=16;
    assert(!word());
    ops[2].imm=32;
    ops[4].r1=RDI;
    assert(!word());
    ops[4].r1=RBP;
    ops[5].imm=1;
    assert(!word());
    ops[5].imm=0;
    ops[7].r1=CC_E;
    assert(!word());
    f.base=TID_I32;
    f.members_count=1;
    params[0].type_id=TID_I32;
    ops[3]={IR_MOV_MR32,RBP,RDI};
    ops[3].imm=-8;
    ops[4]={IR_NOP};
    ops[5].imm=7;
    ops[7].r1=CC_NE;
    assert(!word()); // conversion cannot be ignored for nonzero values
    ops[6]=ops[7]={IR_NOP};
    assert(word()==0x528000e0);
    ops[5].imm=65535;
    assert(word()==0x529fffe0);
    ops[5].imm=65536;
    assert(!word());
    ops[5].imm=7;
    ops[3].imm=-4;
    assert(!word());
}
