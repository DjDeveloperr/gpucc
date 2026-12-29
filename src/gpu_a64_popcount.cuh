#pragma once

// Recognize horizontal bit sums over an unsigned input. Each state
// describes the values in all lanes, not a sampled result. Only admit
// pure register operations and balanced expression stack traffic.
namespace a64_popcount {
enum Kind : uint8_t {
    Unknown, Input, Shift1, Odd, Pairs, Shift2, Low, High, Nibbles,
    Shift4, Sum4, Bytes, Shift8, Sum8, Product, Result, Literal
};
struct Value {
    Kind kind;
    unsigned bits;
    uint64_t literal;
    bool clean;
};

__device__ inline uint64_t repeat(unsigned width, unsigned group, unsigned ones) {
    uint64_t v=(1ull<<ones)-1;
    for (unsigned i=group; i<width; i*=2) v|=v<<i;
    return v;
}

__device__ inline Value mask(Value v, uint64_t m, unsigned width) {
    if (v.kind==Shift1) {
        for (unsigned bits=8; bits<=width; bits*=2)
            if (m==repeat(bits,2,1)) return {Odd,bits,0,true};
    }
    unsigned bits=v.bits;
    if ((v.kind==Pairs || v.kind==Shift2) && m==repeat(bits,4,2))
        return {v.kind==Pairs ? Low : High,bits,0,true};
    if (v.kind==Sum4 && m==repeat(bits,8,4))
        return {bits==8 ? Result : Bytes,bits,0,true};
    if (v.kind==Sum8 && bits==16 && (m==255 || m==31)) return {Result,bits,0,true};
    return {};
}

__device__ inline Value sum(Value a, Value b) {
    if (a.kind>b.kind) { Value tmp=a; a=b; b=tmp; }
    if (a.bits!=b.bits) return {};
    if (a.kind==Low && b.kind==High) return {Nibbles,a.bits,0,true};
    if (a.kind==Nibbles && b.kind==Shift4) return {Sum4,a.bits,0,true};
    if (a.kind==Bytes && b.kind==Shift8) return {Sum8,a.bits,0,true};
    return {};
}

__device__ __noinline__ unsigned match(const IrOp* ops, unsigned n, unsigned width) {
    Value r[16]{}, stack[4]{};
    unsigned sp=0;
    r[RDI]={Input,width,0,width==64};
    for (unsigned i=0; i<n; ++i) {
        const IrOp& op=ops[i];
        unsigned a=op.r1, b=op.r2, k=op.op;
        if (op.flags & 0x30) return 0;
        if (k==IR_NOP || k==IR_PROLOGUE_SUB_RSP) continue;
        if (i==0 && k==IR_PUSH && a==RBP) continue;
        if (i==1 && k==IR_MOV_RR64 && a==RBP && b==RSP) continue;
        if (k==IR_JMP && op.imm>i && op.imm<n) { i=op.imm-1; continue; }
        if (k==IR_LEAVE && !sp && i+1<n && ops[i+1].op==IR_RET)
            return r[RAX].kind==Result ? r[RAX].bits : 0;
        if (a>=16 || a==RBP || a==RSP) return 0;
        Value& dst=r[a];
        if (k==IR_PUSH && sp<4) { stack[sp++]=dst; continue; }
        if (k==IR_POP && sp) { dst=stack[--sp]; continue; }
        if (k==IR_MOV_RI64 || k==IR_MOV_RI32) {
            dst={Literal,0,k==IR_MOV_RI64 ? op.imm : uint32_t(op.imm),true};
            continue;
        }
        if (k==IR_SHR_I64) {
            if (!dst.clean) return 0;
            if (b==1 && dst.kind==Input) dst.kind=Shift1;
            else if (b==2 && dst.kind==Pairs) dst.kind=Shift2;
            else if (b==4 && dst.kind==Nibbles) dst.kind=Shift4;
            else if (b==8 && dst.kind==Bytes) dst.kind=Shift8;
            else if (b==width-8 && dst.kind==Product) dst.kind=Result;
            else return 0;
            continue;
        }
        if (b>=16) return 0;
        Value src=r[b];
        if (k==IR_MOV_RR64 || (k==IR_MOV_RR32 && width==32)) {
            dst=src;
            if (k==IR_MOV_RR32) { dst.clean=true; dst.literal=uint32_t(dst.literal); }
            continue;
        }
        if (k==(width==32 ? IR_POPCNT32 : IR_POPCNT64) && src.kind==Input) {
            dst={Result,width,0,true};
            continue;
        }
        if (k==(width==32 ? IR_SUB_RR32 : IR_SUB_RR64) && dst.kind==Input && src.kind==Odd) {
            dst={Pairs,src.bits,0,true};
        } else if (k==(width==32 ? IR_ADD_RR32 : IR_ADD_RR64)) {
            dst=sum(dst,src);
        } else if (k==(width==32 ? IR_AND_RI32 : IR_AND_RI64)) {
            dst=mask(dst,width==32 ? uint32_t(op.imm) : op.imm,width);
        } else if (k==(width==32 ? IR_AND_RR32 : IR_AND_RR64)) {
            if (dst.kind==Literal) dst=mask(src,dst.literal,width);
            else if (src.kind==Literal) dst=mask(dst,src.literal,width);
            else return 0;
        } else if (k==IR_IMUL_RRI64 || k==IR_IMUL_RR64 || (width==32 && k==IR_IMUL_RR32)) {
            Value data=k==IR_IMUL_RRI64 || dst.kind==Literal ? src : dst;
            Value factor=dst.kind==Literal ? dst : src;
            if (k==IR_IMUL_RRI64) factor={Literal,0,uint64_t(int64_t(int32_t(op.imm))),true};
            if (data.kind!=Bytes || data.bits!=width || factor.kind!=Literal ||
                factor.literal!=repeat(width,8,1)) return 0;
            dst={Product,width,0,width==64 || k==IR_IMUL_RR32};
        } else return 0;
        if (!dst.kind) return 0;
    }
    return 0;
}

// Use a register mask with a shifted second operand for subwords. Full
// words can encode every lane mask as a logical immediate, leaving one
// scratch register free for the byte-sum multiplier.
__device__ inline unsigned select(uint32_t* code, unsigned bits) {
    unsigned n=0, sf=bits==64 ? 0x80000000u : 0;
    auto logical = [&](unsigned opcode,unsigned d,unsigned src,unsigned group,unsigned ones) {
        unsigned imms=((0u-2*group) | (ones-1)) & 63;
        code[n++]=sf | opcode | imms<<10 | src<<5 | d;
    };
    auto shift = [&](unsigned d,unsigned src,unsigned amount) {
        unsigned base=sf ? 0xd340fc00u : 0x53007c00u;
        code[n++]=base | amount<<16 | src<<5 | d;
    };
    auto binary = [&](unsigned opcode,unsigned d,unsigned a,unsigned b,unsigned right=0) {
        code[n++]=sf | opcode | (right ? 1u<<22 : 0) | b<<16 | right<<10 | a<<5 | d;
    };
    unsigned acc=bits<32 ? 8 : 9;
    if (bits<32) {
        for (unsigned i=0; i<2; ++i)
            code[n++]=0x52800000u | unsigned(repeat(bits,2u<<i,1u<<i))<<5 | (8+i);
        binary(0x0a000000,acc,8,0,1);
    } else {
        shift(acc,0,1);
        logical(0x32000000,8,31,8,1); // orr from zero
        logical(0x12000000,acc,acc,2,1);
    }
    binary(0x4b000000,acc,0,acc);
    if (bits<32) {
        binary(0x0a000000,10,9,acc,2);
        binary(0x0a000000,acc,acc,9);
        binary(0x0b000000,acc,10,acc);
    } else {
        shift(10,acc,2);
        logical(0x12000000,acc,acc,4,2);
        logical(0x12000000,10,10,4,2);
        binary(0x0b000000,acc,acc,10);
    }
    binary(0x0b000000,acc,acc,acc,4);
    if (bits>=16) logical(0x12000000,acc,acc,8,4);
    if (bits<32) {
        if (bits==16) binary(0x0b000000,acc,acc,acc,8);
        logical(0x12000000,0,acc,32,bits==16 ? 5 : 4);
    } else {
        binary(0x1b007c00,8,acc,8);
        shift(0,8,bits-8);
    }
    return n;
}
} // namespace a64_popcount
