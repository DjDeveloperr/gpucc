#include "ir-test.hpp"
#include "gpu_a64_fields.cuh"
#include <cstdio>

int main() {
    TuEnv env{};
    TypeRec types[TID_FIRST_CUSTOM]{};
    env.types=types;
    env.max_types=TID_FIRST_CUSTOM;
    tu_init_builtin_types(env);
    FuncParamRec arg{};
    arg.type_id=TID_VOIDPTR;
    env.params=&arg;
    env.num_params=1;
    TypeRec ft{};
    ft.kind=TY_FUNC;
    ft.members_count=1;
    ft.base=TID_VOID;

    // Promoted parameter, optional guard placeholder, nested field, and
    // a wide complemented mask narrowed back to the word being stored.
    IrOp ops[]={
        {IR_PUSH,RBP}, {IR_MOV_RR64,RBP,RSP}, {IR_PROLOGUE_SUB_RSP,RSP,0,0,0,32},
        {IR_NOP}, {IR_MOV_RR64,RBX,RDI}, {IR_MOV_RR64,RAX,RBX},
        {IR_ADD_RI64,RAX,0,0,0,1552}, {IR_MOV_RM64,RAX,RAX}, {IR_ADD_RI64,RAX,0,0,0,48},
        {IR_PUSH,RAX}, {IR_MOV_RM64,RAX,RSP}, {IR_MOV_RM32,RAX,RAX},
        {IR_PUSH,RAX}, {IR_MOV_RI64,RAX,0,0,0,2}, {IR_NOT64,RAX}, {IR_POP,RCX},
        {IR_AND_RR64,RAX,RCX}, {IR_MOV_RR32,RAX,RAX}, {IR_POP,RCX},
        {IR_MOV_MR32,RCX,RAX}, {IR_LEAVE}, {IR_RET}
    };
    constexpr unsigned n=sizeof(ops)/sizeof(ops[0]);
    uint32_t code[20]{};
    auto select=[&](unsigned size=sizeof(ops)/sizeof(ops[0])) { return a64_fields::select(env,ft,ops,size,code); };
    auto emit=[&](const char* name, unsigned count) {
        assert(select()==count);
        std::printf(".text\n.globl %s\n%s:\n",name,name);
        for (unsigned i=0; i<count; ++i) std::printf(".inst 0x%08x\n",code[i]);
        std::puts("ret");
    };
    emit("clear_nested",4);
    for (unsigned i=0; i<n; ++i) assert(!select(i));
    // Keep a valid epilogue while truncating the expression itself.
    for (unsigned i=3; i<n-2; ++i) {
        IrOp a=ops[i], b=ops[i+1];
        ops[i]={IR_LEAVE};
        ops[i+1]={IR_RET};
        assert(!select(i+2));
        ops[i]=a;
        ops[i+1]=b;
    }
    auto reject=[&](unsigned i, IrOp bad) {
        IrOp saved=ops[i];
        ops[i]=bad;
        assert(!select());
        ops[i]=saved;
    };
    reject(3,{IR_A64_GUARD_SAVE});
    reject(3,{IR_CALL_SYM});
    reject(3,{IR_ASM_BARRIER});
    reject(3,{IR_RAW_BYTES});
    reject(3,{IR_A64_RMW});
    reject(3,{IR_MOV_MR64,RDI,RAX});
    reject(4,{IR_MOV_RR32,RBX,RDI});
    reject(5,{IR_MOV_RR64,RAX,RSI});
    reject(6,{IR_ADD_RI64,RAX,0,0,0,32768});
    reject(7,{IR_MOV_RM64,RAX,RAX,0,0,4});
    reject(7,{IR_MOV_RM64,RAX,RAX,16});
    reject(8,{IR_ADD_RI64,RAX,0,0,0,16384});
    reject(8,{IR_ADD_RI64,RAX,0,0,0,2});
    reject(9,{IR_PUSH,RDI});
    reject(10,{IR_MOV_RM64,RAX,RSP,0,0,8});
    reject(11,{IR_MOV_RM32,RAX,RAX,0,0,4});
    reject(11,{IR_A64_LDAR});
    reject(12,{IR_NOP});
    reject(13,{IR_MOV_RI64,RAX,0,0,0,5}); // non-encodable complement
    reject(14,{IR_NEG64,RAX});
    reject(15,{IR_POP,RDX});
    reject(16,{IR_AND_RR64,RAX,RDI});
    reject(17,{IR_JMP,0,0,0,0,20});
    reject(18,{IR_POP,RDX});
    reject(19,{IR_MOV_MR32,RCX,RAX,0,0,4});
    reject(19,{IR_MOV_MR64,RCX,RAX});
    reject(19,{IR_MOV_MR32,RDI,RAX});
    reject(20,{IR_A64_GUARD_CHECK});
    ft.is_variadic=1; assert(!select()); ft.is_variadic=0;
    ft.base=TID_U32; assert(!select()); ft.base=TID_VOID;
    arg.type_id=TID_U64; assert(!select()); arg.type_id=TID_VOIDPTR;
    env.compile_flags=CF_STRICT_ALIGN; assert(!select()); env.compile_flags=0;

    // Also exercise a fused immediate, a split displacement, and a direct field.
    ops[6].imm=8;
    ops[7].imm=16;
    ops[8].imm=12;
    ops[12]=ops[13]=ops[14]=ops[15]=ops[17]={IR_NOP};
    ops[16]={IR_OR_RI32,RAX,0,0,0,0x00ff00ff};
    emit("set_nested",4);
    ops[6]=ops[7]={IR_NOP};
    ops[16]={IR_XOR_RI64,RAX,0,0,0,uint64_t(-16)};
    emit("toggle_direct",3);
    reject(16,{IR_XOR_RI64,RAX});
    reject(16,{IR_AND_RI32,RAX,0,0,0,UINT32_MAX});
}
