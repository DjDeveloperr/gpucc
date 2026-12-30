#include "ir-test.hpp"
#include <cstdio>
#include <vector>
uint64_t decl_fnv1a_cstr(const char*);
#include "gpu_a64_predicate.cuh"

static void check_publication() {
    uint8_t k[]={TK_SEMI,TK_BOOL,TK_IDENT,TK_LPAREN,TK_ENUM,TK_IDENT,TK_IDENT,TK_RPAREN,TK_SEMI,
                 TK_BOOL,TK_IDENT,TK_LPAREN,TK_ENUM,TK_IDENT,TK_IDENT,TK_RPAREN,TK_LBRACE};
    uint64_t v[sizeof(k)]{};
    uint32_t offsets[sizeof(k)]{};
    v[2]=v[10]=123; v[5]=v[13]=456; v[6]=1; v[14]=2;
    offsets[2]=42;
    TokenStreamSoA ts{};
    ts.d_kind=k; ts.d_val=v; ts.d_off=offsets; ts.total_tokens=sizeof(k);
    SymRec sym{};
    sym.kind=SYM_FUNC; sym.section=SEC_TEXT; sym.linkage=LINK_GLOBAL; sym.is_defined=1;
    sym.name_hash=123; sym.name_off=42; sym.prior_declaration=1;
    TuEnv e{};
    e.num_syms=1; e.syms=&sym;
    FuncJob job{}; job.body_start=16;
    auto check=[&](bool ok) { assert(a64_predicate::publishable(e,ts,{},job)==ok); };
    check(false);
    sym.elf_visibility=3; check(true);
    e.compile_flags=CF_VIS_HIDDEN;
    sym.elf_visibility=1; check(false);
    sym.elf_visibility=0; check(true);
    sym.is_weak=1; check(false); sym.is_weak=0;
    sym.is_alias=1; check(false); sym.is_alias=0;
    sym.asm_name_len=1; check(false); sym.asm_name_len=0;
    sym.name_off=10; check(false); sym.name_off=42;
    k[0]=TK_ATTRIBUTE; check(false); k[0]=TK_SEMI;
    k[8]=TK_ATTRIBUTE; check(false); k[8]=TK_SEMI;
    v[5]=100; check(false); v[5]=456;
    e.compile_flags=0; sym.linkage=LINK_STATIC; check(true);
    sym.prior_declaration=0; check(true);
}

static std::vector<IrOp> guard_ops() {
    return {{IR_JCC,CC_NE,0,0,0,15}, // the earlier operand can short-circuit
            {IR_MOV_RR64,R11,RSP},{IR_SUB_RI64,RSP,0,0,0,16},
            {IR_AND_RI64,RSP,0,0,0,uint64_t(-16)},{IR_MOV_MR64,RSP,R11},
            {IR_MOV_RM64,RDI,RBP,0,0,uint64_t(-24)},{IR_CALL_SYM,0,0,0,0,12},
            {IR_MOV_RM64,RSP,RSP},{IR_MOVZX_RR8,RAX,RAX},
            {IR_TEST_RR64,RAX,RAX},{IR_SETCC,CC_E,RAX},{IR_TEST_RR64,RAX,RAX},
            {IR_JCC,CC_NE,0,0,0,15},{IR_MOV_RI32,RAX},{IR_JMP,0,0,0,0,16},
            {IR_MOV_RI32,RAX,0,0,0,1},{IR_TEST_RR64,RAX,RAX}};
}

static void check_guards() {
    a64_predicate::Guard guards[]={{10,8},{12,0x7defull<<5}};
    auto original=guard_ops();
    auto reject=[&](std::vector<IrOp> ops,unsigned n) {
        auto saved=ops;
        a64_predicate::replace_guards(ops.data(),n,guards,2);
        assert(!memcmp(ops.data(),saved.data(),ops.size()*sizeof(IrOp)));
    };
    unsigned n=original.size();
    for (unsigned i=0;i<n;++i) reject(original,i);
    for (unsigned i=1;i<n;++i) {
        auto ops=original;
        ops[i].aux=1; reject(ops,n);
        ops[i].aux=0; ops[i].flags=16; reject(ops,n);
        ops[i]={IR_CALL_R64,RAX}; reject(ops,n);
    }
    for (unsigned j=2;j<=12;++j) {
        for (auto op:{IR_JMP,IR_JCC,IR_A64_JUMP_LABEL}) {
            auto ops=original; ops[0]={op,0,0,0,0,j}; reject(ops,n);
        }
    }
    for (auto i:{5,6,12,14}) {
        auto ops=original; ++ops[i].imm; reject(ops,n);
    }
    auto run=[&](uint64_t mask) {
        auto ops=original;
        guards[1].set=mask;
        a64_predicate::replace_guards(ops.data(),n,guards,2);
        assert(ops[1].op==IR_MOV_RM64 && ops[1].imm==uint64_t(-24));
        assert(!memcmp(ops.data()+13,original.data()+13,4*sizeof(IrOp)));
        auto check=[&](unsigned input) {
            uint64_t r[16]{};
            bool above=false,zero=false;
            for (unsigned j=1;j<13;++j) {
                auto o=ops[j];
                auto& d=r[o.r1];
                switch (o.op) {
                    case IR_NOP: break;
                    case IR_MOV_RM64: d=input|0xbadc0ffe00000000ull; break;
                    case IR_MOV_RR64: d=r[o.r2]; break;
                    case IR_MOV_RI64: d=o.imm; break;
                    case IR_SUB_RI32: d=unsigned(d-o.imm); break;
                    case IR_CMP_RI32: above=unsigned(d)>o.imm; break;
                    case IR_SHR_CL64: d>>=r[RCX]&63; break;
                    case IR_AND_RI32: d=unsigned(d&o.imm); break;
                    case IR_TEST_RR32: zero=!unsigned(d&r[o.r2]); break;
                    case IR_JCC:
                        assert(o.r1==CC_A || o.r1==CC_E);
                        if (!(o.r1==CC_A ? above : zero)) break;
                        [[fallthrough]];
                    case IR_JMP: assert(o.imm==15); return false;
                    default: assert(false);
                }
            }
            return true;
        };
        for (unsigned i=0;i<256;++i) assert(check(i)==(i<64 && ((mask>>i)&1)));
        assert(!check(~0u) && !check(0x80000000u));
    };
    for (uint64_t mask:std::vector<uint64_t>{0,1,1ull<<63,UINT64_MAX,0x1full<<15,
                                            0x7defull<<5,0x8000000000000001ull}) run(mask);
    uint64_t bits=1;
    for (unsigned i=0;i<1024;++i) {
        bits=bits*6364136223846793005ull+1;
        run(bits);
    }
}

int main() {
    check_publication();
    check_guards();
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
