#pragma once

// Select straight-line, read-only field expressions after register allocation.
// A pointer is an argument or the result of a full-width load, plus a byte
// displacement. Keep each memory access distinct, even at equal addresses.
namespace a64_fields {
enum Kind : uint8_t { Unknown, Pointer, Number, Word, Product, Difference, Equal, Unequal };
struct Value {
    Kind kind;
    uint8_t id; // pointer base, load index, or set of factors for Product
    uint16_t offset;
};

struct Load {
    uint8_t base, scale;
    uint16_t offset;

    __device__ unsigned encode(unsigned dst, unsigned src) const {
        return 0x39400000u | unsigned(scale)<<30 | unsigned(offset>>scale)<<10 | src<<5 | dst;
    }
};

struct Expression {
    // Bases 0 and 1 are x0 and x1. Further bases refer to loads by index+2.
    Load loads[4];
    unsigned count;
    Value left, right;

    __device__ unsigned select(Value result, uint32_t* code) const {
        if (result.kind==Number && !count) {
            code[0]=0x52800000 | unsigned(result.offset)<<5;
            return 1;
        }
        if (result.kind==Product && count==3 && result.id==7) {
            // Read all three factors before reusing the input register.
            for (unsigned j=0; j<3; ++j) {
                if (loads[j].base!=0) return 0;
                code[j]=loads[j].encode(j==2 ? 0 : j+1,0);
            }
            code[3]=0x1b007c00 | 2u<<16 | 1u<<5 | 1; // mul w1,w1,w2
            code[4]=0x1b007c00 | 1u<<5;             // mul w0,w1,w0
            return 5;
        }
        if (result.kind==Equal || result.kind==Unequal) {
            unsigned i=0, a=0, b=1;
            if (count==1 && left.id==2 && right.id==1 && loads[0].base==0) {
                code[i++]=loads[0].encode(a,0);
            } else if (count==2 && left.id==2 && right.id==3 &&
                       loads[0].base==0 && loads[1].base==1) {
                a=2;
                b=0;
                code[i++]=loads[0].encode(a,0);
                code[i++]=loads[1].encode(b,1);
            } else return 0;
            code[i++]=0xeb00001f | b<<16 | a<<5; // cmp xA,xB
            code[i++]=0x1a9f07e0 | unsigned(result.kind==Equal)<<12; // cset
            return i;
        }
        if (result.kind!=Difference) return 0;
        const Load& l=loads[left.id];
        const Load& r=loads[right.id];
        unsigned i=0, a=2;
        if (count==2 && l.base==1 && r.base==0) {
            code[i++]=r.encode(0,0);
            code[i++]=l.encode(1,1);
            a=1;
        } else if (count==2 && l.base==0 && r.base==1) {
            code[i++]=l.encode(a,0);
            code[i++]=r.encode(0,1);
        } else if (count==4 && l.base>=2 && r.base>=2) {
            const Load& p=loads[l.base-2];
            const Load& q=loads[r.base-2];
            if (p.base!=0 || q.base!=1) return 0;
            code[i++]=p.encode(2,0);
            code[i++]=q.encode(0,1);
            a=1;
            code[i++]=l.encode(a,2);
            code[i++]=r.encode(0,0);
        } else return 0;
        code[i++]=0x4b000000 | a<<5; // sub w0,wA,w0
        return i;
    }
};

__device__ __noinline__ unsigned select(const TuEnv& env, const TypeRec& ft,
                                         const IrOp* ops, unsigned n, uint32_t* code) {
    if (n<6 || n>64 || ft.is_variadic || !ft.members_count || ft.members_count>2 ||
        (env.compile_flags & CF_STRICT_ALIGN)) return 0;
    unsigned ret=env.types[ft.base].kind;
    if (ret!=TY_BOOL && ret!=TY_I32 && ret!=TY_U32) return 0;
    if (ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
        ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP ||
        ops[n-2].op!=IR_LEAVE || ops[n-1].op!=IR_RET) return 0;
    for (unsigned j=0; j<n; ++j) if (ops[j].flags & 0x30) return 0;

    Value regs[16]{}, stack[4]{};
    Expression expr{};
    unsigned sp=0, i=3;
    // Large by-value records arrive indirectly. Only forward reads from
    // complete, disjoint parameter copies. Never expose a frame address.
    int slot[2]{};
    unsigned size[2]{};
    while (i<n-2 && ops[i].op==IR_NOP) ++i;
    for (unsigned j=0; j<ft.members_count; ++j) {
        const auto& t=env.types[env.params[ft.members_start+j].type_id];
        unsigned arg=j ? RSI : RDI;
        if (t.kind==TY_PTR) {
            regs[arg]={Pointer,(uint8_t)j,0};
            continue;
        }
        if (t.kind!=TY_STRUCT || t.size<=16 || t.size>32768 || t.align>8 ||
            i+3>n-2 || ops[i].op!=IR_MOV_RR64 || ops[i].r1!=R10 || ops[i].r2!=arg ||
            ops[i+1].op!=IR_LEA || ops[i+1].r1!=R11 || ops[i+1].r2!=RBP ||
            ops[i+2].op!=IR_A64_COPY_PARAM || ops[i+2].imm!=t.size) return 0;
        slot[j]=(int)ops[i+1].imm;
        size[j]=t.size;
        int upper=j ? slot[0] : 0;
        if (slot[j]<-32768 || slot[j]>upper-(int)t.size) return 0;
        i+=3;
    }
    for (; i<n-2; ++i) {
        const IrOp& op=ops[i];
        unsigned k=op.op, a=op.r1, b=op.r2;
        if (k==IR_NOP || (k==IR_JMP && op.imm==i+1)) continue;
        if (a>=16 || b>=16 || a==RSP || a==RBP) return 0;
        Value& dst=regs[a];
        Value src=regs[b];
        if (k==IR_MOV_RR64) dst=src;
        // Word arithmetic only observes bits 0..31. Never propagate a
        // truncated pointer into another dereference or a 64-bit compare.
        else if ((k==IR_MOV_RR32 || k==IR_MOVSXD_RR) && src.kind>=Word) dst=src;
        else if (k==IR_PUSH && sp<4) stack[sp++]=dst;
        else if (k==IR_POP && sp) dst=stack[--sp];
        else if ((k==IR_MOV_RI64 || k==IR_MOV_RI32) && op.imm<=65535)
            dst={Number,0,(uint16_t)op.imm};
        else if (k==IR_ADD_RI64 && dst.kind==Pointer && op.imm<=65535u-dst.offset)
            dst.offset+=op.imm;
        else if (k==IR_IMUL_RRI64 && src.kind==Number && op.imm<=65535 &&
                 src.offset*op.imm<=65535)
            dst={Number,0,(uint16_t)(src.offset*op.imm)};
        else if (k==IR_SHL_I64 && dst.kind==Number && dst.offset<=(65535u>>b))
            dst.offset<<=b;
        else if (k==IR_ADD_RR64 && dst.kind==Number && src.kind==Pointer &&
                 dst.offset+src.offset<=65535)
            dst={Pointer,src.id,(uint16_t)(dst.offset+src.offset)};
        else if (k==IR_MOV_RM64 || k==IR_MOV_RM32 || k==IR_MOVSXD_RM ||
                 k==IR_MOVZX_RM16 || k==IR_MOVZX_RM8) {
            unsigned scale=k==IR_MOV_RM64 ? 3 : k==IR_MOVZX_RM16 ? 1 : k==IR_MOVZX_RM8 ? 0 : 2;
            if (b==RBP) {
                src={};
                for (unsigned j=0; j<2; ++j) {
                    unsigned delta=unsigned(op.imm)-unsigned(slot[j]);
                    if (size[j] && delta<=size[j]-(1u<<scale))
                        src={Pointer,(uint8_t)j,(uint16_t)delta};
                }
            } else {
                if (op.imm>65535u-src.offset) return 0;
                src.offset+=op.imm;
            }
            if (src.kind!=Pointer || expr.count==4 || (src.offset & ((1u<<scale)-1)) ||
                (src.offset>>scale)>4095) return 0;
            unsigned index=expr.count++;
            expr.loads[index]={src.id,(uint8_t)scale,src.offset};
            dst=scale==3 ? Value{Pointer,(uint8_t)(index+2),0} : Value{Word,(uint8_t)index,0};
        } else if (k==IR_SUB_RR32 && dst.kind==Word && src.kind==Word && !expr.left.kind) {
            expr.left=dst;
            expr.right=src;
            dst={Difference,0,0};
        } else if (k==IR_IMUL_RR32 && dst.kind==Word && (src.kind==Word || src.kind==Product)) {
            // Require exactly one use of each loaded factor in the product.
            unsigned l=1u<<dst.id, r=src.kind==Word ? 1u<<src.id : src.id;
            if (l & r) return 0;
            dst={Product,(uint8_t)(l|r),0};
        } else if ((k==IR_CMP_RR64 || k==IR_TEST_RR64) && i+1<n-2) {
            const auto& set=ops[++i];
            if (set.op!=IR_SETCC || set.r2!=RAX || (set.r1!=CC_E && set.r1!=CC_NE)) return 0;
            if (k==IR_CMP_RR64 && dst.kind==Pointer && src.kind==Pointer &&
                !dst.offset && !src.offset && !expr.left.kind) {
                expr.left=dst;
                expr.right=src;
                regs[RAX]={set.r1==CC_E ? Equal : Unequal,0,0};
            } else if (k==IR_TEST_RR64 && a==b && set.r1==CC_NE) {
                if (dst.kind==Number) regs[RAX]={Number,0,(uint16_t)(dst.offset!=0)};
                else if (dst.kind==Equal || dst.kind==Unequal) regs[RAX]=dst;
                else return 0;
            } else return 0;
        } else return 0;
    }
    if (sp) return 0;
    return expr.select(regs[RAX],code);
}
} // namespace a64_fields
