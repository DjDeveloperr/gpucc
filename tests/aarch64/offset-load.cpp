#include "emitter-test.hpp"
#include <cstdio>
#include <vector>

using Ops=std::vector<IrOp>;
constexpr uint64_t opt=CF_A64_OPT | CF_A64_OPT3;
constexpr uint64_t gnu=opt | CF_A64_GNU;

// Exercise both passes and check each IR position, including consumed ops.
static std::vector<uint32_t> lower(const Ops& ops, uint64_t flags=gnu) {
    IrFuncMeta fm{};
    fm.ir_len=ops.size();
    std::vector<uint32_t> offsets(fm.ir_len), words;
    for (int pass=0;pass<2;++pass) {
        A64Emitter a{};
        a.entry(flags,false);
        if (pass) a.code=words.data();
        for (unsigned i=0;i<fm.ir_len;++i) {
            if (pass) assert(offsets[i]==a.pos);
            else offsets[i]=a.pos;
            a.lower(ops[i],fm.ir_len-i,fm,offsets.data());
            assert(!a.error);
        }
        assert(!a.folded_load_ops && !a.pending_cb);
        if (pass) assert(a.pos==words.size());
        else words.resize(a.pos);
    }
    return words;
}

static void emit(const char* name, const Ops& ops, unsigned size) {
    auto words=lower(ops);
    assert(words.size()==size);
    std::printf(".section .text.%s,\"ax\"\n.global %s\n%s:\n",name,name,name);
    for (uint32_t word: words) std::printf(".inst 0x%08x\n",word);
}

int main() {
    // Use x0 for both base and result to compare the exact load with GCC.
    auto load=[](uint8_t k, int adjustment, int offset=0) -> Ops {
        return {{IR_ADD_RI64,RDI,0,0,0,uint64_t(adjustment)},
                {k,RDI,RDI,0,0,uint64_t(offset)}, {IR_MOV_RR64,RAX,RDI}, {IR_RET}};
    };
    emit("u64",load(IR_MOV_RM64,8),4);
    emit("u32",load(IR_MOV_RM32,20,-4),4);
    emit("s32",load(IR_MOVSXD_RM,12),4);
    emit("u16",load(IR_MOVZX_RM16,6),4);
    emit("s16",load(IR_MOVSX_RM16,8,2),4);
    emit("u8",load(IR_MOVZX_RM8,7),4);
    emit("s8",load(IR_MOVSX_RM8,5),4);
    emit("last",load(IR_MOV_RM64,32760),4);
    // An unaligned byte displacement can use LDUR even for a wide load.
    auto unaligned=lower(load(IR_MOV_RM64,255));
    assert(unaligned.size()==4 && unaligned[0]==0xf84ff000);
    auto negative=load(IR_MOV_RM64,256);
    negative[0].op=IR_SUB_RI64;
    emit("negative",negative,4);

    // Promoted pointer, dependent dereference, and a zero branch over the
    // second load. The first two folds consume three and two ops respectively.
    Ops chain={{IR_MOV_RR64,RAX,RDI}, {IR_ADD_RI64,RAX,0,0,0,8},
               {IR_MOV_RM64,RAX,RAX}, {IR_TEST_RR64,RAX,RAX}, {IR_JCC,CC_E,0,0,0,7},
               {IR_ADD_RI64,RAX,0,0,0,16}, {IR_MOV_RM64,RAX,RAX}, {IR_RET,0,0,1}};
    emit("chain",chain,5);
    Ops copy={{IR_MOV_RR64,RAX,RSI}, {IR_MOV_RM64,RAX,RAX}, {IR_NOP}, {IR_RET}};
    emit("copy",copy,3);
    // A branch to the adjustment can use the pair but must bypass the copy.
    Ops entry={{IR_MOV_RR64,RAX,RDI}, {IR_TEST_RR64,RDX,RDX}, {IR_JCC,CC_E,0,0,0,4},
               {IR_MOV_RR64,RAX,RSI}, {IR_ADD_RI64,RAX,0,1,0,8},
               {IR_MOV_RM64,RAX,RAX}, {IR_RET}};
    emit("entry",entry,6);

    auto unchanged=[](const Ops& test) { assert(lower(test)==lower(test,opt)); };
    auto good=load(IR_MOV_RM64,8);
    assert(lower(good,gnu|CF_A64_COFF)==lower(good,opt));
    assert(lower(good,gnu|CF_STRICT_ALIGN)==lower(good,opt|CF_STRICT_ALIGN));
    assert(lower(good,CF_A64_GNU)==lower(good,0));
    unchanged(load(IR_MOV_RM64,32768));
    unchanged(load(IR_MOV_RM64,257));
    unchanged(load(IR_MOV_RM64,-257));
    unchanged(load(IR_MOV_RM64,INT32_MAX,INT32_MAX));
    unchanged(load(IR_MOVZX_RM8,4096));
    auto segmented=good;
    segmented[1].flags=0x10;
    A64Emitter a{};
    a.entry(gnu,false);
    IrFuncMeta fm{0,4};
    a.lower(segmented[0],4,fm,nullptr);
    assert(!a.folded_load_ops);
    a.lower(segmented[1],3,fm,nullptr);
    assert(a.error==-102);
    auto reject=[&](unsigned i, IrOp other) {
        auto bad=good;
        bad[i]=other;
        unchanged(bad);
    };
    reject(0,{IR_ADD_RI32,RDI,0,0,0,8});
    reject(1,{IR_MOV_RM64,RDI,RDI,1});
    reject(1,{IR_MOV_RM64,RAX,RDI});
    reject(1,{IR_MOV_RM64,RDI,RSI});
    reject(1,{IR_MOV_MR64,RDI,RDI});
    reject(1,{IR_ASM_BARRIER});
    reject(2,{IR_SETCC,CC_B,RAX});
    reject(2,{IR_JCC,CC_E,0,0,0,3});
    reject(2,{IR_JMP,0,0,1,0,2});
    copy[0].op=IR_MOV_RR32;
    unchanged(copy);
    unchanged({{IR_ADD_RI64,RSP,0,0,0,8}, {IR_MOV_RM64,RSP,RSP}, {IR_NOP}, {IR_RET}});
    unchanged({{IR_ADD_RI64,RDI,0,0,0,8}, {IR_MOV_RM64,RDI,RDI}, {IR_RET}});
    unchanged({{IR_NOP},{IR_NOP},{IR_MOV_RR64,RAX,RDI},{IR_ADD_RI64,RAX}});
}
