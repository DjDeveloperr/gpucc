#include "emitter-test.hpp"

template<class T> T atomicOr(T* p, T v) { return std::atomic_ref(*p).fetch_or(v); }

int main() {
    TuEnv e{};
    TypeRec types[24]{};
    FuncParamRec params[8]{};
    SymRec syms[2]{};
    SymRec& symbol=syms[0];
    e.types=types;
    e.max_types=24;
    tu_init_builtin_types(e);
    e.num_types=24;
    e.params=params;
    e.num_params=4;
    e.syms=syms;
    e.num_syms=e.max_syms=2;
    syms[1].kind=SYM_FUNC;
    syms[1].type_id=21;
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

    // Mix promoted copies with 32- and 64-bit frame spills. A 64-bit
    // temporary holding a sign-extended int still proves only the low word.
    wrapper.members_count=callee.members_count=2;
    callee.members_start=2;
    params[0].type_id=params[2].type_id=TID_I64;
    params[1].type_id=params[3].type_id=TID_I32;
    constexpr uint64_t word=uint64_t(-16);
    IrOp pair[]={
        {IR_PUSH,RBP}, {IR_MOV_RR64,RBP,RSP}, {IR_PROLOGUE_SUB_RSP,RSP,0,0,0,32},
        {IR_MOV_MR64,RBP,RDI,0,0,slot}, {IR_MOV_MR32,RBP,RSI,0,0,word},
        {IR_MOV_RM64,R12,RBP,0,0,slot}, {IR_MOVSXD_RM,RAX,RBP,0,0,word},
        {IR_MOV_RR64,RBX,RAX}, {IR_MOV_RR64,R11,RSP}, {IR_SUB_RI64,RSP,0,0,0,16},
        {IR_AND_RI64,RSP,0,0,0,uint64_t(-16)}, {IR_MOV_MR64,RSP,R11},
        {IR_MOV_RR64,RDI,R12}, {IR_MOV_RR64,RSI,RBX}, {IR_CALL_SYM},
        {IR_MOV_RM64,RSP,RSP}, {IR_MOVSXD_RR,RAX,RAX}, {IR_JMP,0,0,0,0,18},
        {IR_LEAVE}, {IR_RET}
    };
    a64_forward::Projection moves{};
    auto forward=[&](unsigned n=20) { return a64_forward::scalar(e,wrapper,pair,n,moves); };
    assert(forward()==pair+14);
    for (unsigned i=0; i<20; ++i) assert(!forward(i));
    auto invalid=[&](unsigned i, IrOp bad) {
        IrOp saved=pair[i];
        pair[i]=bad;
        assert(!forward());
        pair[i]=saved;
    };
    invalid(3,{IR_MOV_MR32,RBP,RDI,0,0,slot}); // partial spill, wide reload
    invalid(4,{IR_MOV_MR32,RBP,RSI,0,0,uint64_t(-4)}); // overlapping high word
    invalid(5,{IR_MOV_RM64,R12,RBP,0,0,uint64_t(-40)});
    invalid(5,{IR_LEA,R12,RBP,0,8,slot});
    invalid(6,{IR_A64_LDAR});
    invalid(7,{IR_A64_GUARD_SAVE});
    invalid(9,{IR_SUB_RI64,RSP,0,0,0,32});
    invalid(11,{IR_MOV_MR64,RSP,R11,0,0,16});
    invalid(12,{IR_MOV_RR32,RDI,R12});
    invalid(12,{IR_MOV_RR64,RDI,R11});
    invalid(13,{IR_MOV_RR64,RSI,R12});
    // Even when both arguments have the same width they must retain
    // their individual identities.
    params[0].type_id=params[2].type_id=TID_I32;
    assert(forward());
    std::swap(pair[12].r2,pair[13].r2);
    assert(!forward());
    std::swap(pair[12].r2,pair[13].r2);
    params[0].type_id=params[2].type_id=TID_I64;
    invalid(14,{IR_CALL_R64,R10});
    invalid(14,{IR_CALL_SYM,0,REL_SYM,0,4});
    invalid(15,{IR_MOV_RM64,RSP,RSP,0,0,8});
    invalid(16,{IR_CALL_SYM});
    invalid(16,{IR_ADD_RI32,RAX,0,0,0,1});
    invalid(17,{IR_JMP,0,0,0,0,14});
    invalid(18,{IR_A64_GUARD_CHECK});
    symbol.no_return=1; assert(!forward()); symbol.no_return=0;
    callee.is_variadic=1; assert(!forward()); callee.is_variadic=0;
    for (auto id:{TID_I32,TID_U16,TID_F64,TID_I128}) {
        params[2].type_id=id;
        assert(!forward());
    }
    params[2].type_id=TID_I64;
    types[TID_I64].is_atomic=1; assert(!forward()); types[TID_I64].is_atomic=0;
    callee.base=TID_I64; assert(!forward()); callee.base=TID_I32;

    // Run both emitter passes on a void wrapper discarding an int.
    wrapper.base=TID_VOID;
    pair[17]={IR_LEAVE};
    pair[18]={IR_RET};
    assert(forward(19)==pair+14);
    uint8_t kinds[]={TK_INT_KW,TK_LBRACE,TK_IDENT,TK_SEMI,TK_RBRACE};
    TokenStreamSoA ts{};
    ts.d_kind=kinds;
    ts.total_tokens=5;
    TuDesc tu{};
    e.compile_flags=CF_AARCH64 | CF_A64_OPT | CF_A64_OPT3 | CF_A64_GNU | CF_A64_UNWIND;
    unsigned body=1;
    auto check=[&](bool branch, bool shifted=false) {
        FuncJob job{};
        job.sym_id=1;
        job.type_id=21;
        job.body_start=body;
        job.body_end=ts.total_tokens-1;
        IrFuncMeta fm{0,19};
        uint32_t offsets[19]{}, bumps[48]{}, code[256]{};
        RelocRec relocation{};
        k_arch_d_lower_a64(&job,1,&e,pair,&fm,offsets,reinterpret_cast<uint8_t*>(code),
                           bumps,sizeof(code),&relocation,1,ts,&tu,nullptr);
        assert(!job.error_code && job.reloc_count==1 && job.frame.frameless==branch);
        assert(relocation.target_kind==REL_SYM && !relocation.target_id && !relocation.addend);
        assert((relocation.type | (relocation.type_hi<<8))==(branch ? 282 : 283));
        assert(relocation.offset<job.code_len && code[relocation.offset/4]==(branch ? 0x14000000 : 0x94000000));
        if (shifted) {
            assert(branch && job.code_len==12 && relocation.offset==8);
            assert(code[0]==0xaa0103e0 && code[1]==0xaa0203e1);
        } else if (branch) assert(job.code_len==4 && !relocation.offset);
    };
    check(true);
    kinds[0]=TK_VOLATILE; check(false); kinds[0]=TK_INT_KW;
    kinds[2]=TK_ASM; check(false); kinds[2]=TK_IDENT;
    for (uint64_t flag:{uint64_t(CF_A64_NO_TAIL),uint64_t(CF_A64_OPT3),uint64_t(CF_A64_GNU)}) {
        e.compile_flags^=flag;
        check(false);
        e.compile_flags^=flag;
    }

    // Drop the leading and trailing long. Both copies must run before B,
    // and x1 must be consumed before the second copy overwrites it.
    e.num_params=8;
    for (auto& p:params) p.type_id=TID_I64;
    wrapper.members_count=callee.members_start=4;
    callee.base=TID_VOID;
    pair[3].r2=RSI;
    pair[4]={IR_MOV_MR64,RBP,RDX,0,0,word};
    pair[6]={IR_MOV_RM64,RAX,RBP,0,0,word};
    pair[16]={IR_JMP,0,0,0,0,17};
    auto projected=[&]() { return forward(19); };
    assert(projected()==pair+14 && moves.first==1 && moves.count==2);
    uint8_t tokens[]={
        TK_VOID,TK_IDENT,TK_LPAREN,TK_LONG,TK_IDENT,TK_COMMA,TK_LONG,TK_IDENT,TK_COMMA,
        TK_LONG,TK_IDENT,TK_COMMA,TK_LONG,TK_IDENT,TK_RPAREN,
        TK_LBRACE,TK_IDENT,TK_LPAREN,TK_IDENT,TK_COMMA,TK_IDENT,TK_RPAREN,TK_SEMI,TK_RBRACE
    };
    ts.d_kind=tokens;
    ts.total_tokens=sizeof(tokens);
    body=15;
    check(true,true);
    tokens[6]=TK_VOLATILE; check(false); tokens[6]=TK_LONG;
    tokens[3]=TK_IDENT; check(false); tokens[3]=TK_LONG; // opaque typedef
    tokens[16]=TK_ASM; check(false); tokens[16]=TK_IDENT;
    e.compile_flags|=CF_A64_NO_TAIL; check(false); e.compile_flags&=~CF_A64_NO_TAIL;
    auto refuses=[&](unsigned i, IrOp bad) {
        auto saved=pair[i];
        pair[i]=bad;
        assert(!projected());
        pair[i]=saved;
    };
    refuses(3,{IR_MOV_MR64,RBP,RDI,0,0,slot}); // gap
    refuses(4,{IR_MOV_MR64,RBP,RSI,0,0,word}); // duplicate
    refuses(4,{IR_MOV_MR64,RBP,RCX,0,0,word}); // gap after first input
    refuses(5,{IR_MOV_RM64,R12,RBP,0,0,16}); // stack parameter
    refuses(6,{IR_MOV_RM32,RAX,RBP,0,0,word}); // truncation
    refuses(7,{IR_MOV_MR64,RDI,RAX}); // external store
    refuses(11,{IR_MOV_MR64,RSP,R11,0,0,8}); // outgoing stack argument
    refuses(16,{IR_MOV_RI32,RAX,0,0,0,1}); // post-call work
    std::swap(pair[12].r2,pair[13].r2);
    assert(!projected());
    std::swap(pair[12].r2,pair[13].r2);
    params[4].type_id=TID_U64; assert(!projected()); params[4].type_id=TID_I64;
    params[1].type_id=params[4].type_id=TID_I32; assert(!projected());
    params[1].type_id=params[4].type_id=TID_I64;
    callee.base=TID_I64; assert(!projected()); callee.base=TID_VOID;
    wrapper.members_count=7; assert(!projected()); wrapper.members_count=4;
    assert(projected());
}
