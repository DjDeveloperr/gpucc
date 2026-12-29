#pragma once

// Keep short, balanced integer-expression spills in IP0 and IP1. Neither
// register maps to a virtual register. Calls, assembly, relocations, memory
// accesses, branches and all uses of the shadow stack end eligibility.
struct A64ExpressionSpills {
    unsigned depth;

    // The register allocation pass marks every incoming edge with bit 0.
    // A branch to the first push is fine, but no path may enter midway.
    __device__ static bool eligible(const IrOp* ops, unsigned n) {
        if (!n || ops[0].op!=IR_PUSH) return false;
        unsigned level=0;
        for (unsigned i=0; i<n && i<48; ++i) {
            const IrOp& op=ops[i];
            unsigned k=op.op;
            if ((op.flags & 0x30) || (i && (op.flags & 1))) return false;
            if (k==IR_PUSH) {
                if (op.r1!=RAX || ++level>2) return false;
            } else if (k==IR_POP) {
                if (op.r1!=RCX || !level) return false;
                if (!--level) return true;
            } else if (k==IR_SETCC) {
                if (op.r2==RSP) return false;
            } else if (k==IR_NOP) continue;
            else if ((k>=IR_MOV_RR64 && k<=IR_MOV_RI32) ||
                     (k>=IR_MOVSX_RR8 && k<=IR_MOVSXD_RR) ||
                     (k>=IR_ADD_RR64 && k<=IR_IMUL_RRI64) ||
                     (k>=IR_NEG64 && k<=IR_SAR_I64)) {
                if (op.r1==RSP || (k<IR_SHL_I64 && op.r2==RSP)) return false;
            } else return false;
        }
        return false;
    }

    // These register moves leave NZCV untouched, just like the original
    // stack updates. The entire sequence was checked before the first move.
    __device__ uint32_t save() { return 0xaa0803e0 | (16+depth++); } // mov x16/17,x8
    __device__ uint32_t restore() { return 0xaa0003e3 | ((16+--depth)<<16); } // mov x3,x16/17
};
