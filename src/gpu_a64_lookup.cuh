#pragma once

// Byte-stream table reductions. Prove the loop on arbitrary state, cursor
// and count values. Table contents and the names of all objects are opaque.
// A byte state is replaced by table[state ^ byte]. For a halfword,
// one byte forms the index and the other shifts into its place before
// the XOR with the table entry. Track these choices independently.
namespace a64_lookup {
enum Value : uint8_t {
    Unknown, Cursor, Count, Advanced, Remaining, Table, Address,
    // Values from Byte onwards fit in a nonnegative signed 32-bit word.
    Byte, State, Mask, Low, High, Left, Index, Offset, Entry, Result
};

struct Plan {
    const IrOp* table;
    bool half, high;

    __device__ void emit(A64Emitter& a) const {
        constexpr unsigned state=0, cursor=1, count=2, base=8, index=9, part=10;
        unsigned guard=a.pos;
        a.emit(0); // cbz count,done
        a.reloc(*table,275);
        a.emit(0x90000000 | base);
        a.reloc(*table,277);
        a.emit(0x91000000 | base<<5 | base);
        unsigned head=a.pos;
        a.emit(0x38401400 | cursor<<5 | index); // ldrb [cursor],#1
        // Narrow arguments have unspecified upper bits. Mask before
        // indexing, including on the first trip through the loop.
        if (half) a.emit((high ? 0x12181c00 : 0x12001c00) | state<<5 | part);
        a.emit(0xf1000400 | count<<5 | count); // subs count,count,#1
        if (!half) {
            a.emit(0x4a000000 | state<<16 | index<<5 | index);
            a.emit(0x92401c00 | index<<5 | index);
            a.emit(0x38606800 | index<<16 | base<<5 | state); // ldrb
        } else {
            if (high) a.emit(0x4a402000 | part<<16 | index<<5 | index); // eor ...,lsr #8
            else {
                a.emit(0x4a000000 | index<<16 | part<<5 | index);
                a.emit(0x12181c00 | state<<5 | part);
            }
            a.emit(0x78605800 | index<<16 | base<<5 | index); // ldrh ...,uxtw #1
            a.emit((high ? 0x4a002000 | state<<16 : 0x4a402000 | part<<16) | index<<5 | state);
        }
        a.emit(0x54000001 | ((head-a.pos)&0x7ffff)<<5); // b.ne head
        if (a.code) a.code[guard]=0xb4000000 | (a.pos-guard)<<5 | count;
        a.emit(0xd65f03c0);
    }
};

struct Loop {
    const IrOp* ops;
    unsigned n;
    bool half;
    unsigned slot, cursor, count;

    __device__ unsigned skip(unsigned i) const {
        while (i<n && ops[i].op==IR_NOP) ++i;
        return i;
    }

    __device__ bool returns_state(unsigned i) const {
        i=skip(i);
        if (i>=n || ops[i].op!=(half ? IR_MOVZX_RM16 : IR_MOVZX_RM8) ||
            ops[i].r1!=RAX || ops[i].r2!=RBP || unsigned(ops[i].imm)!=slot) return false;
        i=skip(i+1);
        if (i<n && ops[i].op==IR_JMP && ops[i].imm>i && ops[i].imm<n) i=skip(ops[i].imm);
        return i+1<n && ops[i].op==IR_LEAVE && ops[i+1].op==IR_RET;
    }

    __device__ bool match(const TuEnv& env, Plan& plan) {
        if (ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
            ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP) return false;
        unsigned head=0, back=0;
        for (unsigned i=0; i<n; ++i) {
            if (ops[i].flags & 0x30) return false;
            if (ops[i].op==IR_JMP && ops[i].imm<i) {
                if (back || ops[i].imm<3) return false;
                head=ops[i].imm;
                back=i;
            }
        }
        // Only the narrow accumulator spills. No pointer to this slot
        // escapes, and nothing else may access the frame.
        for (unsigned i=3; i<head; ++i) {
            const IrOp& op=ops[i];
            unsigned a=op.r1, b=op.r2;
            if (op.op==IR_NOP) continue;
            if (op.op==IR_MOV_MR64 && a==RBP && b==RDI && !slot && (int)op.imm<=-8)
                slot=op.imm;
            else if (op.op==IR_MOV_RR64 && (a==RBX || (a>=R12 && a<=R15))) {
                if (b==RSI && !cursor) cursor=a;
                else if (b==RDX && !count) count=a;
                else return false;
            } else return false;
        }
        if (!slot || !count || !cursor || count==cursor) return false;
        Value r[16]{}, stack[4]{};
        r[cursor]=Cursor;
        r[count]=Count;
        unsigned sp=0;
        bool tested=false, read=false, indexed=false, high=false, loaded=false, stored=false;
        const IrOp* table=nullptr;
        for (unsigned i=head; i<back; ++i) {
            const IrOp& op=ops[i];
            if (op.op==IR_NOP) continue;
            unsigned a=op.r1, b=op.r2, v=op.imm;
            if (a>=16 || b>=16 || a==RSP || stored) return false;
            Value& dst=r[a];
            Value src=r[b];
            if (op.op==(half ? IR_MOV_MR16 : IR_MOV_MR8) && a==RBP && v==slot &&
                src==(half ? Result : Entry)) {
                stored=true;
                continue;
            }
            if (a==RBP) return false;
            if (op.op==IR_MOV_RR64) dst=src;
            else if (op.op==IR_ADD_RI64 && dst==Count && v==UINT32_MAX) dst=Remaining;
            else if (op.op==IR_TEST_RR64 && a==b && dst==Count && !tested && !sp) {
                i=skip(i+1);
                if (i>=back || ops[i].op!=IR_JCC || ops[i].r1!=CC_E ||
                    ops[i].imm<=back || ops[i].imm>=n || !returns_state(ops[i].imm)) return false;
                tested=true;
            } else if (!tested) return false;
            else if (op.op==IR_PUSH && sp<4) stack[sp++]=dst;
            else if (op.op==IR_POP && sp) dst=stack[--sp];
            else if (op.op==IR_ADD_RI64 && dst==Cursor && v==1) dst=Advanced;
            else if (op.op==IR_MOVZX_RM8 && src==Cursor && !v && !read) {
                read=true;
                dst=Byte;
            } else if (op.op==(half ? IR_MOVZX_RM16 : IR_MOVZX_RM8) && b==RBP && v==slot)
                dst=half ? State : Low;
            else if ((op.op==IR_LEA_RIP_RELOC || op.op==IR_MOV_SYM_32S) && !table &&
                     b==REL_SYM && !op.aux && op.imm<env.num_syms && v<env.max_syms &&
                     env.syms[v].kind==SYM_VAR && !env.syms[v].is_tls) {
                table=&op;
                dst=Table;
            } else if ((op.op==IR_MOVSXD_RR || op.op==IR_MOV_RR32) && src>=Byte) dst=src;
            else if (op.op==IR_MOVZX_RR16 && src==Result) dst=Result;
            else if (op.op==IR_MOVZX_RR8 && src==Entry && !half) dst=Entry;
            else if ((op.op==IR_MOV_RI32 || op.op==IR_MOV_RI64) && op.imm==255) dst=Mask;
            else if ((op.op==IR_AND_RI32 && dst==State && v==255) ||
                     (op.op==IR_MOVZX_RR8 && src==State) ||
                     (op.op==IR_AND_RR32 && ((dst==State && src==Mask) || (dst==Mask && src==State))))
                dst=Low;
            else if ((op.op==IR_SHR_I64 || op.op==IR_SAR_I64) && dst==State && b==8) dst=High;
            else if (op.op==IR_SHL_I64 && dst==State && b==8) dst=Left;
            else if (op.op==IR_XOR_RR32 && !indexed && (dst==Byte || src==Byte)) {
                Value other=dst==Byte ? src : dst;
                if (other!=Low && other!=High) return false;
                indexed=true;
                high=other==High;
                dst=Index;
            } else if (op.op==IR_IMUL_RRI64 && src==Index && v==2 && half) dst=Offset;
            else if (op.op==IR_ADD_RR64 && (dst==Table || src==Table)) {
                if ((dst==Table ? src : dst)!=(half ? Offset : Index)) return false;
                dst=Address;
            } else if (op.op==(half ? IR_MOVZX_RM16 : IR_MOVZX_RM8) && src==Address && !v && !loaded) {
                loaded=true;
                dst=Entry;
            } else if (op.op==IR_XOR_RR32 && half && (dst==Entry || src==Entry) &&
                     (dst==Entry ? src : dst)==(high ? Left : High)) dst=Result;
            else return false;
        }
        if (!stored || sp || r[count]!=Remaining || r[cursor]!=Advanced || !table) return false;
        plan={table,half,high};
        return true;
    }
};

__device__ __noinline__ bool select(const TuEnv& env, const TypeRec& ft, const IrOp* ops,
                                    unsigned n, Plan& plan) {
    unsigned kind=env.types[ft.base].kind;
    const auto* args=env.params+ft.members_start;
    if ((kind!=TY_U8 && kind!=TY_U16) || env.types[args[0].type_id].kind!=kind ||
        env.types[args[1].type_id].kind!=TY_PTR || env.types[args[2].type_id].kind!=TY_U64 ||
        (env.compile_flags & (CF_A64_TINY | CF_STRICT_ALIGN))) return false;
    Loop loop{ops,n,kind==TY_U16};
    return loop.match(env,plan);
}
} // namespace a64_lookup
