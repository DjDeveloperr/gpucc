#pragma once

namespace a64_offset_load {
__device__ inline unsigned opcode(unsigned k) {
    const uint32_t ops[] = {0xf8400000,0xb8400000,0xb8800000,0x38800000,
                            0x38400000,0x78800000,0x78400000};
    return ops[k-IR_MOV_RM64];
}

// A pointer copy and/or constant adjustment followed by a destructive
// dereference. The load replaces the temporary in full (including W writes),
// so the incoming base can be used directly. Keep the access at its original
// width and reject any alternate entry into the consumed instructions.
template<class Emitter>
__device__ __noinline__ bool fold(Emitter& a, const IrOp* ops, unsigned n, unsigned i) {
    const IrOp& first=ops[i];
    unsigned tmp=first.r1;
    bool copy=first.op==IR_MOV_RR64;
    unsigned base=Emitter::reg(copy ? first.r2 : tmp), dst=Emitter::reg(tmp);
    if (base==31 || dst==31 || tmp==RSP || tmp==RBP) return false;
    unsigned j=i+copy;
    if (j>=n) return false;
    const IrOp& step=ops[j];
    bool adjust=step.op==IR_ADD_RI64 || step.op==IR_SUB_RI64;
    int64_t disp=0;
    if (!copy && !adjust) return false;
    if (adjust) {
        if (step.r1!=tmp || (copy && step.flags) || j+1>=n) return false;
        ++j;
        disp=int32_t(step.imm);
        if (step.op==IR_SUB_RI64) disp=-disp;
    }
    const IrOp& load=ops[j];
    if (load.op<IR_MOV_RM64 || load.op>IR_MOVZX_RM16 || load.flags ||
        load.r1!=tmp || load.r2!=tmp) return false;

    // Both IR immediates are signed 32-bit byte offsets. Add them before
    // narrowing, then prefer LDR's scaled imm12 to LDUR's signed imm9.
    disp+=int32_t(load.imm);
    unsigned word=opcode(load.op), shift=word>>30;
    if (disp>=0 && disp<(4096<<shift) && !(disp & ((1u<<shift)-1)))
        word|=(1u<<24) | (unsigned(disp)>>shift)<<10;
    else if (disp>=-256 && disp<=255)
        word|=(unsigned(disp)&511)<<12;
    else return false;
    if (adjust) {
        if (!Emitter::flags_dead(ops,n,j+1)) return false;
        // Preserve the emitter's linear condition-code bookkeeping.
        a.fp_cmp=false;
        a.add_flags=step.op==IR_ADD_RI64;
    }
    a.emit(word | base<<5 | dst);
    a.folded_load_ops=j-i;
    return true;
}
} // namespace a64_offset_load
