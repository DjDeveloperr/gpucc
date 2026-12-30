// Exercise the device pass before register allocation, with separate frame
// slots for the pointer and word. Keep the original helper IR immutable.
#include "ir-test.hpp"
#include <cstring>
#include <vector>
uint64_t decl_fnv1a_cstr(const char*);
#include "gpu_a64_byte_transfer.cuh"
using namespace a64_byte_transfer;

static void check(bool store, unsigned indexed) {
    constexpr uint64_t x=uint64_t(-8), y=uint64_t(-16);
    std::vector<IrOp> ops{{IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},
        {IR_PROLOGUE_SUB_RSP,RSP,0,0,0,16},{IR_MOV_MR64,RBP,RDI,0,0,x}};
    if (store) ops.push_back({IR_MOV_MR32,RBP,RSI,0,0,y});
    for (unsigned b=0;b<4;++b) {
        if (!store && b) ops.push_back({IR_PUSH,RAX});
        ops.push_back({IR_MOV_RM64,RAX,RBP,0,0,x});
        if (indexed & (1u<<b))
            ops.insert(ops.end(),{{IR_PUSH,RAX},{IR_MOV_RI64,RAX,0,0,0,b},
                                  {IR_POP,RCX},{IR_ADD_RR64,RAX,RCX}});
        else if (b) ops.push_back({IR_ADD_RI64,RAX,0,0,0,b});
        if (store) {
            ops.insert(ops.end(),{{IR_PUSH,RAX},{IR_MOV_RM32,RAX,RBP,0,0,y}});
            if (b) ops.insert(ops.end(),{{IR_MOV_RR32,RAX,RAX},{IR_SHR_I64,RAX,uint8_t(b*8)}});
            ops.insert(ops.end(),{{IR_MOVZX_RR8,RAX,RAX},{IR_POP,RCX},{IR_MOV_MR8,RCX,RAX}});
        } else {
            ops.insert(ops.end(),{{IR_MOVZX_RM8,RAX,RAX},{IR_MOV_RR32,RAX,RAX}});
            if (b) ops.insert(ops.end(),{{IR_SHL_I64,RAX,uint8_t(b*8)},{IR_MOV_RR32,RAX,RAX},
                                        {IR_POP,RCX},{IR_OR_RR32,RAX,RCX}});
        }
    }
    if (!store) ops.push_back({IR_JMP,0,0,0,0,ops.size()+1});
    ops.insert(ops.end(),{{IR_LEAVE},{IR_RET}});
    TuEnv env{};
    TypeRec types[20]{};
    FuncParamRec params[2]{};
    SymRec sym{};
    env.types=types; env.max_types=20; tu_init_builtin_types(env); env.num_types=20;
    env.params=params; env.num_params=2; env.syms=&sym; env.num_syms=1;
    types[18].kind=TY_PTR; types[18].base=TID_U8;
    params[0].type_id=18; params[1].type_id=TID_U32;
    types[19].kind=TY_FUNC; types[19].members_count=store ? 2 : 1;
    types[19].base=store ? TID_VOID : TID_U32;
    sym.type_id=19; sym.linkage=LINK_STATIC; sym.kind=SYM_FUNC; sym.is_defined=1;
    FuncJob job{};
    job.type_id=19; job.func_flags=1;
    // typedef unsigned char B; typedef B C; typedef unsigned int W;
    uint8_t k[40]={TK_TYPEDEF,TK_UNSIGNED,TK_CHAR_KW,TK_IDENT,TK_SEMI,
                   TK_TYPEDEF,TK_IDENT,TK_IDENT,TK_SEMI,TK_TYPEDEF,TK_UNSIGNED,TK_INT_KW,TK_IDENT,TK_SEMI,
                   TK_STATIC,TK_INLINE,TK_IDENT,TK_IDENT,TK_LPAREN,TK_CONST,TK_IDENT,TK_STAR,TK_IDENT,
                   TK_RPAREN,TK_LBRACE,TK_RETURN,TK_IDENT,TK_SEMI,TK_RBRACE};
    uint32_t offsets[40]={}, lengths[40]={};
    uint64_t hashes[40]={};
    for (auto& len:lengths) len=1;
    offsets[3]=offsets[6]=1; offsets[7]=offsets[20]=2; offsets[12]=offsets[16]=3;
    offsets[22]=offsets[26]=4;
    job.body_start=24; job.body_end=28;
    if (store) {
        k[16]=TK_VOID;
        uint8_t signature[]={TK_IDENT,TK_STAR,TK_IDENT,TK_COMMA,TK_IDENT,TK_IDENT,TK_RPAREN,
                             TK_LBRACE,TK_IDENT,TK_SEMI,TK_RBRACE};
        memcpy(k+19,signature,sizeof(signature));
        offsets[19]=2; offsets[21]=4; offsets[23]=3; offsets[24]=offsets[27]=5;
        job.body_start=26; job.body_end=29;
    }
    char names[]="_BCWpv";
    TokenStreamSoA ts{};
    ts.d_kind=k; ts.d_src=names; ts.d_val=hashes; ts.d_off=offsets;
    ts.d_len=lengths; ts.total_tokens=sizeof(k);
    IrFuncMeta fm{};
    fm.ir_len=ops.size();
    TuDesc tu{};
    auto match=[&] { return classify(env,ts,tu,job,ops.data(),fm); };
    assert(match()==(store ? Store : Load));
    for (unsigned n=0;n<ops.size();++n) { fm.ir_len=n; assert(!match()); }
    fm.ir_len=ops.size();
    for (auto& op:ops) {
        IrOp saved=op;
        op.flags=16; assert(!match());
        op={IR_CALL_R64,RAX}; assert(!match());
        if (saved.op==IR_ADD_RI64 || saved.op==IR_MOV_RI64) {
            op=saved; ++op.imm; assert(!match());
        }
        if (saved.op==IR_ADD_RR64) {
            op=saved; op.r2=RDX; assert(!match());
            op=saved; op.op=IR_ADD_RR32; assert(!match());
        }
        if (saved.op==IR_SHL_I64 || saved.op==IR_SHR_I64) { op=saved; ++op.r2; assert(!match()); }
        op=saved;
    }
    k[1]=TK_VOLATILE; assert(!match()); k[1]=TK_UNSIGNED;
    k[27]=TK_VOLATILE; assert(!match()); k[27]=store ? TK_IDENT : TK_SEMI;
    sym.is_weak=1; assert(!match()); sym.is_weak=0;
    types[TID_U8].is_atomic=1; assert(!match()); types[TID_U8].is_atomic=0;
    sym.linkage=LINK_GLOBAL; assert(!match()); sym.linkage=LINK_STATIC;
    assert(match()==(store ? Store : Load));

    std::vector<IrOp> call{{IR_JCC,CC_E,0,0,0,1},{IR_MOV_RR64,R11,RSP},
        {IR_SUB_RI64,RSP,0,0,0,16},{IR_AND_RI64,RSP,0,0,0,y},
        {IR_MOV_MR64,RSP,R11},{IR_MOV_RM64,RDI,RBP,0,0,x}};
    if (store) call.push_back({IR_MOV_RM64,RSI,RBP,0,0,y});
    unsigned index=call.size();
    call.insert(call.end(),{{IR_CALL_SYM,0,0,0,0,store ? 5u : 4u},{IR_MOV_RM64,RSP,RSP}});
    auto rewrite=[&](bool expected) {
        auto copy=call;
        replace(copy.data(),copy.size(),4,5);
        if (!expected) { assert(!memcmp(copy.data(),call.data(),copy.size()*sizeof(IrOp))); return; }
        for (unsigned k:{1u,2u,3u,4u,index+1}) assert(copy[k].op==IR_NOP);
        assert(copy[5].op==IR_MOV_RM64 && copy[5].r1==RDI);
        if (store) assert(copy[6].op==IR_MOV_RM64 && copy[6].r1==RSI);
        assert(copy[index].op==(store ? IR_MOV_MR32 : IR_MOV_RM32));
        assert(copy[index].r1==(store ? RDI : RAX) && copy[index].r2==(store ? RSI : RDI));
    };
    rewrite(true);
    for (unsigned k=2;k<call.size();++k) { call[0].imm=k; rewrite(false); }
    call[0].imm=1;
    for (unsigned k=1;k<call.size();++k) {
        auto saved=call[k]; call[k]={IR_INLINE_ASM}; rewrite(false); call[k]=saved;
    }
    call[index].aux=4; rewrite(false);
}

int main() {
    for (unsigned mask=0;mask<16;++mask) {
        check(false,mask);
        check(true,mask);
    }
}
