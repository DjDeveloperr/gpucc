#pragma once

// Binary exponentiation with an unsigned exponent. Model the loop on
// arbitrary inputs to distinguish the conditional product from the
// unconditional square. The multiplication wraps modulo 2^64.
namespace a64_power {
enum Value : uint8_t {
    Unknown, Base, LowExponent, Exponent, Seed, Accumulator, One,
    Odd, NextExponent, Square, Product
};

struct Loop {
    const IrOp* ops;
    unsigned n;
    unsigned head, back, done, base, exponent, result, initial;

    __device__ unsigned skip(unsigned i) const {
        while (i<n && ops[i].op==IR_NOP) ++i;
        return i;
    }

    // Only promoted locals carry state across iterations. A 32-bit
    // parameter starts with an unspecified upper half in AAPCS64.
    __device__ bool start() {
        if (n<16 || n>80 || ops[0].op!=IR_PUSH || ops[0].r1!=RBP ||
            ops[1].op!=IR_MOV_RR64 || ops[1].r1!=RBP || ops[1].r2!=RSP ||
            ops[2].op!=IR_PROLOGUE_SUB_RSP) return false;
        for (unsigned i=0; i<n; ++i) {
            const IrOp& op=ops[i];
            if (op.flags & 0x30) return false;
            if (op.op==IR_JMP && op.imm<i) {
                if (back || op.imm<3) return false;
                head=op.imm;
                back=i;
            }
        }
        if (!back) return false;
        Value r[16]{};
        r[RDI]=Base;
        r[RSI]=LowExponent;
        for (unsigned i=3; i<head; ++i) {
            const IrOp& op=ops[i];
            if (op.op==IR_NOP) continue;
            unsigned a=op.r1, b=op.r2;
            if (a>=16 || b>=16 || a==RSP || a==RBP) return false;
            if (op.op==IR_MOV_RR64) r[a]=r[b];
            else if (op.op==IR_MOV_RR32 && (r[b]==LowExponent || r[b]==Exponent)) r[a]=Exponent;
            else if ((op.op==IR_MOV_RI64 || op.op==IR_MOV_RI32) &&
                     !initial && op.imm && op.imm<=65535) {
                initial=op.imm;
                r[a]=Seed;
            } else return false;
        }
        for (unsigned i=0; i<16; ++i) {
            if (i!=RBX && i<R12) continue;
            if (r[i]==Base) base=i;
            if (r[i]==Exponent) exponent=i;
            if (r[i]==Seed) result=i;
        }
        return base && exponent && result;
    }

    __device__ bool iteration(bool odd) {
        Value r[16]{};
        r[base]=Base;
        r[exponent]=Exponent;
        r[result]=Accumulator;
        unsigned tests=0;
        for (unsigned i=head; i<back; ++i) {
            const IrOp& op=ops[i];
            if (op.op==IR_NOP) continue;
            unsigned a=op.r1, b=op.r2;
            if (a>=16 || b>=16 || a==RBP || a==RSP) return false;
            Value& dst=r[a];
            Value src=r[b];
            if (op.op==IR_MOV_RR64) dst=src;
            else if (op.op==IR_MOV_RR32 && (src==Exponent || src==NextExponent || src==One)) dst=src;
            else if ((op.op==IR_MOV_RI64 || op.op==IR_MOV_RI32) && op.imm==1) dst=One;
            else if (op.op==IR_AND_RI32 && dst==Exponent && op.imm==1) dst=Odd;
            else if (op.op==IR_AND_RR32 && ((dst==Exponent && src==One) ||
                     (dst==One && src==Exponent))) dst=Odd;
            else if (op.op==IR_SHR_I64 && b==1 && dst==Exponent) dst=NextExponent;
            else if (op.op==IR_IMUL_RR64 && dst==Base && src==Base) dst=Square;
            else if (op.op==IR_IMUL_RR64 && ((dst==Base && src==Accumulator) ||
                     (dst==Accumulator && src==Base))) dst=Product;
            else if ((op.op==IR_TEST_RR64 || op.op==IR_TEST_RR32) && a==b) {
                i=skip(i+1);
                if (i>=back || ops[i].op!=IR_JCC || ops[i].r1!=CC_E ||
                    ops[i].imm<=i || ops[i].imm>=n) return false;
                if (!tests && dst==Exponent && ops[i].imm>back && r[result]==Accumulator)
                    done=ops[i].imm;
                else if (tests==1 && dst==Odd && ops[i].imm<=back) {
                    if (!odd) i=ops[i].imm-1;
                } else return false;
                ++tests;
            } else return false;
        }
        return tests==2 && r[base]==Square && r[exponent]==NextExponent &&
               r[result]==(odd ? Product : Accumulator);
    }

    __device__ bool match() {
        if (!start() || !iteration(false) || !iteration(true)) return false;
        unsigned i=skip(done);
        if (i>=n || ops[i].op!=IR_MOV_RR64 || ops[i].r1!=RAX || ops[i].r2!=result) return false;
        i=skip(i+1);
        if (i<n && ops[i].op==IR_JMP && ops[i].imm>i && ops[i].imm<n) i=skip(ops[i].imm);
        return i+1<n && ops[i].op==IR_LEAVE && ops[i+1].op==IR_RET;
    }
};

__device__ __noinline__ unsigned select(const IrOp* ops, unsigned n, uint32_t* code) {
    Loop loop{ops,n};
    if (!loop.match()) return 0;
    constexpr unsigned result=0, exponent=1, base=8, factor=9, zr=31;
    unsigned i=0;
    code[i++]=0x34000000 | 10u<<5 | exponent; // cbz w1,zero
    code[i++]=0xaa0003e0 | result<<16 | base;
    code[i++]=0x52800000 | loop.initial<<5 | result;
    unsigned head=i;
    code[i++]=0x7200001f | exponent<<5; // tst w1,#1
    code[i++]=0x53017c00 | exponent<<5 | exponent;
    code[i++]=0x9a801400 | zr<<16 | base<<5 | factor; // csinc factor,base,xzr,ne
    code[i++]=0x9b007c00 | base<<16 | base<<5 | base;
    code[i++]=0x9b007c00 | result<<16 | factor<<5 | result;
    unsigned back=(head-i)&0x7ffff;
    code[i++]=0x35000000 | back<<5 | exponent;
    code[i++]=0xd65f03c0;
    code[i++]=0x52800000 | loop.initial<<5 | result;
    return i;
}
} // namespace a64_power
