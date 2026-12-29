// Exercise the real IR matcher on CPU. Only CUDA declarations are needed
// by the unrelated recording, register allocation and lowering routines.
#include "gpu_x86_enc.cuh"
#include "gpu_types.cuh"
#include <cassert>
#define __shared__
struct ulonglong2 { uint64_t x, y; };
ulonglong2 make_ulonglong2(uint64_t, uint64_t);
unsigned __popc(unsigned), __any_sync(unsigned, bool);
uint64_t clock64();
void __syncwarp();
template<class T> T atomicMax(T*, T);
template<class T> T atomicOr(T*, T);
template<class T> T __shfl_sync(unsigned, T, int);
template<class T> T __shfl_up_sync(unsigned, T, int);
template<class T> T __shfl_down_sync(unsigned, T, int);
template<class T> T __shfl_xor_sync(unsigned, T, int);
extern struct Threads { unsigned x; } threadIdx;
#include "gpu_ir.cuh"
#include "gpu_a64_forward.cuh"

int main() {
    TuEnv e{};
    TypeRec types[24]{};
    FuncParamRec params[3]{};
    SymRec symbol{};
    e.types=types;
    e.max_types=24;
    tu_init_builtin_types(e);
    e.num_types=24;
    e.params=params;
    e.num_params=3;
    e.syms=&symbol;
    e.num_syms=1;
    symbol.kind=SYM_FUNC;
    symbol.type_id=22;
    for (auto& p:params) p.type_id=TID_VOIDPTR;
    auto& wrapper=types[21];
    wrapper.kind=TY_FUNC;
    wrapper.members_count=1;
    wrapper.base=TID_I32;
    auto& callee=types[22];
    callee=wrapper;
    callee.members_start=1;
    callee.members_count=2;

    constexpr uint64_t slot=uint64_t(-8);
    IrOp ops[]={
        {IR_PUSH,RBP}, {IR_MOV_RR64,RBP,RSP}, {IR_PROLOGUE_SUB_RSP,RSP,0,0,0,48},
        {IR_MOV_MR64,RBP,RDI,0,0,slot}, {IR_LEA,RAX,RBP,0,8,slot}, {IR_MOV_RM64,RAX,RAX},
        {IR_MOV_RR64,R12,RAX}, {IR_MOV_RI64,RAX}, {IR_MOV_RR64,RBX,RAX},
        {IR_MOV_RR64,R11,RSP}, {IR_SUB_RI64,RSP,0,0,0,16},
        {IR_AND_RI64,RSP,0,0,0,uint64_t(-16)}, {IR_MOV_MR64,RSP,R11},
        {IR_MOV_RR64,RDI,R12}, {IR_MOV_RR64,RSI,RBX}, {IR_CALL_SYM},
        {IR_MOV_RM64,RSP,RSP}, {IR_MOVSXD_RR,RAX,RAX}, {IR_JMP,0,0,0,0,19},
        {IR_LEAVE}, {IR_RET}
    };
    constexpr unsigned count=sizeof(ops)/sizeof(ops[0]);
    bool second=false;
    auto match=[&](unsigned n=sizeof(ops)/sizeof(ops[0])) { return a64_forward::match(e,wrapper,ops,n,second); };
    assert(match()==ops+15 && second);
    for (unsigned i=0; i<count; ++i) assert(!match(i));
    auto reject=[&](unsigned i, IrOp invalid) {
        IrOp saved=ops[i];
        ops[i]=invalid;
        assert(!match());
        ops[i]=saved;
    };
    reject(4,{IR_LEA,RAX,RBP,0,8,uint64_t(-16)});
    reject(4,{IR_MOV_RM64,RAX,RDI}); // dereference through the parameter
    reject(5,{IR_MOV_RM64,RAX,RAX,0,0,8});
    reject(5,{IR_NOP}); // slot address would escape the frame
    reject(6,{IR_MOV_RR32,R12,RAX}); // truncated pointer
    reject(7,{IR_MOV_RI64,RAX,0,0,0,1});
    reject(8,{IR_MOV_MR64,R12,RAX}); // observable store
    reject(11,{IR_NOP});
    reject(12,{IR_MOV_MR64,RSP,R11,16});
    reject(13,{IR_MOV_RR64,RDI,RBX}); // null first parameter
    reject(14,{IR_MOV_RR64,RSI,R12}); // non-null second parameter
    reject(15,{IR_CALL_R64,R10});
    reject(16,{IR_NOP});
    reject(17,{IR_MOV_RI32,RAX});
    reject(18,{IR_JMP,0,0,0,0,4});
    reject(19,{IR_A64_GUARD_CHECK});
    callee.is_variadic=1; assert(!match()); callee.is_variadic=0;
    callee.base=TID_I64; assert(!match()); callee.base=TID_I32;
    params[2].type_id=TID_U64; assert(!match());
    callee.members_count=1;
    ops[7]=ops[8]=ops[14]={IR_NOP};
    assert(match()==ops+15 && !second);
    ops[3]={IR_MOV_RR64,R12,RDI};
    ops[4]=ops[5]=ops[6]={IR_NOP};
    assert(match()==ops+15 && !second);
}
