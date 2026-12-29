#pragma once

// Unsigned shift-and-subtract loops, including binary integer square root.
// Match the data flow of both paths around the conditional update, without
// relying on the names of helpers, local variables or physical registers.
// The count summary used to initialize the bit must have been proved for
// every nonzero input. The early exit excludes zero.
namespace a64_digit {
enum Value : uint8_t {
    Unknown, Input, Zero, One, HighIndex, EvenIndex, Bit, Accumulator,
    Trial, Shifted, Remainder, Accepted, NextBit
};

struct Loop {
    const IrOp* ops;
    unsigned n;
    unsigned x, m, y, limit, digit_shift, step;

    __device__ unsigned skip(unsigned i) const {
        while (i<n && ops[i].op==IR_NOP) ++i;
        return i;
    }

    __device__ unsigned returned(unsigned i) const {
        i=skip(i);
        if (i>=n || ops[i].op!=IR_MOV_RR64 || ops[i].r1!=RAX) return 16;
        unsigned src=ops[i].r2;
        i=skip(i+1);
        if (i<n && ops[i].op==IR_JMP && ops[i].imm>i && ops[i].imm<n) i=skip(ops[i].imm);
        return i+1<n && ops[i].op==IR_LEAVE && ops[i+1].op==IR_RET ? src : 16;
    }

    // Model a fresh iteration with only the three loop-carried registers
    // known. Check that the back edge restores exactly those invariants.
    __device__ bool iteration(unsigned head, unsigned start, bool accept) {
        Value r[16]{};
        r[x]=Input;
        r[y]=Accumulator;
        r[m]=Bit;
        bool tested=false;
        unsigned shift=0, stride=0;
        for (unsigned i=start; i<n; ++i) {
            const IrOp& op=ops[i];
            if (op.op==IR_NOP) continue;
            unsigned a=op.r1, b=op.r2;
            if (op.op==IR_JMP) {
                if (op.imm!=head || !tested || !shift || !stride || r[m]!=NextBit ||
                    r[x]!=(accept ? Remainder : Input) || r[y]!=(accept ? Accepted : Shifted))
                    return false;
                if (accept) return digit_shift==shift && step==stride;
                digit_shift=shift;
                step=stride;
                return true;
            }
            if (a>=16 || a==RBP || a==RSP) return false;
            Value& dst=r[a];
            if (op.op==IR_SHR_I64) {
                if (!b || b>=64) return false;
                if (dst==Accumulator && !shift) { shift=b; dst=Shifted; }
                else if (dst==Bit && !stride) { stride=b; dst=NextBit; }
                else return false;
                continue;
            }
            if (b>=16) return false;
            Value src=r[b];
            if (op.op==IR_MOV_RR64) dst=src;
            else if (op.op==IR_ADD_RR64 && (src==Bit || dst==Bit)) {
                Value other=src==Bit ? dst : src;
                if (other==Accumulator) dst=Trial;
                else if (other==Shifted) dst=Accepted;
                else return false;
            } else if (op.op==IR_SUB_RR64 && dst==Input && src==Trial) dst=Remainder;
            else if (op.op==IR_CMP_RR64 && dst==Input && src==Trial && !tested) {
                i=skip(i+1);
                if (i>=n || ops[i].op!=IR_JCC || ops[i].r1!=CC_B ||
                    ops[i].imm<=i || ops[i].imm>=n) return false;
                tested=true;
                if (!accept) i=ops[i].imm-1;
            } else return false;
        }
        return false;
    }

    __device__ __noinline__ bool match(const a64_count::Summary* known, unsigned count) {
        if (n<20 || n>128 || ops[0].op!=IR_PUSH || ops[0].r1!=RBP ||
            ops[1].op!=IR_MOV_RR64 || ops[1].r1!=RBP || ops[1].r2!=RSP ||
            ops[2].op!=IR_PROLOGUE_SUB_RSP) return false;
        for (unsigned i=0; i<n; ++i) if (ops[i].flags & 0x30) return false;
        Value r[16]{};
        r[RDI]=Input;
        bool guarded=false;
        for (unsigned i=3; i<n; ++i) {
            const IrOp& op=ops[i];
            if (op.op==IR_NOP) continue;
            unsigned a=op.r1, b=op.r2;
            if (a>=16 || b>=16 || a==RSP || a==RBP) return false;
            Value& dst=r[a];
            if (op.op==IR_CMP_RI64) {
                unsigned branch=skip(i+1);
                if (branch>=n || ops[branch].op!=IR_JCC || ops[branch].imm<=branch ||
                    ops[branch].imm>=n) return false;
                unsigned target=ops[branch].imm;
                if (!guarded) {
                    if (dst!=Input || op.imm>4094 || ops[branch].r1!=CC_A ||
                        returned(branch+1)!=a) return false;
                    x=a;
                    limit=op.imm+1;
                    guarded=true;
                    i=target-1;
                    continue;
                }
                if (dst!=Bit || op.imm || ops[branch].r1!=CC_E) return false;
                m=a;
                y=returned(target);
                if (y>=16 || r[y]!=Zero || r[x]!=Input) return false;
                unsigned head=i;
                while (head && ops[head-1].op==IR_NOP) --head;
                return iteration(head,branch+1,false) && iteration(head,branch+1,true);
            }
            if (op.op==IR_MOV_RR64 && a==R11 && b==RSP && guarded && i+6<n) {
                const IrOp* c=ops+i;
                if (c[1].op!=IR_SUB_RI64 || c[1].r1!=RSP || c[1].imm!=16 ||
                    c[2].op!=IR_AND_RI64 || c[2].r1!=RSP || (int)c[2].imm!=-16 ||
                    c[3].op!=IR_MOV_MR64 || c[3].r1!=RSP || c[3].r2!=R11 || c[3].imm ||
                    c[4].op!=IR_MOV_RR64 || c[4].r1!=RDI || c[4].r2>=16 ||
                    c[4].r2==R11 || r[c[4].r2]!=Input || c[5].op!=IR_CALL_SYM || c[5].aux ||
                    c[6].op!=IR_MOV_RM64 || c[6].r1!=RSP || c[6].r2!=RSP || c[6].imm) return false;
                unsigned j=0;
                while (j<count && known[j].sym!=c[5].imm) ++j;
                if (j==count || known[j].input_bits!=64 || known[j].nonzero.kind!=a64_count::Leading ||
                    known[j].nonzero.bits!=64 || !known[j].nonzero.negative ||
                    known[j].nonzero.bias!=63) return false;
                for (unsigned k=0; k<16; ++k) if (k!=RBX && k<R12) r[k]=Unknown;
                r[RAX]=HighIndex;
                i+=6;
            } else if (op.op==IR_MOV_RR64) dst=r[b];
            else if (op.op==IR_MOV_RR32 && r[b]==HighIndex) dst=HighIndex;
            else if (op.op==IR_XOR_RR32 && a==b) dst=Zero;
            else if ((op.op==IR_MOV_RI64 || op.op==IR_MOV_RI32) && op.imm<=1)
                dst=op.imm ? One : Zero;
            else if (op.op==IR_AND_RI64 && dst==HighIndex && (int)op.imm==-2) dst=EvenIndex;
            else if (op.op==IR_SHL_CL64 && dst==One && r[RCX]==EvenIndex) dst=Bit;
            else return false;
        }
        return false;
    }
};
} // namespace a64_digit
