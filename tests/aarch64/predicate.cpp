#include "ir-test.hpp"
#include <cstdio>
#include <vector>
uint64_t decl_fnv1a_cstr(const char*);
#include "gpu_a64_predicate.cuh"

int main() {
    constexpr uint64_t x=uint64_t(-8), y=uint64_t(-16), arg=uint64_t(-24);
    std::vector<IrOp> ops{
        {IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},{IR_PROLOGUE_SUB_RSP,RSP,0,0,0,32},
        {IR_MOV_MR32,RBP,RDI,0,0,x},{IR_MOV_RM32,RAX,RBP,0,0,x},{IR_MOV_MR64,RBP,RAX,0,0,y},
        {IR_MOV_RI64,RAX,0,0,0,8},{IR_MOV_RR32,RAX,RAX},{IR_MOV_MR64,RBP,RAX,0,0,arg},
        {IR_MOV_RR64,R11,RSP},{IR_SUB_RI64,RSP,0,0,0,16},{IR_AND_RI64,RSP,0,0,0,y},
        {IR_MOV_MR64,RSP,R11},{IR_MOV_RM64,RDI,RBP,0,0,y},{IR_MOV_RM64,RSI,RBP,0,0,arg},
        {IR_CALL_SYM,0,0,0,0,1},{IR_MOV_RM64,RSP,RSP},{IR_MOVZX_RR8,RAX,RAX},
        {IR_JMP,0,0,0,0,19},{IR_LEAVE},{IR_RET}
    };
    unsigned helper=ops.size();
    ops.insert(ops.end(),{
        {IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},{IR_PROLOGUE_SUB_RSP,RSP,0,0,0,16},
        {IR_MOV_MR32,RBP,RDI,0,0,x},{IR_MOV_MR32,RBP,RSI,0,0,y},{IR_MOV_RI32,RAX}
    });
    uint64_t members=0;
    for (unsigned i=0;i<64;++i) {
        unsigned flags=(i*37u)^13u;
        if (flags&8) members|=1ull<<i;
        ops.insert(ops.end(),{
            {IR_PUSH,RAX},{IR_MOV_RM32,RAX,RBP,0,0,x},{IR_CMP_RI32,RAX,0,0,0,i},
            {IR_SETCC,CC_E,RAX},{IR_PUSH,RAX},{IR_MOV_RI32,RAX,0,0,0,flags},
            {IR_OR_RI32,RAX,0,0,0,4},{IR_MOVSXD_RR,RAX,RAX},
            {IR_MOV_RR64,RCX,RAX},{IR_MOV_RM32,RAX,RBP,0,0,y},{IR_AND_RR32,RAX,RCX},
            {IR_CMP_RI32,RAX},{IR_SETCC,CC_NE,RAX},{IR_POP,RCX},{IR_AND_RR32,RAX,RCX},
            {IR_MOVSXD_RR,RAX,RAX},{IR_POP,RCX},{IR_OR_RR32,RAX,RCX},{IR_MOVSXD_RR,RAX,RAX}
        });
    }
    ops.insert(ops.end(),{{IR_TEST_RR64,RAX,RAX},{IR_SETCC,CC_NE,RAX},
                          {IR_JMP,0,0,0,0,ops.size()-helper+3},{IR_LEAVE},{IR_RET}});
    unsigned length=ops.size()-helper;
    TuEnv e{};
    TypeRec types[20]{};
    FuncParamRec params[3]{};
    SymRec symbols[2]{};
    e.types=types; e.max_types=20;
    tu_init_builtin_types(e);
    e.num_types=20;
    e.params=params; e.num_params=3;
    e.syms=symbols; e.num_syms=2;
    for (auto& param:params) param.type_id=TID_U32;
    auto& fn=types[18];
    fn.kind=TY_FUNC; fn.base=TID_BOOL; fn.members_count=1;
    types[19]=fn; types[19].members_start=1; types[19].members_count=2;
    auto& sym=symbols[1];
    sym.type_id=19; sym.kind=SYM_FUNC; sym.linkage=LINK_STATIC; sym.is_defined=1;
    uint8_t tokens[]={TK_LPAREN,TK_ENUM,TK_IDENT,TK_IDENT,TK_RPAREN,TK_LBRACE,
                      TK_RETURN,TK_IDENT,TK_SEMI,TK_RBRACE,
                      TK_LPAREN,TK_ENUM,TK_IDENT,TK_IDENT,TK_COMMA,TK_UNSIGNED,TK_IDENT,TK_RPAREN,
                      TK_LBRACE,TK_RETURN,TK_IDENT,TK_SEMI,TK_RBRACE};
    TokenStreamSoA ts{};
    ts.d_kind=tokens; ts.total_tokens=sizeof(tokens);
    TuDesc tu{}; tu.func_count=2;
    FuncJob jobs[2]{};
    jobs[0].type_id=18; jobs[0].body_start=5; jobs[0].body_end=9;
    jobs[1].type_id=19; jobs[1].body_start=18; jobs[1].body_end=22;
    jobs[1].sym_id=1; jobs[1].func_flags=1;
    auto check=[&](bool expected,unsigned n) {
        IrFuncMeta meta[]={{0,helper},{helper,n}};
        auto ir=ops;
        assert(a64_predicate::fold(e,ts,tu,jobs,ir.data(),meta,0)==expected);
        if (expected) {
            assert(meta[0].ir_len==1 && ir[0].op==IR_A64_MEMBERSHIP && ir[0].imm==members);
            ir[0]=ops[0];
        } else assert(meta[0].ir_len==helper);
        assert(meta[1].ir_len==n && !memcmp(ops.data(),ir.data(),ir.size()*sizeof(IrOp)));
    };
    check(true,length);
    for (unsigned i=0;i<length;++i) check(false,i);
    for (auto& op:ops) {
        auto saved=op;
        op.flags=16; check(false,length);
        op={IR_CALL_R64,RAX}; check(false,length);
        op=saved;
    }
    auto reject=[&](unsigned i,IrOp op) {
        auto saved=ops[i]; ops[i]=op; check(false,length); ops[i]=saved;
    };
    reject(8,{IR_MOV_MR64,RBP,RAX,0,0,y}); // overlapping temporary
    reject(13,{IR_MOV_RM64,RDI,RBP,0,0,arg}); // swapped input
    reject(15,{IR_CALL_SYM,0,0,0,1,1});
    reject(helper+4,{IR_MOV_MR32,RBP,RSI,0,0,x});
    reject(helper+6,{IR_POP,RCX});
    reject(helper+8,{IR_CMP_RI32,RAX,0,0,0,64});
    reject(helper+9,{IR_SETCC,CC_NE,RAX});
    reject(helper+10,{IR_INLINE_ASM});
    reject(helper+11,{IR_A64_GUARD_CHECK});
    reject(helper+12,{IR_MOV_RM32,RAX,RDI});
    sym.is_weak=1; check(false,length); sym.is_weak=0;
    sym.linkage=LINK_GLOBAL; check(false,length); sym.linkage=LINK_STATIC;
    types[19].is_variadic=1; check(false,length); types[19].is_variadic=0;
    tokens[15]=TK_IDENT; check(false,length); tokens[15]=TK_UNSIGNED;
    tokens[20]=TK_VOLATILE; check(false,length); tokens[20]=TK_IDENT;
    jobs[1].error_code=-1; check(false,length); jobs[1].error_code=0;
    check(true,length);

    // Exercise the real selection code independently of the matcher.
    uint64_t masks[]={0,1,1ull<<63,UINT64_MAX,0x1f0,0x5508,0x8001,0x10001,
                      0x8000000000000001ull,0x8200801000200000ull,members};
    puts(".text");
    for (unsigned k=0;k<sizeof(masks)/sizeof(*masks);++k) {
        uint32_t words[20]{};
        unsigned n=a64_predicate::select(masks[k],words);
        assert(n && n<20);
        printf(".global pred%u\npred%u:\n",k,k);
        for (unsigned i=0;i<n;++i) printf(".inst 0x%08x\n",words[i]);
        puts("ret");
    }
    puts(".data\n.balign 8\n.global cases\ncases:");
    for (unsigned k=0;k<sizeof(masks)/sizeof(*masks);++k)
        printf(".quad pred%u, 0x%llx\n",k,(unsigned long long)masks[k]);
    puts(".quad 0,0");
}
