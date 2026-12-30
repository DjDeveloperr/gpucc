#include "emitter-test.hpp"
#include <cstdio>
#include <vector>

using Ops = std::vector<IrOp>;
constexpr uint64_t gnu = CF_A64_OPT | CF_A64_OPT3 | CF_A64_GNU;

// Exercise both passes, including the branch layout used for large functions.
static std::vector<uint32_t> lower(const Ops& ops, uint64_t flags=gnu) {
    IrFuncMeta fm{};
    fm.ir_len=ops.size();
    std::vector<uint32_t> offsets(fm.ir_len);
    A64Emitter a{};
    a.entry(flags,false);
    for (unsigned i=0; i<fm.ir_len; ++i) {
        offsets[i]=a.pos;
        a.lower(ops[i],fm.ir_len-i,fm,offsets.data());
        assert(!a.error);
    }
    if (a.pos >= (1u<<18)) a.relax(ops.data(),fm.ir_len,offsets.data());
    std::vector<uint32_t> words(a.pos);
    a={};
    a.entry(flags,false);
    a.code=words.data();
    for (unsigned i=0; i<fm.ir_len; ++i) {
        assert(a.pos==offsets[i]);
        a.lower(ops[i],fm.ir_len-i,fm,offsets.data());
        assert(!a.error);
    }
    assert(a.pos==words.size() && !a.pending_cb);
    return words;
}

static void emit(const char* name, const Ops& ops) {
    std::printf(".global %s\n%s:\n",name,name);
    for (auto word: lower(ops)) std::printf(".inst 0x%08x\n",word);
}

int main() {
    // Nonzero range guard with a shared return, as produced for void
    // early returns. Use distinct results here to check both paths.
    Ops test={{IR_MOV_RR64,RAX,RSI}, {IR_TEST_RR64,RAX,RAX}, {IR_JCC,CC_NE,0,0,0,4},
              {IR_JMP,0,0,0,0,5}, {IR_MOV_RI64,RAX,0,1,0,7}, {IR_RET,0,0,1}};
    emit("guard64",test);
    auto original=lower(test,CF_A64_OPT | CF_A64_OPT3);
    assert(original.size()==7 && lower(test).size()==6);
    assert(lower(test,gnu | CF_A64_COFF)==original);
    assert(lower(test,CF_A64_GNU)==original);
    test[1]={IR_TEST_RR32,RAX,RAX};
    emit("guard32",test);

    // A promoted comparison with two NOPs left by compare/setcc fusion.
    Ops cmp={{IR_CMP_RI32,RSI,0,4}, {IR_NOP}, {IR_NOP}, {IR_JCC,CC_E,0,0,0,6},
             {IR_MOV_RI32,RAX,0,0,0,7}, {IR_RET}, {IR_MOV_RI32,RAX,0,1,0,3}, {IR_RET}};
    emit("equal32",cmp);
    assert(lower(cmp).size()==7);
    auto reject=[&](unsigned i, IrOp other) {
        Ops bad=cmp;
        bad[i]=other;
        assert(lower(bad)==lower(bad,CF_A64_OPT | CF_A64_OPT3));
    };
    reject(0,{IR_CMP_RI32,RSI,0,0,0,1});
    reject(0,{IR_TEST_RR64,RDI,RSI});
    reject(1,{IR_NOP,0,0,1});
    reject(2,{IR_ASM_BARRIER});
    reject(3,{IR_JCC,CC_E,0,1,0,6});
    reject(3,{IR_JCC,CC_B,0,0,0,6});
    reject(4,{IR_SETCC,CC_E,RAX});
    reject(5,{IR_JCC,CC_NE,0,0,0,6});
    reject(6,{IR_SETCC,CC_NE,RAX,1});
    reject(6,{IR_A64_SYSTEM,0,0,1,0,0xd503201f});
    reject(6,{IR_JMP,0,0,1,0,6});

    // A second flag producer kills the first test on the fallthrough.
    // A nonzero compare must still emit a regular B.cond after CBZ.
    Ops mixed={{IR_TEST_RR32,RSI,RSI}, {IR_JCC,CC_E,0,0,0,5},
               {IR_CMP_RI32,RSI,0,0,0,1}, {IR_JCC,CC_NE,0,0,0,5},
               {IR_MOV_RR64,RAX,RSI}, {IR_RET,0,0,1}};
    auto branches=lower(mixed);
    assert(branches[0]==0x34000081 && branches[2]==0x54000041);

    Ops loop={{IR_MOV_RR64,RAX,RSI}, {IR_SUB_RI64,RAX,0,1,0,1},
              {IR_CMP_RI64,RAX}, {IR_JCC,CC_NE,0,0,0,1}, {IR_RET}};
    emit("countdown",loop);

    // At +2^18 words CBZ must become CBNZ over B. The extra word also
    // moves the destination. At -2^18 the short encoding still fits.
    constexpr unsigned reach=1u<<18;
    Ops far(reach+1,{IR_MOV_RR64,RAX,RSI});
    far[0]={IR_TEST_RR64,RAX,RAX};
    far[1]={IR_JCC,CC_E,0,0,0,reach};
    far[2]={IR_RET};
    far.back()={IR_RET,0,0,1};
    auto words=lower(far);
    assert(words[0]==0xb5000048 && words[1]==(0x14000000u | reach));
    far[2]={IR_ADD_RI64,RAX,0,0,0,1};
    assert(lower(far)[0]==(0xb4000008u | (reach-1)<<5));

    far.assign(reach+3,{IR_MOV_RR64,RAX,RSI});
    far[0]={IR_ADD_RI64,RAX,0,1,0,1};
    far[reach]={IR_TEST_RR32,RSI,RSI};
    far[reach+1]={IR_JCC,CC_NE,0,0,0,0};
    far.back()={IR_RET};
    assert(lower(far)[reach]==0x35800001);
    far[1]={IR_RET};
    words=lower(far);
    assert(words[reach+1]==0x34000041 && words[reach+2]==(0x14000000u | (0x4000000-reach-2)));
}
