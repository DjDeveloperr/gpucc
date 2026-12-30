#pragma once
#include "gpu_a64_spills.cuh"
#include "gpu_a64_logical.cuh"
#include "gpu_a64_offset_load.cuh"

// Arch D's recorder uses AMD64 register names. Translate those virtual
// registers here. x0..7 carry scalar arguments, x8 is the accumulator,
// x9 and x12 are scratch. Keep x18 reserved for the platform.
struct A64Emitter {
    uint32_t* code;
    RelocRec* rel;
    uint32_t pos, nr;
    bool fp_cmp, add_flags, sign_return, optimize, tiny, speed, strict, pic, logical_immediates;
    bool gnu_opt;
    uint8_t folded_ops;
    uint32_t pending_cb;
    A64ExpressionSpills spills;
    A64FrameInfo* unwind;
    const TuEnv* env;
    __device__ void entry(uint64_t flags, bool saves_lr) {
        optimize = flags & CF_A64_OPT;
        gnu_opt = optimize && (flags & CF_A64_GNU) && !(flags & CF_A64_COFF);
        tiny = flags & CF_A64_TINY;
        pic = flags & CF_A64_PIC;
        strict = flags & CF_STRICT_ALIGN;
        speed = flags & CF_A64_OPT3;
        // COFF validates a fixed call-frame sequence including AND x15,x15,x9.
        logical_immediates = speed && !(flags & CF_A64_COFF);
        if (flags & CF_A64_PATCH_4_2)
            for (int k = 0; k < 4; ++k) emit(0xd503201f); // two NOPs on each side of the symbol
        sign_return = saves_lr && (flags & CF_A64_PAC_RET);
        if (sign_return) emit(0xd503233f); // paciasp with caller's SP
    }
    int error;

    __device__ static unsigned reg(unsigned v) {
        const uint8_t map[] = {8,3,2,19,15,29,1,0,4,5,10,11,20,21,22,23,6,7};
        return v < 18 ? map[v] : 31;
    }
    __device__ void emit(uint32_t insn) {
        if (code) code[pos] = insn;
        ++pos;
    }
    __device__ void reloc(const IrOp& o, unsigned type) {
        if (rel) rel[nr] = {pos * 4, (uint32_t)o.imm, (int32_t)o.aux,
                            (uint8_t)type, o.r2, 0, (uint8_t)(type >> 8)};
        ++nr;
    }
    __device__ void imm(unsigned d, uint64_t v) {
        if (optimize) {
            // Choose MOVN for mostly-one values and skip empty low lanes.
            unsigned zeros = 0, ones = 0;
            for (unsigned i=0; i<4; ++i) {
                unsigned lane = (v >> (16*i)) & 65535;
                zeros += lane == 0;
                ones += lane == 65535;
            }
            bool negate = ones > zeros, first = true;
            for (unsigned i=0; i<4; ++i) {
                unsigned lane = (v >> (16*i)) & 65535;
                if (lane == (negate ? 65535 : 0) && (!first || i != 3)) continue;
                unsigned op = first ? (negate ? 0x92800000 : 0xd2800000) : 0xf2800000;
                if (first && negate) lane ^= 65535;
                emit(op | (i<<21) | (lane<<5) | d);
                first = false;
            }
            return;
        }
        emit(0xd2800000 | ((v & 65535) << 5) | d); // movz
        for (unsigned i=1; i<4; ++i) {
            unsigned part = (v >> (i*16)) & 65535;
            if (part) emit(0xf2800000 | (i<<21) | (part<<5) | d); // movk
        }
    }
    __device__ void addr(unsigned d, unsigned b, int32_t disp) {
        if (disp >= -4095 && disp <= 4095) {
            emit((disp < 0 ? 0xd1000000 : 0x91000000) |
                 ((disp < 0 ? -disp : disp) << 10) | b<<5 | d);
        } else {
            imm(12, (uint64_t)(int64_t)disp);
            emit(0x8b0c0000 | b<<5 | d);
        }
    }
    __device__ void mem(unsigned op, unsigned r, unsigned b, int32_t disp) {
        // x15 and x29 have at least eight-byte alignment. For unknown
        // addresses use byte accesses and reconstruct the little-endian value.
        unsigned width = 1u << (op >> 30);
        if (strict && width > 1 && ((b != 15 && b != 29) || (disp & (width-1)))) {
            bool fp = (op & (1u<<26)) != 0;
            bool sign = (op & (1u<<23)) != 0;
            bool load = sign || (op & (1u<<22));
            addr(9,b,disp);
            if (load) {
                emit(0x3940012d); // ldrb w13,[x9]
                for (unsigned i=1; i<width; ++i) {
                    emit(0x3940012c | (i<<10)); // ldrb w12,[x9,#i]
                    emit(0xaa0c01ad | ((8*i)<<10)); // orr x13,x13,x12,lsl #8*i
                }
                if (fp) emit((width == 8 ? 0x9e6701a0 : 0x1e2701a0) | r);
                else if (sign) emit((width == 2 ? 0x93403da0 : 0x93407da0) | r);
                else emit(0xaa0d03e0 | r);
            } else {
                if (fp) emit((width == 8 ? 0x9e66000d : 0x1e26000d) | (r<<5));
                else emit(0xaa0003ed | (r<<16));
                for (unsigned i=0; i<width; ++i) {
                    if (i) emit(0xd348fdad); // lsr x13,x13,#8
                    emit(0x3900012d | (i<<10)); // strb w13,[x9,#i]
                }
            }
            return;
        }
        if (disp < -256 || disp > 255) {
            addr(9, b, disp);
            b = 9;
            disp = 0;
        }
        emit(op | ((disp & 511) << 12) | b<<5 | r);
    }
    // Eight-byte expression pushes use x15. Keep SP aligned and never
    // access memory below it, even between pushes and during nested calls.
    __device__ void sync_sp() { emit(0x927cedff); } // and sp,x15,#-16
    __device__ unsigned cond(unsigned cc) {
        const uint8_t map[] = {6,7,3,2,0,1,9,8,4,5,6,7,11,10,13,12};
        if (fp_cmp) {
            if (cc == CC_A) return 12;  // GT excludes unordered
            if (cc == CC_AE) return 10; // GE
            if (cc == CC_B) return 11;
            if (cc == CC_BE) return 13;
        }
        if (add_flags && (cc == CC_B || cc == CC_AE)) return map[cc] ^ 1;
        return map[cc & 15];
    }
    __device__ void alu(unsigned op, unsigned d, unsigned s, bool wide) {
        // ADD SUB AND OR XOR CMP TEST
        const uint32_t bases[] = {0x2b000000,0x6b000000,0x0a000000,0x2a000000,
                                  0x4a000000,0x6b000000,0x6a000000};
        emit(bases[op] | (wide ? 0x80000000u : 0) | s<<16 | d<<5 | (op>=5 ? 31 : d));
        if (d == 15 && op < 5) sync_sp();
        fp_cmp = false;
        add_flags = op == 0;
    }
    // Format bits 0..5 encode the highest value bit, bit 6 means unsigned.
    __device__ void extend(unsigned dst, unsigned src, unsigned fmt) {
        emit(((fmt & 64) ? 0xd3400000 : 0x93400000) | ((fmt & 63) << 10) | src<<5 | dst);
    }
    __device__ void checked_arithmetic(unsigned spec) {
        unsigned left = spec & 127, right = (spec >> 8) & 127, result = (spec >> 16) & 127;
        if ((left & 63) != 63) extend(8,8,left);
        if ((right & 63) != 63) extend(11,11,right);
        // Compute the full mathematical result in x3:x8. For multiplication
        // correct the unsigned high word once per negative signed operand.
        emit((left  & 64) ? 0xaa1f03e9 : 0x937ffd09); // x9  = sign mask of x8
        emit((right & 64) ? 0xaa1f03ec : 0x937ffd6c); // x12 = sign mask of x11
        switch (spec >> 24) {
        case 0:
            emit(0xab0b0108); // adds x8,x8,x11
            emit(0x9a0c0123); // adc x3,x9,x12
            break;
        case 1:
            emit(0xeb0b0108); // subs x8,x8,x11
            emit(0xda0c0123); // sbc x3,x9,x12
            break;
        case 2:
            emit(0x9bcb7d03); // umulh x3,x8,x11
            emit(0x8a0b0129); // and x9,x9,x11
            emit(0x8a08018c); // and x12,x12,x8
            emit(0xcb090063); // sub x3,x3,x9
            emit(0xcb0c0063); // sub x3,x3,x12
            emit(0x9b0b7d08); // mul x8,x8,x11
            break;
        default: error=-103; return;
        }
        // An exact fit round-trips through the destination type in both words.
        extend(9,8,result);
        emit((result & 64) ? 0xaa1f03ec : 0x937ffd2c); // x12 = high word of widened destination
        emit(0xeb08013f); // cmp x9,x8
        emit(0xfa4c0060); // ccmp x3,x12,#0,eq
        emit(0x1a9f07e3); // cset w3,ne
        fp_cmp = add_flags = false;
    }
    __device__ void frame(const IrFuncMeta& fm, bool restore) {
        int off = fm.callee_save_base;
        for (int i=0; i<5; ++i) if (fm.used_callee_mask & (1u<<i)) {
            mem(restore ? 0xf8400000 : 0xf8000000, 19+i, 29, off);
            if (unwind && !restore) unwind->save_pc[i] = pos;
            off -= 8;
        }
    }
    // CBZ/CBNZ leave NZCV unchanged. Prove the previous flags dead on
    // each successor, following short unconditional edges (e.g. to a shared
    // epilogue). Stop at unmodelled instructions, flag users and cycles.
    __device__ static bool flags_dead(const IrOp* ops, unsigned n, unsigned i) {
        for (unsigned steps=0; i<n && steps<32; ++steps) {
            const IrOp& o=ops[i++];
            unsigned k=o.op;
            if (k==IR_JMP) {
                if (o.imm>=n) return false;
                i=unsigned(o.imm);
                continue;
            }
            // Calls clobber NZCV under AAPCS64. Only count ALU ops
            // whose register and immediate lowerings always set flags.
            if (k==IR_RET || k==IR_CALL_SYM || k==IR_CALL_R64 ||
                k==IR_CMP_RR32 || k==IR_CMP_RR64 || k==IR_CMP_RI32 || k==IR_CMP_RI64 ||
                k==IR_TEST_RR32 || k==IR_TEST_RR64 || k==IR_UCOMISS || k==IR_UCOMISD ||
                k==IR_ADD_RR32 || k==IR_ADD_RR64 || k==IR_ADD_RI32 || k==IR_ADD_RI64 ||
                k==IR_SUB_RR32 || k==IR_SUB_RR64 || k==IR_SUB_RI32 || k==IR_SUB_RI64)
                return true;
            if (k==IR_NOP || k==IR_LEAVE || k==IR_A64_FALLTHROUGH ||
                (k>=IR_PUSH && k<=IR_LEA) || (k>=IR_NEG64 && k<=IR_SAR_I64)) continue;
            return false;
        }
        return false;
    }

    // save_call_stack saves the exact expression cursor, even with an
    // outstanding eight-byte push. SP is already x15 rounded down to 16.
    // align_down(x15 - 16, 16) == SP - 16, so a pre-indexed store both
    // reserves the slot and saves the cursor without writing below SP.
    __device__ bool save_call_cursor(const IrOp* ops, unsigned n, unsigned i) {
        const IrOp* p=ops+i;
        if (p[0].flags || p[0].aux || p[0].imm ||
            p[1].op!=IR_SUB_RI64 || p[1].r1!=RSP || p[1].r2 || p[1].imm!=16 ||
            p[2].op!=IR_AND_RI64 || p[2].r1!=RSP || p[2].r2 || p[2].imm!=uint64_t(-16) ||
            p[3].op!=IR_MOV_MR64 || p[3].r1!=RSP || p[3].r2!=R11 || p[3].imm) return false;
        for (unsigned j=1;j<4;++j)
            if (p[j].flags || p[j].aux) return false; // includes alternate entry
        if (!flags_dead(ops,n,i+4)) return false; // SUBS supplied NZCV
        emit(0xaa0f03eb); // mov x11,x15
        emit(0xf81f0feb); // str x11,[sp,#-16]!
        emit(0x910003ef); // mov x15,sp
        fp_cmp=add_flags=false;
        folded_ops=3;
        return true;
    }

    __device__ __noinline__ bool zero_branch(const IrOp* ops, unsigned n, unsigned i, unsigned d) {
        // Compare fusion can leave two NOPs before the branch. Register
        // allocation marks incoming edges with bit 0, including asm goto.
        unsigned j=i+1;
        while (j<n && j<=i+2 && ops[j].op==IR_NOP && !ops[j].flags) ++j;
        if (j>=n || ops[j].op!=IR_JCC || ops[j].flags || ops[j].imm>=n ||
            (ops[j].r1!=CC_E && ops[j].r1!=CC_NE)) return false;
        if (!flags_dead(ops,n,j+1) || !flags_dead(ops,n,unsigned(ops[j].imm))) return false;

        // The branch owns the word in both passes so relaxation still
        // measures its displacement and expanded size at the JCC index.
        bool wide=ops[i].op==IR_TEST_RR64 || ops[i].op==IR_CMP_RI64;
        pending_cb=(wide ? 0xb4000000u : 0x34000000u) | (ops[j].r1==CC_NE ? 1u<<24 : 0) | d;
        fp_cmp=add_flags=false;
        return true;
    }

    // B.cond and CBZ/CBNZ reach +/-1 MiB. For longer displacements use an inverted
    // condition over an unconditional branch. Widening a branch can push
    // another one out of range, so recompute until the layout is stable.
    // The sizing pass already checked every target against the IR length.
    __device__ __noinline__ void relax(const IrOp* ops, unsigned count, uint32_t* offsets) {
        constexpr unsigned mark = 1u << 31;
        for (;;) {
            bool changed = false;
            for (unsigned i=0; i<count; ++i) {
                if (ops[i].op != IR_JCC) continue;
                unsigned next = i+1<count ? offsets[i+1] : pos;
                if (next-offsets[i] == 2) continue;
                int delta = int(offsets[ops[i].imm] & ~mark) - int(offsets[i]);
                if (delta >= -(1<<18) && delta < (1<<18)) continue;
                offsets[i] |= mark;
                changed = true;
            }
            if (!changed) return;
            unsigned extra = 0;
            for (unsigned i=0; i<count; ++i) {
                unsigned old = offsets[i];
                offsets[i] = (old & ~mark) + extra;
                extra += old >> 31;
            }
            pos += extra;
        }
    }

    __device__ __noinline__ void lower(const IrOp& o, unsigned remaining, const IrFuncMeta& fm, const uint32_t* offsets) {
        unsigned k=o.op, x=o.r1, y=o.r2, d=reg(x), s=reg(y);
        int32_t v=(int32_t)o.imm;
        if (o.flags & 0x30) { error=-102; return; }
        // Shorter functions bypass register allocation and target marking.
        if (folded_ops) { --folded_ops; return; }
        if (gnu_opt && remaining>=4 && k==IR_MOV_RR64 && x==R11 && y==RSP) {
            unsigned i=fm.ir_len-remaining;
            if (save_call_cursor(&o-i,fm.ir_len,i)) return;
        }
        if (gnu_opt && !strict && fm.ir_len>=4 &&
            (k==IR_MOV_RR64 || k==IR_ADD_RI64 || k==IR_SUB_RI64)) {
            unsigned i=fm.ir_len-remaining;
            if (a64_offset_load::fold(*this,&o-i,fm.ir_len,i)) return;
        }
        if (gnu_opt && d!=31 && fm.ir_len>=4 &&
            (((k==IR_TEST_RR64 || k==IR_TEST_RR32) && x==y) ||
             ((k==IR_CMP_RI64 || k==IR_CMP_RI32) && !o.imm))) {
            unsigned i=fm.ir_len-remaining;
            if (zero_branch(&o - i,fm.ir_len,i,d)) return;
        }
        if (k>=IR_ADD_RR64 && k<=IR_TEST_RR32) {
            alu((k-IR_ADD_RR64)%7,d,s,k<IR_ADD_RR32);
            return;
        }
        if (k>=IR_ADD_RI64 && k<=IR_CMP_RI32) {
            const uint8_t ops[] = {0,3,2,1,4,5};
            unsigned op = ops[(k-IR_ADD_RI64)%6];
            if (optimize && (op == 0 || op == 1 || op == 5) && (unsigned)v <= 4095) {
                unsigned base = op == 0 ? 0x31000000 : 0x71000000;
                emit(base | (k<IR_ADD_RI32 ? 0x80000000u : 0u) | (unsigned)v<<10 | d<<5 | (op==5 ? 31 : d));
                if (d==15 && op!=5) sync_sp();
                fp_cmp = false;
                add_flags = op == 0;
                return;
            }
            if (logical_immediates && op>=2 && op<=4 && d!=31) {
                // The IR sign-extends imm32 for 64-bit ALU operations.
                unsigned bits=a64_logical::encode((uint64_t)(int64_t)v,k<IR_ADD_RI32,op-2,d,d);
                if (bits) {
                    emit(bits);
                    if (d==15) sync_sp();
                    fp_cmp=add_flags=false;
                    return;
                }
            }
            imm(9,(uint64_t)(int64_t)v);
            alu(op,d,9,k<IR_ADD_RI32);
            return;
        }
        if (k>=IR_MOV_RM64 && k<=IR_MOVZX_RM16) {
            mem(a64_offset_load::opcode(k),d,s,v);
            if (d==15) sync_sp();
            return;
        }
        if (k>=IR_MOV_MR64 && k<=IR_MOV_MR8) {
            const uint32_t ops[] = {0xf8000000,0xb8000000,0x78000000,0x38000000};
            mem(ops[k-IR_MOV_MR64],s,d,v);
            return;
        }
        if (k>=IR_MOVSX_RR8 && k<=IR_MOVSXD_RR) {
            const uint32_t ops[] = {0x93401c00,0x53001c00,0x93403c00,0x53003c00,0x93407c00};
            emit(ops[k-IR_MOVSX_RR8] | s<<5 | d);
            return;
        }
        if (k>=IR_SHL_CL64 && k<=IR_SAR_I64) {
            bool by_imm = k>=IR_SHL_I64;
            if (by_imm && optimize) {
                unsigned n = y & 63;
                unsigned r = k == IR_SHL_I64 ? (-n & 63) : n;
                unsigned last = k == IR_SHL_I64 ? 63 - n : 63;
                emit((k == IR_SAR_I64 ? 0x93400000 : 0xd3400000) | r<<16 | last<<10 | d<<5 | d);
                return;
            }
            if (by_imm) imm(9,y);
            emit(((by_imm || k<IR_SHL_CL32) ? 0x9ac02000 : 0x1ac02000) |
                 ((k-IR_SHL_CL64)%3)<<10 | (by_imm ? 9 : 3)<<16 | d<<5 | d);
            return;
        }
        switch (k) {
        case IR_NOP: case IR_ASM_BARRIER: case IR_CLABEL: case IR_A64_FALLTHROUGH: break;
        case IR_A64_MEMORY:
            a64_memory::lower(*this,x,(unsigned)o.imm);
            break;
        case IR_A64_COPY_PARAM:
            // Copy x10 to x11 without clobbering incoming x0..x7 or v0..v7.
            imm(12,o.imm);
            emit(0x38401549); // ldrb w9,[x10],#1
            emit(0x38001569); // strb w9,[x11],#1
            emit(0xf100058c); // subs x12,x12,#1
            emit(0x54ffffa1); // b.ne -12
            break;
        case IR_A64_FP:
            A64Fp::lower(*this, x, y, o.imm);
            break;
        case IR_A64_LDR_Q: case IR_A64_STR_Q:
            for (unsigned j=0; j<unsigned(o.imm); ++j)
                emit((k == IR_A64_LDR_Q ? 0x3dc00140 : 0x3d800140) |
                     (j << 10) | (x+j)); // qN,[x10,#16*j]
            break;
        case IR_A64_LD4:
            emit(0x4c400150); // ld4 {v16.16b-v19.16b},[x10]
            emit(0x4c002110); // st1 {v16.16b-v19.16b},[x8]
            break;
        case IR_A64_ST4:
            emit(0x4c402110); // ld1 {v16.16b-v19.16b},[x8]
            emit(0x4c000150); // st4 {v16.16b-v19.16b},[x10]
            break;
        case IR_A64_PMULL:
            emit(0x9e670110); // fmov d16,x8
            emit(0x9e670171); // fmov d17,x11
            emit(0x0ef1e210); // pmull v16.1q,v16.1d,v17.1d
            emit(0x3d800150); // str q16,[x10]
            break;
        case IR_A64_VECTOR: {
            A64VectorOp op = A64VectorOp(x);
            emit(0x3dc00070); // ldr q16,[x3]
            if (op==VQ_UMLAL_2S) {
                emit(0xfd400171); // ldr d17,[x11]
                emit(0xfd400112); // ldr d18,[x8]
            } else if (!a64_vector_unary(op)) emit(0x3dc00111); // ldr q17,[x8]
            switch (op) {
            case VQ_EOR:      emit(0x6e311e10); break;
            case VQ_ADD_4S:   emit(0x4eb18610); break;
            case VQ_REV32_8H: emit(0x6e600a10); break;
            case VQ_SHL_4S:   emit(0x4f205610 | (unsigned(o.imm)<<16)); break;
            case VQ_SRI_4S:   emit(0x6f204630 | ((32u-unsigned(o.imm))<<16)); break;
            case VQ_TRN1_4S:  emit(0x4e912a10); break;
            case VQ_TRN2_4S:  emit(0x4e916a10); break;
            case VQ_ADD_2D:   emit(0x4ef18610); break;
            case VQ_MUL_4S:   emit(0x4eb19e10); break;
            case VQ_UZP1_4S:  emit(0x4e911a10); break;
            case VQ_UZP2_4S:  emit(0x4e915a10); break;
            case VQ_USHR_2D:  emit(0x6f000610 | ((128u-unsigned(o.imm))<<16)); break;
            case VQ_XTN_2D:   emit(0x0ea12a10); break;
            case VQ_SHRN_2D:  emit(0x0f008610 | ((64u-unsigned(o.imm))<<16)); break;
            case VQ_UMLAL_2S: emit(0x2eb28230); break; // umlal v16.2d,v17.2s,v18.2s
            }
            emit(a64_vector_narrows(op) ? 0xfd000150 : 0x3d800150); // str d16 or q16,[x10]
            break;
        }
        case IR_A64_ALTERNATIVE: case IR_A64_SYSTEM: emit((uint32_t)o.imm); break;
        case IR_A64_RMW:
            A64Rmw::lower(*this,o.r1,o.r2,o.imm);
            break;
        case IR_A64_LDAR: case IR_A64_STLR: {
            // Acquire into x8 from [x8], or release x8 to [x3].
            unsigned size = o.imm == 8 ? 3 : o.imm == 4 ? 2 : o.imm == 2 ? 1 : 0;
            // Even under -mstrict-align, naturally aligned relaxed atomics
            // need one LDR/STR. Ordinary memory can be split into bytes.
            unsigned load = o.aux ? 0x39400108u : 0x08dffd08u;
            unsigned store = o.aux ? 0x39000068u : 0x089ffc68u;
            emit((k == IR_A64_LDAR ? load : store) | (size << 30));
            break;
        }
        case IR_A64_GUARD_SAVE: case IR_A64_GUARD_CHECK: {
            if (o.aux & 0x80000000u) {
                IrOp guard{};
                guard.imm = o.aux & 0x7fffffffu;
                guard.r2 = REL_SYM;
                if (tiny) {
                    reloc(guard, pic ? 309 : 274);
                    emit(pic ? 0x58000009 : 0x10000009); // ldr literal / adr x9
                } else {
                    reloc(guard, pic ? 311 : 275);
                    emit(0x90000009); // adrp x9
                    reloc(guard, pic ? 312 : 277);
                    emit(pic ? 0xf9400129 : 0x91000129); // GOT load / add :lo12:
                }
                emit(0xf9400129); // ldr x9,[x9]
            } else {
                emit(0xd5384109); // mrs x9,sp_el0
                emit(0xf9400129 | (o.aux >> 3) << 10);
            }
            if (k == IR_A64_GUARD_SAVE) {
                emit(0xf81f83a9); // stur x9,[x29,#-8]
                break;
            }
            emit(0xf85f83ac); // ldur x12,[x29,#-8]
            emit(0xeb09019f); // cmp x12,x9
            emit(0x54000040); // b.eq past the noreturn call
            IrOp call = o;
            call.aux = 0;
            reloc(call,283);
            emit(0x94000000);
            break;
        }
        case IR_A64_OVERFLOW: checked_arithmetic(o.imm); break;
        case IR_UD2: emit(0xd4200000); break; // brk #0
        case IR_PUSH:
            if (spills.depth || (speed && x==RAX && A64ExpressionSpills::eligible(&o,remaining))) {
                emit(spills.save());
            } else if (x==RBP) {
                emit(0xa9bf7bfd); // stp x29,x30,[sp,#-16]!
                emit(0x910003ef); // mov x15,sp
            } else {
                addr(15,15,-8);
                sync_sp();
                mem(0xf8000000,d,15,0);
            }
            break;
        case IR_POP:
            if (spills.depth) { emit(spills.restore()); break; }
            emit(0xf84085e0 | d); // ldr xD,[x15],#8
            sync_sp();
            break;
        case IR_PROLOGUE_SUB_RSP:
            if (v) { addr(15,15,-v); sync_sp(); }
            frame(fm,false);
            break;
        case IR_LEAVE:
            frame(fm,true);
            if (unwind) unwind->leave_pc = pos;
            emit(0x910003bf); // mov sp,x29
            emit(0xa8c17bfd); // ldp x29,x30,[sp],#16
            break;
        case IR_RET:
            emit(0xaa0803e0);
            if (sign_return) emit(0xd50323bf); // autiasp after restoring SP
            emit(0xd65f03c0);
            break;
        case IR_MOV_RR64: case IR_MOV_RR32:
            emit((k==IR_MOV_RR64 ? 0xaa0003e0 : 0x2a0003e0) | s<<16 | d);
            if (d==15) sync_sp();
            break;
        case IR_MOV_RI64: case IR_MOV_RI32:
            imm(d,k==IR_MOV_RI64 ? o.imm : (uint32_t)o.imm);
            break;
        case IR_LEA: addr(d,s,v); if (d==15) sync_sp(); break;
        case IR_LEA_RIP_RELOC: case IR_MOV_SYM_32S: case IR_MOV_RIP_GOT: {
            if (o.r2==REL_SYM && o.imm<env->num_syms && env->syms[o.imm].is_tls) {
                if (tiny || o.aux) { error=-102; break; }
                if (pic) {
                    // The descriptor resolver returns a TP offset in x0.
                    // Preserve both argument registers around the ABI sequence.
                    emit(0xa9bf07e0); // stp x0,x1,[sp,#-16]!
                    reloc(o,562); emit(0x90000000); // adrp x0,:tlsdesc:sym
                    reloc(o,563); emit(0xf9400001); // ldr x1,[x0,:tlsdesc_lo12:sym]
                    reloc(o,564); emit(0x91000000); // add x0,x0,:tlsdesc_lo12:sym
                    reloc(o,569); emit(0xd63f0020); // .tlsdesccall sym / blr x1
                    emit(0xaa0003e9); // mov x9,x0
                    emit(0xa8c107e0); // ldp x0,x1,[sp],#16
                } else {
                    reloc(o,541); emit(0x90000009); // adrp x9,:gottprel:sym
                    reloc(o,542); emit(0xf9400129); // ldr x9,[x9,:gottprel_lo12:sym]
                }
                emit(0xd53bd04c); // mrs x12,tpidr_el0
                emit(0x8b090180 | d); // add xd,x12,x9
                break;
            }
            bool got = k==IR_MOV_RIP_GOT;
            if (tiny) {
                reloc(o,got ? 309 : 274); // GOT_LD_PREL19 / ADR_PREL_LO21
                emit((got ? 0x58000000 : 0x10000000) | d);
                break;
            }
            reloc(o,got ? 311 : 275); // ADR_GOT_PAGE / ADR_PREL_PG_HI21
            emit(0x90000000 | d);
            reloc(o,got ? 312 : 277); // LD64_GOT_LO12_NC / ADD_ABS_LO12_NC
            emit((got ? 0xf9400000 : 0x91000000) | d<<5 | d);
            break;
        }
        case IR_IMUL_RR64: case IR_IMUL_RR32: case IR_IMUL_RRI64:
            if (k==IR_IMUL_RRI64 && speed && v>0 && !(v & (v-1))) {
                unsigned shift = __ffs(v)-1;
                emit(0xd3400000 | ((-shift & 63)<<16) | ((63-shift)<<10) | s<<5 | d);
            } else if (k==IR_IMUL_RRI64) {
                imm(9,(uint64_t)(int64_t)v);
                emit(0x9b097c00 | s<<5 | d);
            } else emit((k==IR_IMUL_RR64 ? 0x9b007c00 : 0x1b007c00) | s<<16 | d<<5 | d);
            break;
        case IR_CQO: emit(0x937ffd02); break; // asr x2,x8,#63 (also used for widening)
        case IR_CDQ: emit(0x131f7d02); break; // asr w2,w8,#31
        case IR_DIV64: case IR_IDIV64: case IR_DIV32: case IR_IDIV32: {
            unsigned sf = k==IR_DIV64 || k==IR_IDIV64 ? 0x80000000u : 0;
            emit(sf | (k==IR_IDIV64 || k==IR_IDIV32 ? 0x1ac00c00 : 0x1ac00800) | d<<16 | 8<<5 | 9);
            emit(sf | 0x1b00a122 | d<<16); // msub remainder,quotient,divisor,dividend
            emit(0xaa0903e8);
            break;
        }
        case IR_MUL64:
            emit(0x9bc07d09 | d<<16); // umulh x9,x8,xD
            emit(0x9b007d08 | d<<16);
            emit(0xaa0903e2);
            break;
        case IR_NEG64: case IR_NEG32: case IR_NOT64: case IR_NOT32:
            emit((k<=IR_NOT64 ? 0x80000000u : 0) |
                 (k==IR_NEG64 || k==IR_NEG32 ? 0x4b0003e0 : 0x2a2003e0) | d<<16 | d);
            break;
        case IR_SETCC: emit(0x1a9f07e0 | (cond(x)^1)<<12 | s); break;
        case IR_A64_JUMP_LABEL: {
            if (!o.aux || o.imm>=fm.ir_len) { error=-104; break; }
            int delta=code ? int(offsets[o.imm])-int(pos) : 0;
            if (delta<-(1<<25) || delta>=(1<<25)) { error=-104; break; }
            emit(x ? 0x14000000u | (delta & 0x3ffffffu) : 0xd503201fu);
            break;
        }
        case IR_JMP: case IR_JCC: {
            if (o.imm>=fm.ir_len) { error=-104; break; }
            int delta = code ? int(offsets[o.imm])-int(pos) : 0;
            if (k==IR_JCC) {
                unsigned base=pending_cb ? pending_cb : (0x54000000 | cond(x));
                unsigned invert=pending_cb ? 1u<<24 : 1u;
                pending_cb=0;
                if (delta >= -(1<<18) && delta < (1<<18)) {
                    emit(base | (delta & 0x7ffff)<<5);
                    break;
                }
                emit((base ^ invert) | 2u<<5); // inverted condition to .+8
                --delta; // B is one word closer to a forward target
            }
            if (delta < -(1<<25) || delta >= (1<<25)) { error=-104; break; }
            emit(0x14000000 | (delta & 0x3ffffff));
            break;
        }
        case IR_CALL_SYM: case IR_CALL_R64:
            if (k==IR_CALL_SYM) { reloc(o,283); emit(0x94000000); }
            else emit(0xd63f0000 | d<<5);
            emit(0x910003ef); // recover shadow stack from callee-preserved SP
            emit(0xaa0003e8);
            break;
        case IR_REP_MOVSB: case IR_REP_STOSB:
            emit(k==IR_REP_MOVSB ? 0xb40000a3 : 0xb4000083); // cbz x3,end
            if (k==IR_REP_MOVSB) emit(0x38401429); // ldrb w9,[x1],#1
            emit(k==IR_REP_MOVSB ? 0x38001409 : 0x38001408);
            emit(0xf1000463);
            emit(k==IR_REP_MOVSB ? 0x54ffffa1 : 0x54ffffc1);
            break;
        case IR_BSWAP32: case IR_BSWAP64:
            emit((k==IR_BSWAP32 ? 0x5ac00800 : 0xdac00c00) | d<<5 | d);
            break;
        case IR_BSF32: case IR_BSF64: case IR_BSR32: case IR_BSR64: {
            bool wide = k==IR_BSF64 || k==IR_BSR64;
            unsigned base = wide ? 0xdac00000 : 0x5ac00000;
            if (k>=IR_BSF32) {
                emit(base | s<<5 | d); // rbit
                emit(base | 0x1000 | d<<5 | d); // clz
            } else {
                emit(base | 0x1000 | s<<5 | d);
                imm(9,wide ? 63 : 31);
                emit(0xcb000120 | d<<16 | d);
            }
            break;
        }
        case IR_POPCNT32: case IR_POPCNT64:
            // Integer-only loop, also usable in a kernel without SIMD.
            emit((k==IR_POPCNT64 ? 0xaa0003e9 : 0x2a0003e9) | s<<16);
            imm(d,0);
            emit(0xb40000a9); // cbz x9,end
            emit(0xd100052c); // sub x12,x9,1
            emit(0x91000400 | d<<5 | d);
            emit(0xea0c0129); // ands x9,x9,x12
            emit(0x54ffffa1);
            break;
        case IR_MOVSD_RR: case IR_MOVSS_RR:
            emit((k==IR_MOVSD_RR ? 0x1e604000 : 0x1e204000) | y<<5 | x); break;
        case IR_A64_LDR_H: mem(0x7c400000,x,s,v); break;
        case IR_A64_STR_H: mem(0x7c000000,y,d,v); break;
        case IR_MOVSD_XM: case IR_MOVSS_XM:
            mem(k==IR_MOVSD_XM ? 0xfc400000 : 0xbc400000,x,s,v); break;
        case IR_MOVSD_MX: case IR_MOVSS_MX:
            mem(k==IR_MOVSD_MX ? 0xfc000000 : 0xbc000000,y,d,v); break;
        case IR_MOVQ_XR: case IR_MOVD_XR:
            emit((k==IR_MOVQ_XR ? 0x9e670000 : 0x1e270000) | s<<5 | x); break;
        case IR_MOVQ_RX: case IR_MOVD_RX:
            emit((k==IR_MOVQ_RX ? 0x9e660000 : 0x1e260000) | y<<5 | d); break;
        case IR_ADDSD: case IR_SUBSD: case IR_MULSD: case IR_DIVSD:
        case IR_ADDSS: case IR_SUBSS: case IR_MULSS: case IR_DIVSS: {
            const unsigned op[] = {0x2800,0x3800,0x0800,0x1800};
            emit((k<IR_ADDSS ? 0x1e600000 : 0x1e200000) | op[(k-IR_ADDSD)%4] | y<<16 | x<<5 | x);
            break;
        }
        case IR_UCOMISD: case IR_UCOMISS:
            emit((k==IR_UCOMISD ? 0x1e602000 : 0x1e202000) | y<<16 | x<<5);
            fp_cmp=true; add_flags=false; break;
        case IR_A64_FCVT_SH: emit(0x1ee24000); break; // fcvt s0,h0
        case IR_PXOR_XX: emit(0x6e201c00 | y<<16 | x<<5 | x); break;
        case IR_CVTSS2SD: case IR_CVTSD2SS:
            emit((k==IR_CVTSS2SD ? 0x1e22c000 : 0x1e624000) | y<<5 | x); break;
        case IR_CVTSI2SD64: case IR_CVTSI2SS64:
            emit((k==IR_CVTSI2SD64 ? 0x9e620000 : 0x9e220000) | s<<5 | x); break;
        case IR_CVTTSD2SI64: case IR_CVTTSS2SI64:
            emit((k==IR_CVTTSD2SI64 ? 0x9e780000 : 0x9e380000) | y<<5 | d); break;
        default: error=-102; break; // never copy x86 bytes into ARM code
        }
    }
};

#include "gpu_a64_leaf.cuh"
#include "gpu_a64_ratio.cuh"
#include "gpu_a64_locks.cuh"

// A helper called only from discarded static inline bodies still has a
// source-level use. Keep this separate from ELF/IR reachability so that
// enabling diagnostics never changes the generated object.
static __global__ void k_a64_source_uses(const FuncJob* raw, const TuEnv* envs,
                                         TokenStreamSoA wave, TokenStreamSoA pch,
                                         unsigned* uses) {
    const FuncJob& job = raw[blockIdx.x];
    const TuEnv& env = envs[job.tu_id];
    const TokenStreamSoA& ts = (job.func_flags & 256u) ? pch : wave;
    if (!ts.d_src || job.body_end >= ts.total_tokens) return;
    for (unsigned i=job.body_start+1+threadIdx.x; i<job.body_end; i+=blockDim.x) {
        if (ts.d_kind[i]!=TK_IDENT) continue;
        unsigned prev = ts.d_kind[i-1];
        if (prev==TK_DOT || prev==TK_ARROW) continue;
        unsigned next=ts.d_kind[i+1];
        // A bare function designator decays to a pointer when passed
        // as an argument. This is common in callback registration.
        bool argument=(prev==TK_LPAREN || prev==TK_COMMA) &&
                      (next==TK_RPAREN || next==TK_COMMA);
        if (next!=TK_LPAREN && prev!=TK_AMP && !argument) continue;
        int sid = tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[i],
                                 ts.d_src+ts.d_off[i],ts.d_len[i]);
        if (sid>=0 && (unsigned)sid!=job.sym_id && env.syms[sid].kind==SYM_FUNC)
            atomicExch(uses+(size_t)job.tu_id*env.max_syms+sid,1u);
    }
}

// Per-TU checks also cover inputs without any function definitions.
// Keep the first TU for each diagnostic independent of block scheduling.
static __global__ void k_a64_decl_warnings(const TuEnv* envs, const TuDesc* tus,
                                          TokenStreamSoA ts, unsigned* first) {
    const TuDesc& td=tus[blockIdx.x];
    const TuEnv& env=envs[blockIdx.x];
    unsigned end=td.tok_start+td.tok_count;
    uint64_t enabled=env.warnings.enabled;
    if (enabled & AW_UNUSED_CONST) {
        for (unsigned i=threadIdx.x; i<env.num_syms && i<env.max_syms; i+=blockDim.x) {
            const SymRec& s=env.syms[i];
            if (s.kind!=SYM_VAR || s.linkage!=LINK_STATIC || !s.is_defined || !s.read_only ||
                s.retain_object || s.is_alias || s.is_referenced || (s.name_off & 0xc0000000u)) continue;
            if (!env.warnings.check_header_constants && ts.pp_count) {
                unsigned lo=0, hi=ts.pp_count;
                while (lo<hi) {
                    unsigned mid=lo+(hi-lo)/2;
                    if (ts.pp_offsets[mid]<=s.name_off) lo=mid+1;
                    else hi=mid;
                }
                if (lo && ts.pp_chunks[lo-1].tu_id==blockIdx.x &&
                    ts.pp_chunks[lo-1].file_id>=0 && ts.pp_chunks[lo-1].file_id!=td.vfs_file_id)
                    continue;
            }
            // Count even uses folded away during code generation.
            bool used=false;
            for (unsigned j=td.tok_start; j<end; ++j) {
                if (ts.d_kind[j]==TK_IDENT && ts.d_val[j]==s.name_hash && ts.d_off[j]!=s.name_off) {
                    used=true;
                    break;
                }
            }
            if (!used) { atomicMin(first,blockIdx.x); break; }
        }
    }
    if (enabled & AW_MS_ENUM) {
        // A declaration after a definition is not a forward reference.
        // Only inspect plain named tags. Fixed underlying types have
        // their own rules for incomplete declarations.
        for (unsigned i=td.tok_start+threadIdx.x; i+2<end; i+=blockDim.x) {
            if (ts.d_kind[i]!=TK_ENUM || ts.d_kind[i+1]!=TK_IDENT) continue;
            unsigned k=ts.d_kind[i+2];
            if (k!=TK_SEMI && k!=TK_STAR && k!=TK_IDENT) continue;
            bool declared=false;
            for (unsigned j=td.tok_start; j+2<i; ++j) {
                if (ts.d_kind[j]==TK_ENUM && ts.d_kind[j+1]==TK_IDENT &&
                    ts.d_val[j+1]==ts.d_val[i+1] &&
                    (ts.d_kind[j+2]==TK_LBRACE || ts.d_kind[j+2]==TK_COLON)) {
                    declared=true;
                    break;
                }
            }
            if (!declared) { atomicMin(first+4,blockIdx.x); break; }
        }
    }
    if (enabled & AW_MS_ANON) {
        // Distinguish a tagged member declaration from a forward
        // declaration in a function body or at file scope.
        for (unsigned i=td.tok_start+threadIdx.x; i+1<end; i+=blockDim.x) {
            if (ts.d_kind[i]!=TK_STRUCT && ts.d_kind[i]!=TK_UNION) continue;
            unsigned open=i+1;
            if (ts.d_kind[open]==TK_IDENT) ++open;
            if (open>=end || ts.d_kind[open]!=TK_LBRACE) continue;
            unsigned close=ts.d_match[open];
            if (close>=end) continue;
            for (unsigned j=open+1; j+2<close; ++j) {
                unsigned k=ts.d_kind[j];
                if (k==TK_LBRACE || k==TK_LPAREN || k==TK_LBRACK) {
                    unsigned next=ts.d_match[j];
                    if (next<=j || next>=close) break;
                    j=next;
                } else if ((k==TK_STRUCT || k==TK_UNION) &&
                           (j==open+1 || ts.d_kind[j-1]==TK_SEMI) &&
                           ts.d_kind[j+1]==TK_IDENT && ts.d_kind[j+2]==TK_SEMI) {
                    atomicMin(first+1,blockIdx.x);
                    break;
                }
            }
        }
    }
    if (enabled & (AW_UNALIGNED | AW_PACKED_ALIGN)) {
        for (unsigned i=threadIdx.x; i<env.num_types && i<env.max_types; i+=blockDim.x) {
            const TypeRec& t=env.types[i];
            if (t.kind!=TY_STRUCT || !t.is_complete || t.members_start>=env.max_fields ||
                t.members_count>env.max_fields-t.members_start) continue;
            for (unsigned j=0; j<t.members_count; ++j) {
                const FieldRec& f=env.fields[t.members_start+j];
                if (f.type_id>=env.max_types) continue;
                const TypeRec& item=env.types[f.type_id];
                if ((item.kind==TY_STRUCT || item.kind==TY_UNION) && item.align) {
                    if ((enabled & AW_UNALIGNED) && f.offset%item.align)
                        atomicMin(first+2,blockIdx.x);
                    if ((enabled & AW_PACKED_ALIGN) && t.is_packed &&
                        (t.align<item.align || f.offset%item.align))
                        atomicMin(first+3,blockIdx.x);
                }
            }
        }
    }
}

static __device__ __noinline__ bool a64_missing_format(const TuEnv& env, const TypeRec& ft,
                                                       const FuncJob& job, TokenStreamSoA ts,
                                                       unsigned start) {
    if (!ft.is_variadic || !ft.members_count) return false;
    const FuncParamRec& param=env.params[ft.members_start+ft.members_count-1];
    const TypeRec& type=env.types[param.type_id];
    if (!param.name_len || type.kind!=TY_PTR || env.types[type.base].size!=1) return false;
    for (unsigned j=job.body_start; j>start; ) {
        --j;
        if (ts.d_kind[j]==TK_SEMI || ts.d_kind[j]==TK_RBRACE) break;
        if (ts.d_kind[j]==TK_IDENT && (ts.d_val[j]==decl_fnv1a_cstr("format") ||
            ts.d_val[j]==decl_fnv1a_cstr("__format__")) && ts.d_kind[j+1]==TK_LPAREN) return false;
    }
    for (unsigned j=job.body_start+1; j+3<job.body_end; ++j) {
        if (ts.d_kind[j]!=TK_IDENT || ts.d_kind[j+1]!=TK_LPAREN) continue;
        uint64_t fn=ts.d_val[j];
        int index=fn==decl_fnv1a_cstr("vprintf") ? 0 : fn==decl_fnv1a_cstr("vsnprintf") ? 2 :
                  fn==decl_fnv1a_cstr("vsprintf") || fn==decl_fnv1a_cstr("vfprintf") ? 1 : -1;
        if (index<0) continue;
        unsigned at=j+2;
        while (index && at+1<job.body_end && ts.d_kind[at+1]==TK_COMMA) {
            at+=2;
            --index;
        }
        if (!index && at+1<job.body_end && ts.d_kind[at]==TK_IDENT &&
            ts.d_val[at]==param.name_hash && ts.d_kind[at+1]==TK_COMMA) return true;
    }
    return false;
}

// Check the first file-scope declaration, including unused declarations.
// Its source offset survives a subsequent upgrade to a definition.
static __global__ void k_a64_declaration_checks(const TuEnv* envs, const TuDesc* tus,
                                                TokenStreamSoA ts, unsigned* failed) {
    const TuDesc& td = tus[blockIdx.x];
    const TuEnv& env = envs[blockIdx.x];
    unsigned end = td.tok_start + td.tok_count;
    if ((env.warnings.enabled & (AW_STRICT_PROTO | AW_IGNORED_QUAL)) ||
        (env.compile_flags & CF_ERR_IMPLICIT_INT)) {
        for (unsigned i=threadIdx.x; i<env.num_syms && i<env.max_syms; i+=blockDim.x) {
            const SymRec& s = env.syms[i];
            if ((s.kind!=SYM_FUNC && s.kind!=SYM_VAR) || (s.name_off & 0xc0000000u)) continue;
            unsigned lo=td.tok_start, hi=end;
            while (lo<hi) {
                unsigned mid=lo+(hi-lo)/2;
                if (ts.d_off[mid]<s.name_off) lo=mid+1;
                else hi=mid;
            }
            if (lo>=end || ts.d_off[lo]!=s.name_off || ts.d_depth[lo] || ts.d_kind[lo]!=TK_IDENT) continue;
            bool fn=s.kind==SYM_FUNC && lo+2<end && ts.d_kind[lo+1]==TK_LPAREN;
            if ((env.warnings.enabled & AW_STRICT_PROTO) && fn && ts.d_kind[lo+2]==TK_RPAREN)
                atomicMin(failed,blockIdx.x);
            if (!(env.compile_flags & CF_ERR_IMPLICIT_INT) && !(env.warnings.enabled & AW_IGNORED_QUAL)) continue;
            // Only diagnose simple file-scope declarators. Stop at a
            // pointer star so qualifiers on the pointee remain valid.
            bool type=false, qualified=false;
            unsigned j=lo;
            while (j>td.tok_start) {
                unsigned k=ts.d_kind[j-1];
                if (k==TK_SEMI) break;
                if (k==TK_RBRACE) {
                    // A declaration may follow either a function body
                    // or an inline struct, union or enum definition.
                    unsigned open=ts.d_match[j-1];
                    if (open<=td.tok_start || open>=j-1 || ts.d_kind[open-1]!=TK_RPAREN)
                        type=true;
                    break;
                }
                if (k==TK_CONST || k==TK_VOLATILE) qualified=true;
                else if (k==TK_STAR || k==TK_COMMA || k==TK_RPAREN || k==TK_LPAREN) {
                    type=true;
                    break;
                } else if (k!=TK_EXTERN && k!=TK_STATIC && k!=TK_INLINE && k!=TK_REGISTER &&
                           k!=TK_NORETURN && k!=TK_THREAD && k!=TK_EXTENSION) type=true;
                --j;
            }
            if (!type && (env.compile_flags & CF_ERR_IMPLICIT_INT))
                atomicMin(failed+2,blockIdx.x);
            if (fn && qualified && (env.warnings.enabled & AW_IGNORED_QUAL))
                atomicMin(failed+3,blockIdx.x);
        }
    }
    if (env.warnings.enabled & AW_EMPTY_BODY) {
        for (unsigned i=td.tok_start+threadIdx.x; i+1<end; i+=blockDim.x) {
            if (ts.d_kind[i]==TK_ELSE && ts.d_kind[i+1]==TK_SEMI)
                atomicMin(failed+1,blockIdx.x);
            if (ts.d_kind[i]!=TK_IF || ts.d_kind[i+1]!=TK_LPAREN) continue;
            unsigned close=ts.d_match[i+1];
            if (close<end-1 && ts.d_kind[close+1]==TK_SEMI &&
                (close+2>=end || ts.d_kind[close+2]!=TK_ELSE))
                atomicMin(failed+1,blockIdx.x);
        }
    }
}

static __host__ __device__ bool a64_decl_overflow(const TuEnv& e) {
    return e.expression_exhausted || e.storage_exhausted || e.field_scratch_exhausted ||
           e.param_scratch_exhausted || e.symbols_exhausted ||
           e.num_syms > e.max_syms || e.num_types > e.max_types ||
           e.num_fields > e.max_fields || e.num_params > e.max_params;
}

#include "gpu_a64_rust.cuh"

// Run before inline classification and reachability, when the raw jobs
// still correspond one-for-one to the Rust definitions in source order.
static __device__ bool a64_rust_attributes(const TokenStreamSoA& ts, const TuDesc& tu,
                                            TuEnv& env, FuncJob* jobs, unsigned capacity, RustCrate crate={}) {
    if (!ts.total_tokens || !ts.d_kind || !ts.d_val || !ts.d_flags || !env.syms || !jobs) return false;
    unsigned end = ts.total_tokens-1;
    uint64_t expected = ts.d_val[end];
    if (ts.d_kind[end]!=TK_EOF || tu.tok_start || tu.tok_count!=ts.total_tokens ||
        !tu.func_count || tu.func_count>capacity || tu.func_count!=(expected>>32) ||
        !(env.compile_flags & CF_AARCH64) || (env.compile_flags & (CF_A64_COFF|CF_FUNC_SECTIONS)))
        return false;
    unsigned marked = 0, cold = 0;
    a64_rust::Bindings bindings{};
    for (unsigned i=0; i<tu.func_count; ++i) {
        FuncJob& job = jobs[i];
        if (job.tu_id || job.sym_id>=env.num_syms || job.body_start>=job.body_end ||
            job.body_end>=end || ts.d_kind[job.body_start]!=TK_LBRACE ||
            (i && job.body_start<=jobs[i-1].body_end) || job.func_flags) return false;
        SymRec& sym = env.syms[job.sym_id];
        if (sym.kind!=SYM_FUNC || !sym.is_defined || sym.linkage!=LINK_GLOBAL ||
            sym.section!=SEC_TEXT || sym.is_inline_asm || sym.is_alias || sym.is_weak) return false;
        unsigned flags = ts.d_flags[job.body_start];
        if (!flags) continue;
        if (flags & ~(TF_RUST_NOINLINE|TF_RUST_COLD|TF_RUST_FORWARD|TF_RUST_PANIC)) return false;
        if ((flags & TF_RUST_PANIC) &&
            ((flags & TF_RUST_FORWARD) || !bindings.bind(ts,env,job,crate))) return false;
        ++marked;
        if (flags & TF_RUST_NOINLINE) sym.is_inline_asm = INLINE_NEVER;
        if (flags & TF_RUST_FORWARD) job.func_flags |= FJ_RUST_FORWARD;
        if (flags & TF_RUST_COLD) {
            if (!cold) {
                constexpr char name[] = ".text.unlikely.";
                unsigned off = tu_alloc_synth(env,sizeof(name));
                if (off==UINT32_MAX) return false;
                memcpy(env.synth_names+off,name,sizeof(name));
                cold = tu_get_or_add_custom_sec(env,ts.d_src,off|0x80000000u,
                                                sizeof(name)-1,true,false,false,4);
                if (cold<SEC_FIRST_CUSTOM) return false;
            }
            job.func_flags |= FJ_RUST_COLD;
            sym.section = cold;
            sym.explicit_section = 1;
        }
    }
    return marked && marked==uint32_t(expected);
}

static __global__ void k_a64_decl_capacity(TuEnv* envs, unsigned count, unsigned* bad,
                                           TokenStreamSoA ts, const TuDesc* tus,
                                           FuncJob* raw, unsigned capacity, RustCrate crate={}) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i>=count) return;
    if (a64_decl_overflow(envs[i])) atomicMax(bad,i+1);
    else if (crate.name[0] && (!ts.rust || count!=1 || !a64_rust::codegen_unit(envs[i],crate)))
        atomicMax(bad,UINT32_MAX);
    else if (!i && count==1 && ts.total_tokens && ts.d_flags && ts.d_flags[ts.total_tokens-1]==TF_RUST_ATTRS &&
             !a64_rust_attributes(ts,tus[i],envs[i],raw,capacity,crate)) atomicMax(bad,UINT32_MAX);
}

// For a supported Rust forwarding body, prove the optimizer kept one
// direct BL or tail B to the named non-inlinable definition.
static __device__ bool a64_rust_forward(const TokenStreamSoA& ts, const TuEnv& env,
                                         const FuncJob& job, const A64Emitter& a) {
    if (a.nr!=1 || !a.rel || !a.code || job.body_end>=ts.total_tokens ||
        job.body_start+3>=job.body_end) return false;
    const RelocRec& r = a.rel[0];
    if (r.target_kind!=REL_SYM || r.target_id>=env.num_syms || r.addend ||
        (r.offset&3) || r.offset/4>=a.pos) return false;
    unsigned type = (unsigned(r.type_hi)<<8) | r.type;
    unsigned word = a.code[r.offset/4];
    if (!(type==283 && word==0x94000000) && !(type==282 && word==0x14000000)) return false;
    unsigned id = job.body_start+2;
    const SymRec& target = env.syms[r.target_id];
    return target.kind==SYM_FUNC && target.is_defined && target.is_inline_asm==INLINE_NEVER &&
           ts.d_kind[id-1]==TK_RETURN && ts.d_kind[id]==TK_IDENT && ts.d_kind[id+1]==TK_LPAREN &&
           dev_streq(ts.d_src+target.name_off,target.name_len,ts.d_src+ts.d_off[id],ts.d_len[id]);
}

// Test the emitted representation, including padding and floating sign bits.
// Staging offsets need not be word aligned. Never read into a neighboring object.
static __device__ inline bool a64_zero_data(const uint8_t* p, unsigned size) {
    while (size >= 8) {
        uint64_t word;
        memcpy(&word, p, sizeof(word));
        if (word) return false;
        p += 8;
        size -= 8;
    }
    for (unsigned i=0; i<size; ++i) if (p[i]) return false;
    return true;
}

static __device__ inline bool a64_dense_integer_table(const TuEnv& env, const CustomDataItem& table,
                                                       const SymRec& local) {
    const TypeRec& array = env.types[local.type_id];
    if (array.kind!=TY_ARRAY || array.base>=env.num_types || !table.size ||
        array.size!=table.size) return false;
    const TypeRec& elem = env.types[array.base];
    if (!ty_is_int(elem) || !elem.size || elem.size>8 || table.size%elem.size) return false;
    // Clang can replace a constant array ending in eight or more zero
    // elements with a packed aggregate, leaving the descriptor first.
    unsigned tail = 8 * elem.size;
    if (table.size>=tail && a64_zero_data(env.data+table.data_off+table.size-tail,tail)) return false;
    return true;
}

// Clang defers private constants until a public initializer references
// them, in pointer-field order. For a single read-only custom
// section, prove a one-to-one mapping before changing the packing order.
static __device__ inline void a64_order_custom_tables(TuEnv& env) {
    unsigned n=env.num_data_relocs;
    if (!n || env.num_custom_secs!=1 || n>=env.max_cdata_items ||
        env.num_cdata_items!=n+1 || env.num_compound_literals) return;
    auto& sec=env.custom_secs[0];
    if (sec.is_write || sec.is_exec || sec.is_nobits || sec.is_tls || sec.asm_data || sec.merge_strings) return;
    auto* items=env.cdata_items;
    unsigned end=0;
    for (unsigned i=0; i<=n; ++i) {
        auto& it=items[i];
        if (it.sec_idx || it.sym_id>=env.num_syms || it.data_off<end ||
            it.data_off>env.data_size || it.size>env.data_size-it.data_off) return;
        const auto& s=env.syms[it.sym_id];
        if (s.kind!=SYM_VAR || !s.is_defined || s.is_weak || !s.read_only || !s.explicit_section ||
            s.retain_object || s.section!=SEC_FIRST_CUSTOM || s.val!=it.data_off || s.type_id>=env.num_types) return;
        if (i<n) {
            if (s.linkage!=LINK_STATIC || !a64_dense_integer_table(env,it,s)) return;
        } else if (s.linkage!=LINK_GLOBAL || env.types[s.type_id].kind!=TY_STRUCT || it.size<8) return;
        end=it.data_off+it.size;
        it.sec_off=0; // Temporary destination index until the ELF packer assigns offsets.
    }
    unsigned next=items[n].data_off;
    for (unsigned i=0; i<n; ++i) {
        const auto& r=env.data_relocs[i];
        if (r.src_sec!=SEC_FIRST_CUSTOM || r.type_hi || r.type!=R_X86_64_64 ||
            r.target_kind!=REL_SYM || r.target_id>=env.num_syms || r.addend ||
            r.offset<next || r.offset>end-8) return;
        next=r.offset+8;
        unsigned lo=0, hi=n;
        while (lo<hi) {
            unsigned mid=lo+(hi-lo)/2;
            if (items[mid].data_off<env.syms[r.target_id].val) lo=mid+1;
            else hi=mid;
        }
        if (lo==n || items[lo].sym_id!=r.target_id || items[lo].sec_off) return;
        items[lo].sec_off=i+1;
    }
    // Each index occurs once. Each swap places one item in its final slot.
    for (unsigned i=0; i<n; ++i) {
        while (items[i].sec_off!=i+1) {
            unsigned j=items[i].sec_off-1;
            CustomDataItem tmp=items[i];
            items[i]=items[j];
            items[j]=tmp;
        }
    }
    sec.ordered_tables=1;
}

// These bounded table groups use sec_off as a temporary sort key.
// The ELF packer recomputes the aligned section offsets afterwards.
static __device__ inline void a64_sort_table_items(CustomDataItem* items, unsigned n) {
    for (unsigned i=1; i<n; ++i) {
        CustomDataItem next=items[i];
        unsigned j=i;
        while (j && items[j-1].sec_off>next.sec_off) {
            items[j]=items[j-1];
            --j;
        }
        items[j]=next;
    }
}

#include "gpu_a64_constant_rows.cuh"

// A public constant descriptor can reference both a writable pointer
// array and a read-only list of strings. The pointer array's targets are
// deferred until after the descriptor. LLVM materializes zero aggregates
// first, then replaces the nonzero initializers that require tail padding.
static __device__ inline void a64_order_pointer_tables(TuEnv& env, unsigned shared) {
    unsigned n=env.num_cdata_items;
    if (shared!=SEC_FIRST_CUSTOM || env.num_custom_secs!=1 || n<3 || n>env.max_cdata_items ||
        !env.rodata_size || env.num_compound_literals ||
        uint64_t(n)*env.num_data_relocs>MAX_CDATA_ITEMS_TU*16u) return;
    unsigned pointers=UINT32_MAX, owner=n, strings=n, size=0, begin=0;
    for (unsigned i=0; i<env.num_syms; ++i) {
        const auto& s=env.syms[i];
        if (s.kind!=SYM_VAR || !s.is_defined || s.section!=SEC_DATA || s.linkage==LINK_LOCAL) continue;
        if (pointers!=UINT32_MAX || s.linkage!=LINK_STATIC || s.retain_object || s.explicit_section ||
            s.type_id>=env.num_types || s.val<0 || s.val>env.data_size) return;
        const auto& a=env.types[s.type_id];
        if (a.kind!=TY_ARRAY || a.base>=env.num_types || env.types[a.base].kind!=TY_PTR ||
            a.size<8 || a.size%8 || a.size>env.data_size-s.val) return;
        pointers=i;
        begin=s.val;
        size=a.size;
    }
    if (pointers==UINT32_MAX) return;
    auto* items=env.cdata_items;
    for (unsigned i=0; i<n; ++i) {
        auto& it=items[i];
        if (it.sec_idx || it.sym_id>=env.num_syms || !it.size || it.data_off>env.data_size ||
            it.size>env.data_size-it.data_off) return;
        const auto& s=env.syms[it.sym_id];
        if (s.kind!=SYM_VAR || s.is_weak || s.retain_object || !s.read_only || s.explicit_section ||
            s.type_id>=env.num_types || s.val!=it.data_off || s.section!=shared) return;
        const auto& a=env.types[s.type_id];
        if (s.linkage==LINK_GLOBAL) {
            if (owner!=n || a.kind!=TY_STRUCT || it.size<16) return;
            owner=i;
            it.sec_off=1;
            continue;
        }
        if (s.linkage!=LINK_STATIC || a.kind!=TY_ARRAY || a.base>=env.num_types) return;
        const auto& elem=env.types[a.base];
        if (elem.kind==TY_PTR) {
            if (strings!=n || it.size%8) return;
            strings=i;
            it.sec_off=0;
            continue;
        }
        if (elem.kind!=TY_STRUCT || !elem.members_count || elem.members_start>=env.num_fields ||
            elem.members_count>env.num_fields-elem.members_start || !elem.size || it.size%elem.size) return;
        const auto& last=env.fields[elem.members_start+elem.members_count-1];
        if (last.bit_width || last.type_id>=env.num_types || last.offset>=elem.size ||
            env.types[last.type_id].size>=elem.size-last.offset) return;
        it.sec_off=UINT32_MAX;
    }
    if (owner==n || strings==n) return;
    unsigned data_ref=UINT32_MAX, string_ref=UINT32_MAX, slots=0, prev=0;
    const auto& pub=items[owner];
    const auto& names=items[strings];
    for (unsigned i=0; i<env.num_data_relocs; ++i) {
        const auto& r=env.data_relocs[i];
        if (r.type_hi || r.type!=R_X86_64_64 || r.addend) return;
        if (r.target_kind==REL_RODATA) {
            if (r.src_sec!=shared || slots>=names.size/8 || r.offset!=names.data_off+slots*8 ||
                r.target_id>=env.rodata_size) return;
            ++slots;
            continue;
        }
        if (r.target_kind!=REL_SYM || r.target_id>=env.num_syms) return;
        if (r.src_sec==shared) {
            if (r.offset<pub.data_off || r.offset-pub.data_off>pub.size-8) return;
            if (r.target_id==pointers && data_ref==UINT32_MAX) data_ref=r.offset;
            else if (r.target_id==names.sym_id && string_ref==UINT32_MAX) string_ref=r.offset;
            else if (env.syms[r.target_id].kind!=SYM_FUNC || env.syms[r.target_id].is_defined) return;
            continue;
        }
        if (r.src_sec>=SEC_FIRST_CUSTOM || r.offset<begin || r.offset-begin>size-8 ||
            (r.offset-begin)%8 || r.offset<prev) return;
        prev=r.offset+8;
        unsigned j=0;
        while (j<n && items[j].sym_id!=r.target_id) ++j;
        if (j==n || items[j].sec_off!=UINT32_MAX) return;
        auto& it=items[j];
        bool zero=a64_zero_data(env.data+it.data_off,it.size);
        it.sec_off=2+(r.offset-begin)/8+(zero ? 0 : size/8);
    }
    if (slots!=names.size/8 || data_ref>=string_ref || string_ref==UINT32_MAX) return;
    for (unsigned i=0; i<n; ++i) if (items[i].sec_off==UINT32_MAX) return;
    a64_sort_table_items(items,n);
    env.custom_secs[0].pointer_tables=1;
}

// A writable descriptor may reference a private table of callbacks and
// additional constants. LLVM emits direct dependencies, then the descriptor,
// then constants reached through the callbacks. A non-default union record
// replaces the callback array after the descriptor has been materialized.
static __device__ inline void a64_order_nested_tables(TuEnv& env, unsigned shared) {
    constexpr unsigned root=SEC_FIRST_CUSTOM;
    unsigned n=env.num_cdata_items;
    if (shared!=root+1 || env.num_custom_secs!=2 || !env.custom_secs[0].is_write ||
        n<3 || n>env.max_cdata_items || env.num_compound_literals || env.rodata_size) return;
    auto* items=env.cdata_items;
    unsigned end=0, globals=0;
    for (unsigned i=0; i<n; ++i) {
        auto& it=items[i];
        if (it.sym_id>=env.num_syms || !it.size || it.data_off>env.data_size ||
            it.size>env.data_size-it.data_off || it.sec_idx!=(i!=0)) return;
        const auto& s=env.syms[it.sym_id];
        if (!s.is_defined || s.kind!=SYM_VAR || s.is_weak || s.retain_object ||
            s.type_id>=env.num_types || s.val!=it.data_off || s.is_tls) return;
        if (!i) {
            if (!s.explicit_section || s.linkage!=LINK_GLOBAL || s.read_only ||
                env.types[s.type_id].kind!=TY_STRUCT) return;
        } else {
            if (!s.read_only || s.explicit_section || env.types[s.type_id].kind!=TY_ARRAY ||
                it.data_off<end || it.data_off+it.size>items[0].data_off) return;
            // Public constant arrays already have definitions when the
            // descriptor triggers emission of its private dependencies.
            if (s.linkage==LINK_GLOBAL && i==globals+1) ++globals;
            else if (s.linkage!=LINK_STATIC) return;
        }
        if (i) end=it.data_off+it.size;
        it.sec_off=UINT32_MAX;
    }
    // Bound the single-lane scan even for huge dispatch tables.
    if (uint64_t(n)*env.num_data_relocs>MAX_CDATA_ITEMS_TU*16u) return;
    if (uint64_t(globals)+env.data_size+2>=UINT32_MAX) return;
    unsigned parent=0, direct=0, indirect=0, callbacks=0;
    for (unsigned i=0; i<env.num_data_relocs; ++i) {
        const auto& r=env.data_relocs[i];
        if (r.type_hi || r.type!=R_X86_64_64 || r.addend || r.target_kind!=REL_SYM ||
            r.target_id>=env.num_syms || (r.src_sec!=root && r.src_sec!=shared)) return;
        unsigned source=n, target=n;
        for (unsigned j=0; j<n; ++j) {
            const auto& it=items[j];
            if (it.sym_id==r.target_id) target=j;
            if (it.size>=8 && r.offset>=it.data_off && r.offset-it.data_off<=it.size-8) source=j;
        }
        if (source>=n || r.src_sec!=root+items[source].sec_idx || !target) return;
        if (source && source<=globals) return;
        if (target<=globals) {
            // A nested record can point back into that public prefix.
            // Require exactly one reference per array, from a private
            // record. Check the record's depth after all edges are known.
            if (!source || items[target].sec_off!=UINT32_MAX) return;
            items[target].sec_off=source;
            continue;
        }
        if (source) {
            if (parent && parent!=source) return;
            parent=source;
            if (target==n) {
                const auto& fn=env.syms[r.target_id];
                if (fn.kind!=SYM_FUNC || fn.is_defined || fn.linkage!=LINK_EXTERN) return;
                ++callbacks;
                continue;
            }
            ++indirect;
        } else {
            if (target==n) return;
            ++direct;
        }
        if (items[target].sec_off!=UINT32_MAX) return;
        // Separate direct and second-level edges. Staging offsets order
        // fields independently of the lanes that emitted their relocations.
        if (target==source) return;
        items[target].sec_off=globals+(source ? items[0].size+2 : 0)+(r.offset-items[source].data_off);
    }
    if (!parent || !callbacks || !direct || !indirect || direct+indirect+globals!=n-1) return;
    unsigned boundary=globals+items[0].size;
    for (unsigned i=1; i<=globals; ++i) {
        unsigned source=items[i].sec_off;
        if (source>=n || items[source].sec_off<=boundary) return;
        items[i].sec_off=i-1;
    }
    for (unsigned i=1; i<n; ++i)
        if (i!=parent && env.syms[items[i].sym_id].variant_array) return;
    items[0].sec_off=boundary;
    if (env.syms[items[parent].sym_id].variant_array) {
        // In this form, nested padded records also require replacement
        // after the callback array. Plain scalar tables may precede it.
        if (direct<2) return;
        for (unsigned i=1; i<n; ++i) {
            if (items[i].sec_off<boundary) continue;
            const auto& array=env.types[env.syms[items[i].sym_id].type_id];
            if (array.base>=env.num_types) return;
            const auto& row=env.types[array.base];
            if (row.kind!=TY_STRUCT || row.members_start>env.num_fields ||
                row.members_count>env.num_fields-row.members_start) return;
            bool padding=false;
            for (unsigned k=1; k<row.members_count; ++k) {
                const auto& prev=env.fields[row.members_start+k-1];
                if (prev.type_id>=env.num_types) return;
                if (prev.offset+env.types[prev.type_id].size<env.fields[row.members_start+k].offset)
                    padding=true;
            }
            if (!padding) return;
        }
        items[parent].sec_off=boundary+1;
    }
    a64_sort_table_items(items,n);
    env.custom_secs[shared-root].nested_tables=1;
}

// A forward declaration can put a public descriptor before the private
// integer array it points to in the symbol list. Clang emits this pair in
// definition order. Move the complete item so the ELF packer still derives
// both the symbol value and the relocation site from the original staging.
static __device__ inline void a64_order_rodata_pair(TuEnv& env, unsigned sec) {
    if (env.num_cdata_items!=2 || env.num_data_relocs!=1) return;
    CustomDataItem& owner = env.cdata_items[0];
    CustomDataItem& table = env.cdata_items[1];
    if (owner.sec_idx!=sec-SEC_FIRST_CUSTOM || table.sec_idx!=owner.sec_idx ||
        owner.sym_id>=env.num_syms || table.sym_id>=env.num_syms ||
        owner.data_off>env.data_size || owner.size>env.data_size-owner.data_off ||
        table.data_off>=owner.data_off || table.size>owner.data_off-table.data_off) return;
    const RelocRec& r = env.data_relocs[0];
    if (r.src_sec!=sec || r.type_hi || r.type!=R_X86_64_64 || r.target_kind!=REL_SYM ||
        r.target_id!=table.sym_id || r.addend || owner.size<8 ||
        r.offset<owner.data_off || r.offset-owner.data_off>owner.size-8) return;
    const SymRec& pub = env.syms[owner.sym_id];
    const SymRec& local = env.syms[table.sym_id];
    if (pub.linkage!=LINK_GLOBAL || pub.is_weak || local.linkage!=LINK_STATIC ||
        pub.explicit_section || local.explicit_section || pub.type_id>=env.num_types ||
        local.type_id>=env.num_types || env.types[pub.type_id].kind!=TY_STRUCT) return;
    if (!a64_dense_integer_table(env,table,local)) return;
    CustomDataItem tmp = table;
    table = owner;
    owner = tmp;
}

static __device__ inline bool a64_discardable_readonly(const SymRec& s) {
    return s.linkage==LINK_STATIC && s.read_only && !s.is_weak &&
           !s.is_referenced && !s.retain_object;
}

// An extern declaration reserves a symbol but does not emit its bytes.
// When every constant definition is immediately followed by a retained
// pointer and a module-assembly reference, their staging offsets recover
// definition order independently of the original symbol IDs.
static __device__ inline void a64_pack_retained_constants(TuEnv& env) {
    unsigned n=env.num_cdata_items;
    if (env.num_custom_secs!=2 || n<4 || n>256 || n%2 || n>env.max_cdata_items ||
        env.num_data_relocs!=n || env.rodata_size || env.num_compound_literals) return;
    for (unsigned k=0; k<2; ++k) {
        const auto& sec=env.custom_secs[k];
        if (sec.is_write!=(k==0) || sec.is_exec || sec.is_nobits || sec.is_tls ||
            sec.merge_strings || sec.align!=8) return;
    }
    unsigned objects=0;
    for (unsigned i=0; i<env.num_syms; ++i) {
        const auto& s=env.syms[i];
        if (!s.is_defined || s.kind!=SYM_VAR) continue;
        if (s.is_alias || s.is_weak || s.is_tls || s.section<SEC_DATA || s.section==SEC_BSS) return;
        objects+=s.section==SEC_DATA && !a64_discardable_readonly(s);
    }
    if (objects!=n/2) return;
    // Use sec_off as scratch until the ELF packer computes final offsets.
    // Relocations may arrive in any lane order. Bound the pair scan above.
    unsigned end=0, packed=0;
    for (unsigned i=0; i<n; ++i) {
        auto& it=env.cdata_items[i];
        if (it.sec_idx!=(i&1) || it.sym_id>=env.num_syms || it.size<8 ||
            it.data_off<end || it.data_off>env.data_size || it.size>env.data_size-it.data_off) return;
        const auto& local=env.syms[it.sym_id];
        if (local.linkage!=LINK_STATIC || local.kind!=SYM_VAR || !local.is_defined ||
            local.section!=SEC_FIRST_CUSTOM+it.sec_idx || local.val!=it.data_off) return;
        unsigned j=0;
        while (j<n && env.data_relocs[j].offset!=it.data_off+it.size-8) ++j;
        if (j==n) return;
        const auto& r=env.data_relocs[j];
        if (r.src_sec!=local.section || r.type_hi || r.type!=R_X86_64_64 || r.addend ||
            r.target_kind!=REL_SYM || r.target_id>=env.num_syms) return;
        if (i&1) {
            if (local.used_object || r.target_id!=env.cdata_items[i-1].sec_off) return;
        } else {
            if (!local.used_object || it.size!=8 || local.type_id>=env.num_types ||
                env.types[local.type_id].kind!=TY_PTR) return;
            const auto& s=env.syms[r.target_id];
            if (s.kind!=SYM_VAR || !s.is_defined || s.linkage!=LINK_GLOBAL || s.section!=SEC_DATA ||
                s.explicit_section || !s.read_only || s.type_id>=env.num_types ||
                s.val<end || s.val>it.data_off) return;
            const auto& type=env.types[s.type_id];
            unsigned align=s.object_align ? s.object_align : type.align;
            if (type.kind!=TY_STRUCT || !type.size || (s.elf_size && s.elf_size!=type.size) ||
                type.size>it.data_off-s.val || !align || align>16 || (align & (align-1))) return;
            if (packed>UINT32_MAX-(align-1)) return;
            packed=(packed+align-1)&~(align-1);
            if (packed>env.rodata_cap || type.size>env.rodata_cap-packed) return;
            it.sec_off=r.target_id;
            env.cdata_items[i+1].sec_off=packed;
            packed+=type.size;
        }
        end=it.data_off+it.size;
    }
    for (unsigned i=0; i<n; i+=2) {
        auto& s=env.syms[env.cdata_items[i].sec_off];
        unsigned dest=env.cdata_items[i+1].sec_off;
        unsigned size=env.types[s.type_id].size;
        for (unsigned j=env.rodata_size; j<dest; ++j) env.rodata[j]=0;
        memcpy(env.rodata+dest,env.data+s.val,size);
        s.section=SEC_RODATA;
        s.val=dest;
        env.rodata_size=dest+size;
    }
    env.custom_secs[0].retained_constants=1;
}

// Assign final, live symbols to individual sections after the declaration
// and function parsers have finished allocating their TU-local storage.
static __global__ void k_a64_split_sections(TuEnv* envs, const char* src, unsigned* failed,
    const TuDesc* tus, const FuncJob* jobs, const RelocRec* relocs, bool llvm) {
    TuEnv& env = envs[blockIdx.x];
    if (threadIdx.x) return;
    auto fail = [&]() { atomicMin(failed, blockIdx.x); };
    if (a64_decl_overflow(env) || env.num_data_relocs > env.max_data_relocs ||
        env.num_custom_secs > env.max_custom_secs) { fail(); return; }
    bool keep_data = false, keep_bss = false, live_code = false;
    const bool split = env.compile_flags & CF_DATA_SECTIONS;
    const bool gnu_split = split && (env.compile_flags & CF_A64_GNU);
    bool prune = (env.compile_flags & CF_A64_OPT) && !env.num_top_asms && !env.has_real_asm;
    if (prune) {
        // Consult final code and initializer relocations, including TUs
        // with no functions (which skip post-IR reachability). Section
        // offsets and assembler names can bypass symbol-level references.
        bool literals = false;
        auto mark = [&](const RelocRec& r) {
            if (r.target_kind == REL_RODATA) literals = true;
            if (r.target_kind == REL_DATA || r.target_kind == REL_BSS) prune = false;
            if (r.target_kind == REL_SYM && r.target_id < env.num_syms)
                env.syms[r.target_id].is_referenced |= 4u;
        };
        const TuDesc& td = tus[blockIdx.x];
        for (unsigned i=0; i<td.func_count; ++i) {
            const FuncJob& job = jobs[td.func_start+i];
            if (!(job.func_flags & (16u|64u)) && job.code_len) live_code=true;
            if (job.bug_head) literals = true;
            for (unsigned j=0; j<job.reloc_count; ++j) mark(relocs[job.reloc_off+j]);
        }
        for (unsigned i=0; i<env.num_data_relocs; ++i) {
            const RelocRec& r = env.data_relocs[i];
            if (r.target_kind != REL_RODATA) mark(r);
        }
        for (unsigned i=0; i<env.num_syms; ++i) {
            const SymRec& s = env.syms[i];
            if (s.is_alias || (s.asm_name_len && (s.is_defined || s.is_referenced))) prune = false;
            if (s.is_defined && s.section == SEC_RODATA) literals = true;
        }
        // Drop the outgoing relocations owned by dead pointer tables
        // before deciding whether any pooled strings are still live.
        // Incoming references from other initializers were marked above.
        if (prune && env.num_data_relocs) {
            for (unsigned i=0; i<env.num_syms && env.num_data_relocs; ++i) {
                const SymRec& s = env.syms[i];
                if (!s.is_defined || s.kind!=SYM_VAR || s.section!=SEC_DATA || !a64_discardable_readonly(s)) continue;
                if (s.type_id>=env.num_types) { fail(); return; }
                unsigned begin = (unsigned)s.val;
                unsigned size = s.elf_size ? s.elf_size : env.types[s.type_id].size;
                if (begin>env.data_size || size>env.data_size-begin) { fail(); return; }
                unsigned kept = 0;
                for (unsigned j=0; j<env.num_data_relocs; ++j) {
                    const RelocRec& r = env.data_relocs[j];
                    if (r.src_sec<SEC_FIRST_CUSTOM && r.offset>=begin && r.offset-begin<size) continue;
                    if (kept!=j) env.data_relocs[kept] = r;
                    ++kept;
                }
                env.num_data_relocs = kept;
            }
            for (unsigned i=0; i<env.num_data_relocs; ++i)
                if (env.data_relocs[i].target_kind==REL_RODATA) literals = true;
        }
        // Before splitting, ordinary .rodata contains pooled literals
        // from live and dead functions. Only drop an entirely unused pool.
        if (prune && !literals) env.rodata_size = 0;
    }
    // ARM64 parses each TU's functions in definition order. Number live
    // block statics backwards before deriving either ELF or section names.
    if (gnu_split && (env.compile_flags & CF_A64_OPT)) {
        unsigned ordinal=0;
        for (unsigned i=env.num_syms; i-- > 0;) {
            SymRec& s=env.syms[i];
            if (!s.function_static || (prune && a64_discardable_readonly(s))) continue;
            unsigned digits=1;
            for (unsigned n=ordinal; n>=10; n/=10) ++digits;
            if (!s.name_len || s.name_len>UINT32_MAX-digits-2) { fail(); return; }
            unsigned len=s.name_len+1+digits;
            if (len>=env.synth_cap || env.synth_used>=env.synth_cap-len) { fail(); return; }
            unsigned off=tu_alloc_synth(env,len+1);
            if (off==UINT32_MAX) { fail(); return; }
            char* name=env.synth_names+off;
            memcpy(name,tu_str_ptr(env,src,s.name_off),s.name_len);
            name[s.name_len]='.';
            name[len]=0;
            unsigned n=ordinal++;
            for (unsigned k=len; k>s.name_len+1; n/=10) name[--k]='0'+n%10;
            s.name_off=off|0x80000000u;
            s.name_len=len;
            s.name_hash=fnv1a_hash(name,len);
        }
    }
    // Without -fdata-sections a static LLVM link shares one read-only
    // section across named constants, including pointer initializers.
    // Leave the fixed arena available for the anonymous string pool.
    bool shared_rodata=false;
    if (llvm && !split && (env.compile_flags & CF_KERNEL_MODEL) && !(env.compile_flags & CF_A64_PIC))
        for (unsigned r=0; r<env.num_data_relocs; ++r)
            if (env.data_relocs[r].src_sec<SEC_FIRST_CUSTOM) { shared_rodata=true; break; }
    if (prune && llvm && !split && !shared_rodata && !live_code &&
        (env.compile_flags & CF_KERNEL_MODEL) && !(env.compile_flags & (CF_A64_PIC|CF_A64_DWARF4)))
        a64_pack_retained_constants(env);
    unsigned rodata_sec=0;
    for (unsigned id = 0; id < env.num_syms; ++id) {
        SymRec& symbol = env.syms[id];
        if (symbol.is_tls && (symbol.is_alias || (symbol.is_defined &&
            symbol.section!=SEC_DATA && symbol.section!=SEC_BSS))) { fail(); return; }
        if (!symbol.is_defined || symbol.is_alias || symbol.linkage == LINK_LOCAL) continue;
        bool code = symbol.kind == SYM_FUNC;
        bool grouped = shared_rodata && symbol.kind==SYM_VAR && symbol.read_only &&
                       !symbol.is_tls && !symbol.explicit_section;
        bool bss = symbol.section == SEC_BSS;
        unsigned size = 0, begin = UINT32_MAX;
        bool relro = false, writable_reloc = false;
        bool local_relocs = gnu_split;
        unsigned align = function_alignment(env.compile_flags);
        if (code) {
            // COFF owns its COMDATs. Keep the original symbol section and
            // still run the shared data placement and reachability pass.
            if ((env.compile_flags & CF_A64_COFF) || !(env.compile_flags & CF_FUNC_SECTIONS) ||
                symbol.section != SEC_TEXT) continue;
        } else {
            if (symbol.kind != SYM_VAR || (!bss && symbol.section != SEC_DATA)) continue;
            if (!split && !symbol.is_tls && !symbol.read_only) {
                if (bss) keep_bss = true;
                else keep_data = true;
                continue;
            }
            if (symbol.type_id >= env.num_types) { fail(); return; }
            const TypeRec& type = env.types[symbol.type_id];
            align = symbol.object_align ? symbol.object_align : (type.align ? type.align : 1u);
            size = symbol.elf_size ? symbol.elf_size : type.size;
            // Promote standalone objects without changing the C type or its
            // member offsets. GCC skips this extra alignment under -Os.
            bool promote = gnu_split && !(env.compile_flags & CF_A64_OPT_SIZE) && !symbol.explicit_align;
            if (promote && (type.kind == TY_STRUCT || type.kind == TY_UNION) && align < 8) {
                bool nondefault = symbol.elf_visibility ? symbol.elf_visibility != 1 :
                                  (env.compile_flags & CF_VIS_HIDDEN) != 0;
                bool local = symbol.linkage == LINK_STATIC || nondefault || !(env.compile_flags & CF_A64_PIC);
                align = local || size > 4 || align >= 4 ? 8 : 4;
            }
            // Only named arrays of scalars get the larger vector alignment.
            if (promote && (env.compile_flags & CF_A64_OPT) && type.kind == TY_ARRAY && align < 16) {
                unsigned base = type.base;
                while (base < env.num_types && env.types[base].kind == TY_ARRAY &&
                       env.types[base].base < base)
                    base = env.types[base].base;
                unsigned preferred = !symbol.compound_literal && size >= 16 && base < env.num_types &&
                                     ty_is_scalar(env.types[base]) ? 16 : 8;
                if (align < preferred) align = preferred;
            }
            bool reloc = false;
            if (!bss) {
                begin = (unsigned)symbol.val;
                if (begin > env.data_size || size > env.data_size-begin) { fail(); return; }
                for (unsigned r=0; r<env.num_data_relocs; ++r) {
                    const RelocRec& rr = env.data_relocs[r];
                    if (rr.src_sec < SEC_FIRST_CUSTOM && rr.offset >= begin && rr.offset-begin < size) {
                        reloc = true;
                        if (rr.target_kind == REL_SYM &&
                            (rr.target_id >= env.num_syms || env.syms[rr.target_id].linkage != LINK_STATIC))
                            local_relocs = false;
                        if (!local_relocs) break;
                    }
                }
            }
            // A relocation can occupy entirely zero placeholder bytes.
            // Only convert ordinary writable storage after checking every
            // initializer relocation, including those of nested aggregates.
            if (gnu_split && !bss && !reloc &&
                !symbol.read_only && !symbol.explicit_section && size &&
                a64_zero_data(env.data + begin, size)) {
                bss = true;
                begin = UINT32_MAX;
            }
            if (prune && !reloc && a64_discardable_readonly(symbol)) {
                symbol.is_defined = 0;
                symbol.linkage = LINK_LOCAL;
                continue;
            }
            // The fixed .rodata section is 16-byte aligned and has no
            // relocation table. Use custom sections for the other cases.
            if (!split && !grouped && !symbol.is_tls && !reloc && align <= 16) {
                unsigned dest = (env.rodata_size + align - 1) & ~(align - 1);
                if (dest > env.rodata_cap || size > env.rodata_cap-dest) { fail(); return; }
                for (unsigned i=env.rodata_size; i<dest; ++i) env.rodata[i] = 0;
                for (unsigned i=0; i<size; ++i) env.rodata[dest+i] = bss ? 0 : env.data[begin+i];
                env.rodata_size = dest + size;
                symbol.val = dest;
                symbol.section = SEC_RODATA;
                continue;
            }
            if (env.num_cdata_items >= env.max_cdata_items) { fail(); return; }
            relro = symbol.read_only && reloc && (env.compile_flags & CF_A64_PIC);
            writable_reloc = gnu_split && !symbol.read_only && reloc &&
                             (env.compile_flags & CF_A64_PIC);
        }
        const char* prefix = grouped ? ".rodata" : symbol.is_tls ?
                             (bss ? (split ? ".tbss." : ".tbss") : (split ? ".tdata." : ".tdata")) :
                             code ? ".text." : relro && local_relocs ? ".data.rel.ro.local." :
                             relro ? (split ? ".data.rel.ro." : ".data.rel.ro") :
                             writable_reloc ? (local_relocs ? ".data.rel.local." : ".data.rel.") :
                             symbol.read_only ? ".rodata." : bss ? ".bss." : ".data.";
        unsigned n = dev_strlen(prefix);
        unsigned len = (grouped || relro || symbol.is_tls) && !split ? 0 : (symbol.asm_name_len ? symbol.asm_name_len : symbol.name_len);
        unsigned sec = grouped ? rodata_sec : 0;
        if (!sec) {
            const char* nm = tu_str_ptr(env,src,symbol.asm_name_len ? symbol.asm_name_off : symbol.name_off);
            unsigned off = tu_alloc_synth(env, n + len + 1);
            if (off == UINT32_MAX) { fail(); return; }
            char* dst = env.synth_names + off;
            for (unsigned i=0; i<n; ++i) dst[i] = prefix[i];
            for (unsigned i=0; i<len; ++i) dst[n+i] = nm[i];
            dst[n+len] = 0;
            sec = tu_get_or_add_custom_sec(env,src,off|0x80000000u,n+len,code,symbol.read_only,
                                           bss,align,false,false,grouped);
            if (sec < SEC_FIRST_CUSTOM) { fail(); return; }
            if (grouped) rodata_sec=sec;
        }
        CustomSecRec& cs = env.custom_secs[sec-SEC_FIRST_CUSTOM];
        if (symbol.is_tls) {
            cs.is_tls = cs.is_write = 1;
            cs.is_nobits = bss;
        } else if (cs.is_tls) { fail(); return; }
        symbol.section = sec;
        if (code) continue;
        if (!bss) {
            for (unsigned r=0; r<env.num_data_relocs; ++r) {
                RelocRec& rr = env.data_relocs[r];
                if (rr.src_sec < SEC_FIRST_CUSTOM && rr.offset >= begin && rr.offset-begin < size)
                    rr.src_sec = sec;
            }
        }
        tu_upsert_cdata_item(env,id,begin,size,align,sec,true);
    }
    if (prune && rodata_sec) {
        a64_order_rodata_pair(env,rodata_sec);
        if (!live_code && !keep_bss && !(env.compile_flags & CF_A64_DWARF4)) {
            if (keep_data) a64_order_pointer_tables(env,rodata_sec);
            else a64_order_nested_tables(env,rodata_sec);
        }
    }
    if (prune && llvm && !split && !live_code && !keep_data && !keep_bss &&
        (env.compile_flags & CF_KERNEL_MODEL) && !(env.compile_flags & (CF_A64_PIC | CF_A64_DWARF4))) {
        if (env.rodata_size) a64_order_constant_rows(env);
        else if (!rodata_sec) a64_order_custom_tables(env);
    }
    // Initializers use .data as staging storage, including custom sections.
    // Keep the backing buffer for the ELF writer but omit unused sections'
    // payloads. Anonymous compound literals have section-relative references.
    for (unsigned r=0; r<env.num_data_relocs; ++r) {
        const RelocRec& rr = env.data_relocs[r];
        if (rr.target_kind == REL_DATA || rr.src_sec < SEC_FIRST_CUSTOM) keep_data = true;
        if (rr.target_kind == REL_BSS) keep_bss = true;
    }
    if (!keep_data) env.data_size = 0;
    if (!keep_bss) env.bss_size = 0;
}

#include "gpu_a64_forward.cuh"
#include "gpu_a64_call_sequence.cuh"

// A leaf wrapper can reuse its caller's LR when its only effect is a
// direct call forwarding its inputs. The unary pointer and floating-point
// matchers additionally handle a constant argument.
struct A64SiblingCall {
    const IrOp* call;
    const IrOp* literal;
    unsigned value;
    a64_forward::Projection moves;
    bool has_integer, null_second, scalar;

    __device__ __noinline__ bool match(const TuEnv& env, const TypeRec& ft,
                                      const IrOp* ops, unsigned n) {
        if ((env.compile_flags & CF_A64_GNU) && !(env.compile_flags & CF_A64_COFF)) {
            if (n==3 && ops[0].op==IR_A64_FWRITE) {
                literal=ops;
                call=ops+2;
                return true;
            }
            call=a64_forward::scalar(env,ft,ops,n,moves);
            if (call) { scalar=true; return true; }
        }
        if (n > 64 || ft.is_variadic || ft.members_count != 1 || ft.members_start >= env.num_params)
            return false;
        unsigned tid = env.params[ft.members_start].type_id;
        if (tid >= env.num_types) return false;
        unsigned fp = env.types[tid].kind;
        if (fp==TY_PTR) {
            call=a64_forward::match(env,ft,ops,n,null_second);
            return call!=nullptr;
        }
        if (fp != TY_F32 && fp != TY_F64) return false;
        if (ft.base != TID_F32 && ft.base != TID_F64) return false;
        unsigned width = fp == TY_F64 ? 8 : 4;
        uint32_t spills = 0, known = 0;
        bool test = false, leave = false;
        for (unsigned i=0; i<n; ++i) {
            const IrOp& op = ops[i];
            unsigned a=op.r1, b=op.r2;
            if ((op.flags & 0x30) || a>=32 || b>=32) return false;
            if (op.op == IR_NOP) continue;
            if (test && op.op != IR_SETCC) return false;
            if (op.op == IR_JMP && op.imm>i && op.imm<n) {
                i=op.imm-1;
                continue;
            }
            if (call) {
                if (op.op==IR_MOV_RM64 && a==RSP && b==RSP && !op.imm) continue;
                if (op.op==IR_LEAVE) { leave=true; continue; }
                return leave && op.op==IR_RET;
            }
            if (op.op==IR_PUSH && a==RBP && i==0) continue;
            if (op.op==IR_PROLOGUE_SUB_RSP) continue;
            if (op.op==IR_MOV_RR64 && (a==RBP || a==R11) && b==RSP) {
                known &= ~(1u<<a);
                continue;
            }
            if (op.op==IR_SUB_RI64 && a==RSP && op.imm==16) continue;
            if (op.op==IR_AND_RI64 && a==RSP && (int)op.imm==-16) continue;
            if (op.op==IR_MOV_MR64 && a==RSP && b==R11 && !op.imm) continue;
            bool store=op.op==(width==8 ? IR_MOVSD_MX : IR_MOVSS_MX);
            bool load=op.op==(width==8 ? IR_MOVSD_XM : IR_MOVSS_XM);
            if (store || load) {
                unsigned disp=0u-(unsigned)op.imm;
                if ((store ? a : b)!=RBP || (store ? b : a)!=0 ||
                    !disp || disp%width || disp/width>=32) return false;
                unsigned slot=1u<<(disp/width);
                if (load && !(spills & slot)) return false;
                spills |= slot;
                continue;
            }
            if ((op.op==IR_MOV_RI32 || op.op==IR_MOV_RI64) && !known && op.imm<=65535) {
                known=1u<<a;
                value=op.imm;
                continue;
            }
            if (op.op==IR_TEST_RR64 && a==b && (known & (1u<<a))) { test=true; continue; }
            if (test && op.op==IR_SETCC && a==CC_NE && known==(1u<<b)) {
                value=value!=0;
                test=false;
                continue;
            }
            if ((op.op==IR_MOV_RR64 || op.op==IR_MOV_RR32) && (known & (1u<<b))) {
                known |= 1u<<a;
                continue;
            }
            if (op.op!=IR_CALL_SYM || op.imm>=env.num_syms || op.aux) return false;
            const auto& sym=env.syms[op.imm];
            if (sym.kind!=SYM_FUNC || sym.type_id>=env.num_types) return false;
            const auto& to=env.types[sym.type_id];
            if (to.kind!=TY_FUNC || to.is_variadic || to.base!=ft.base ||
                (to.members_count!=1 && to.members_count!=2)) return false;
            unsigned floats=0;
            for (unsigned j=0; j<to.members_count; ++j) {
                unsigned k=env.types[env.params[to.members_start+j].type_id].kind;
                if (k==fp) ++floats;
                else if (k<TY_BOOL || k>TY_U64) return false;
            }
            if (floats!=1) return false;
            has_integer=to.members_count==2;
            if (has_integer && !(known & (1u<<RDI))) return false;
            call=&op;
        }
        return false;
    }

    __device__ void emit(A64Emitter& a) const {
        if (literal) {
            unsigned stream=literal->r1, page=stream==0 ? 1 : 0;
            if (stream && stream!=3) a.emit(0xaa0003e3 | stream<<16); // mov x3,xN
            a.reloc(literal[1],275); // ADR_PREL_PG_HI21
            a.emit(0x90000000 | page); // adrp xPage,literal
            if (!stream) a.emit(0xaa0003e3); // mov x3,x0
            a.imm(2,literal->aux);
            a.reloc(literal[1],277); // ADD_ABS_LO12_NC
            a.emit(0x91000000 | page<<5); // add x0,xPage,:lo12:literal
            a.imm(1,1);
        }
        moves.emit(a);
        if (null_second) a.emit(0xd2800001); // movz x1,#0
        if (has_integer) a.emit(0x52800000 | value<<5); // movz w0,#imm16
        a.reloc(*call,282); // R_AARCH64_JUMP26
        a.emit(0x14000000);
    }
};

// Positions are unused until instruction layout. Use them as an intrusive
// work list so the return check visits each reachable instruction once.
static __device__ __noinline__ bool a64_falls_through(const TuEnv& env, const IrOp* ops, unsigned n, unsigned* next) {
    for (unsigned i=0; i<n; ++i) next[i]=0;
    unsigned head=0;
    auto visit = [&](unsigned i) {
        if (i<n && !next[i]) {
            next[i]=head+1;
            head=i+1;
        }
    };
    visit(0);
    while (head) {
        unsigned i=head-1;
        head=next[i]-1;
        const auto& op=ops[i];
        if (op.op==IR_A64_FALLTHROUGH) return true;
        if (op.op==IR_UD2 || op.op==IR_RET) continue;
        if (op.op==IR_CALL_SYM && op.imm<env.num_syms && env.syms[op.imm].no_return) continue;
        if (op.op==IR_JMP || op.op==IR_JCC || op.op==IR_A64_JUMP_LABEL) visit(op.imm);
        if (op.op!=IR_JMP) visit(i+1);
    }
    return false;
}

// Return the visual column of a token that starts its line, expanding
// tabs at eight-column stops. Macro expansion can change this layout.
static __device__ int a64_indent(const TokenStreamSoA& ts, unsigned i) {
    unsigned at=ts.d_off[i], start=at;
    while (start && ts.d_src[start-1]!='\n' && ts.d_src[start-1]!='\0') {
        char c=ts.d_src[start-1];
        if (c!=' ' && c!='\t') return -1;
        --start;
    }
    unsigned col=0;
    while (start<at) col=ts.d_src[start++]=='\t' ? (col+8)&~7u : col+1;
    return col;
}

static __device__ __noinline__ bool a64_misleading_indent(const TokenStreamSoA& ts,
                                                            unsigned start, unsigned end) {
    for (unsigned i=start; i+3<end; ++i) {
        unsigned kind=ts.d_kind[i];
        if (kind!=TK_IF && kind!=TK_ELSE && kind!=TK_WHILE && kind!=TK_FOR) continue;
        unsigned body=i+1;
        if (kind!=TK_ELSE) {
            if (ts.d_kind[body]!=TK_LPAREN) continue;
            unsigned close=ts.d_match[body];
            if (close<=body || close>=end) continue;
            body=close+1;
        }
        // Limit the check to adjacent, unbraced, simple statements.
        unsigned semi=body;
        while (semi<end && semi-body<96) {
            unsigned k=ts.d_kind[semi];
            if (k==TK_LBRACE || k==TK_RBRACE || k==TK_IF || k==TK_FOR ||
                k==TK_WHILE || k==TK_DO || k==TK_SWITCH || k==TK_SEMI) break;
            ++semi;
        }
        if (semi==body || semi+1>=end || ts.d_kind[semi]!=TK_SEMI) continue;
        unsigned next=ts.d_kind[semi+1];
        if (next==TK_ELSE || next==TK_RBRACE || next==TK_CASE || next==TK_DEFAULT) continue;
        int outer=a64_indent(ts,i), inner=a64_indent(ts,body);
        if (outer>=0 && inner>outer && a64_indent(ts,semi+1)==inner) return true;
    }
    return false;
}

static __global__ void k_arch_d_lower_a64(
    FuncJob* jobs, unsigned count, const TuEnv* envs, const IrOp* ir,
    const IrFuncMeta* meta, uint32_t* positions, uint8_t* code, uint32_t* bumps,
    uint32_t code_cap, RelocRec* relocs, uint32_t reloc_cap, TokenStreamSoA ts, const TuDesc* tus,
    const unsigned* source_uses)
{
    unsigned j = blockIdx.x * blockDim.x + threadIdx.x;
    if (j>=count) return;
    FuncJob& job = jobs[j];
    job.code_len = job.reloc_count = job.bug_head = job.jump_head = 0;
    const TuEnv& env = envs[job.tu_id];
    if (job.func_flags & (16u|64u)) {
        job.warnings=0;
        if (job.func_flags & (FJ_RUST_FORWARD | FJ_RUST_COLD | FJ_RUST_PANIC)) {
            job.error_code=-118;
            atomicMin(bumps+40,j);
            return;
        }
        if ((env.warnings.enabled & AW_UNUSED_FUNCTION) && (job.func_flags & 16u) &&
            !(job.func_flags & (1u|32u|64u)) && job.sym_id<env.max_syms &&
            !env.syms[job.sym_id].is_referenced &&
            !source_uses[(size_t)job.tu_id*env.max_syms+job.sym_id]) {
            job.warnings=AW_UNUSED_FUNCTION;
            atomicMin(bumps+41,j);
        }
        return;
    }
    const uint8_t* kinds = ts.d_kind;
    uint64_t lock_warnings=env.warnings.enabled & (AW_THREAD | AW_THREAD_POINTER | AW_THREAD_BETA);
    if ((env.compile_flags & CF_A64_DWARF4) || lock_warnings) {
        job.debug_file = tus[job.tu_id].vfs_file_id;
        job.debug_line = 1;
        // Resolve the opening brace against this wave's preprocessor map.
        // Avoid a line-number allocation for every token of every input.
        if (!(job.func_flags & 256u) && job.body_start < ts.total_tokens) {
            unsigned at = ts.d_off[job.body_start], lo = 0, hi = ts.pp_count;
            while (lo < hi) {
                unsigned mid = lo+(hi-lo)/2;
                if (ts.pp_offsets[mid] <= at) lo = mid+1;
                else hi = mid;
            }
            if (lo && ts.pp_chunks[lo-1].tu_id == job.tu_id && ts.pp_chunks[lo-1].file_id >= 0) {
                const PpChunk& chunk = ts.pp_chunks[lo-1];
                job.debug_file = chunk.file_id;
                job.debug_line = chunk.line_start ? chunk.line_start : 1;
                for (unsigned k=ts.pp_offsets[lo-1]; k<at; ++k)
                    job.debug_line += ts.d_src[k]=='\n';
            }
        }
    }
    const TypeRec& ft = env.types[job.type_id];
    const IrFuncMeta fm = meta[j];
    const IrOp* ops = ir + fm.ir_off;
    uint32_t* off = positions + fm.ir_off;
    A64Emitter a{};
    a.env = &env;
    a.error = job.error_code;
    const bool quad_abs = fm.ir_len==1 && ops[0].op==IR_A64_FABS128;
    if (quad_abs) {
        if (!a64_quad_unary(env,ft)) a.error=-101;
        if (env.compile_flags & CF_NO_SSE) a.error=-105;
    } else if (!a64_abi_type(env, ft.base)) a.error=-101;
    if ((env.compile_flags & CF_NO_SSE) && ty_is_half(env.types[ft.base])) a.error=-105;
    for (unsigned i=0; i<ft.members_count; ++i) {
        unsigned tid=env.params[ft.members_start+i].type_id;
        if (!quad_abs && !a64_abi_type(env,tid)) a.error=-101;
        if (env.warnings.enabled & AW_PSABI) {
            bool separator=false;
            if (a64_simd_count(env,env.types[tid],&separator) && separator) job.warnings |= AW_PSABI;
        }
    }
    if (!fm.ir_len && !a.error) a.error=-98;
    const SymRec& fn = env.syms[job.sym_id];
    if (fn.linkage==LINK_GLOBAL && !fn.prior_declaration &&
        ((env.compile_flags & CF_FREESTANDING) || fn.name_hash!=decl_fnv1a_cstr("main")))
        job.warnings |= env.warnings.enabled & (AW_PROTOTYPE | AW_DECLARATION);
    if (!(job.func_flags & 256u) && job.body_end<ts.total_tokens) {
        if ((env.warnings.enabled & AW_OLD_STYLE) && job.body_start>=3 &&
            kinds[job.body_start-1]==TK_RPAREN && kinds[job.body_start-2]==TK_LPAREN &&
            kinds[job.body_start-3]==TK_IDENT && ts.d_val[job.body_start-3]==fn.name_hash)
            job.warnings |= AW_OLD_STYLE;
        if (env.warnings.enabled & AW_LOGICAL_OP) {
            // Restrict this check to complete, single-identifier operands.
            for (unsigned i=job.body_start+2; i+2<=job.body_end; ++i) {
                if ((kinds[i]!=TK_LAND && kinds[i]!=TK_LOR) ||
                    kinds[i-1]!=TK_IDENT || kinds[i+1]!=TK_IDENT ||
                    ts.d_val[i-1]!=ts.d_val[i+1]) continue;
                unsigned left=kinds[i-2], right=kinds[i+2];
                if ((left==TK_LPAREN || left==TK_RETURN || left==TK_ASSIGN) &&
                    (right==TK_RPAREN || right==TK_SEMI)) job.warnings |= AW_LOGICAL_OP;
            }
        }
        if (lock_warnings) job.warnings |= lock_warnings & a64_locks::check(env,ts,tus[job.tu_id],job);
        if ((env.warnings.enabled & AW_FMT_ATTR) &&
            a64_missing_format(env,ft,job,ts,tus[job.tu_id].tok_start))
            job.warnings |= AW_FMT_ATTR;
        if ((env.warnings.enabled & AW_INDENT) && a64_misleading_indent(ts,job.body_start+1,job.body_end))
            job.warnings |= AW_INDENT;
    }
    if (!a.error && (env.compile_flags & CF_ERR_RETURN) && a64_falls_through(env,ops,fm.ir_len,off))
        a.error=-108;
    bool panic=job.func_flags & FJ_RUST_PANIC;
    const bool force_frame=ts.rust && ts.rust_options.force_frame_pointers;
    if (force_frame && (env.compile_flags & CF_A64_UNWIND)) a.error=-118;
    if (!a.error && panic && !a64_rust::valid(ts,env,job,ops,fm.ir_len)) a.error=-118;
    bool sequence=!a.error && (panic || ops[0].op==IR_A64_CALL_SEQUENCE);
    A64SiblingCall tail{};
    bool sibling = !a.error && !sequence && !force_frame && (env.compile_flags & CF_A64_OPT3) &&
        !(env.compile_flags & (CF_NO_SSE | CF_A64_NO_TAIL)) && tail.match(env,ft,ops,fm.ir_len);
    A64Leaf leaf{};
    bool simple = !a.error && !sequence && (quad_abs || (env.compile_flags & (CF_A64_OPT | CF_A64_COFF))) && !sibling &&
        leaf.match(env,ft,ops,fm.ir_len);
    if (simple && force_frame) {
        // Only wrap straight-line leaves with one final return. Other
        // selectors can contain internal exits, so keep their ordinary IR.
        if (leaf.stores.count || leaf.lookup.table || leaf.indexed_pair ||
            leaf.copy.load || leaf.global.count) simple=false;
        for (unsigned i=0; i<leaf.count; ++i)
            if (leaf.code[i]==0xd65f03c0) simple=false;
    }
    // A typedef or record preceding a scalar sign operation can hide
    // volatile accesses or a complex type from the shared IR. Inspect
    // earlier declarations only after a match, declining opaque PCHs.
    if (simple && (ft.base==TID_F32 || ft.base==TID_F64)) {
        unsigned first=tus[job.tu_id].tok_start;
        if (env.pch_src || first>job.body_start || job.body_end>=ts.total_tokens) simple=false;
        for (unsigned i=first; simple && i<job.body_end; ++i)
            if (kinds[i]==TK_VOLATILE || kinds[i]==TK_COMPLEX) simple=false;
    }
    // The shared IR does not track volatile qualifiers on stack spills.
    // Retain the ordinary frame if any explicit access might be volatile.
    // Subtraction summaries already checked both bodies for volatile
    // accesses and proved the sole asm was an empty tied operand. The
    // binary128 parser accepts only a direct nonvolatile parameter. The
    // stdio fold also checked the declaration before replacing the call.
    if ((sibling && !tail.literal) || (simple && !quad_abs && ops[0].op!=IR_A64_SUB_COUNT)) {
        if ((job.func_flags & 256u) || job.body_end <= job.body_start+1) simple=sibling=false;
        else {
            if (simple && leaf.global.count && !a64_global_store::plain(
                    env,ts,tus[job.tu_id],job,leaf.global)) simple=false;
            if (simple && leaf.copy.load && !a64_alt_copy::plain(env,ts,tus[job.tu_id],job)) simple=false;
            if (simple && leaf.stores.count && !a64_constant_store::plain_slots(
                    env,ts,tus[job.tu_id],job,ft)) simple=false;
            if (sibling && tail.moves.count && !a64_forward::plain_wrapper(
                    env,ts,tus[job.tu_id],job,ft,tail.moves)) sibling=false;
            if (!tail.scalar && kinds[job.body_start+1] != TK_RETURN) sibling=false;
            unsigned start = job.body_start;
            while (start && kinds[start-1] != TK_SEMI && kinds[start-1] != TK_RBRACE) --start;
            for (unsigned i=start; i<job.body_end; ++i)
                if (kinds[i] == TK_VOLATILE || kinds[i] == TK_ASM) simple=sibling=false;
        }
    }
    a64_ratio::Plan ratio{};
    // The non-PIC kernel model binds definitions locally. Only this
    // model can substitute a same-TU body for a direct call here.
    bool guarded = !a.error && !sequence && !simple && !sibling && !force_frame &&
        (env.compile_flags & CF_A64_OPT) && (env.compile_flags & CF_KERNEL_MODEL) &&
        !(env.compile_flags & (CF_A64_PIC | CF_A64_UNWIND | CF_A64_DWARF4)) &&
        ratio.match(env,ts,tus[job.tu_id],jobs,count,meta,ir,j);
    // The fixed frame includes the x29/x30 pair, aligned locals and
    // register saves after allocation. Frameless paths bypass this IR.
    if (simple && force_frame && (env.warnings.enabled & AW_FRAME)) {
        job.frame_bytes=16;
        if (job.frame_bytes>env.warnings.frame_limit) job.warnings |= AW_FRAME;
    } else if (sequence && (env.warnings.enabled & AW_FRAME)) {
        job.frame_bytes=panic ? (env.rust_formatter ? 48 : 64) : (ops[0].r1==4 ? 32 : 16);
        if (job.frame_bytes>env.warnings.frame_limit) job.warnings |= AW_FRAME;
    } else if (!a.error && !sibling && !simple && (env.warnings.enabled & AW_FRAME)) {
        for (unsigned i=0; i<fm.ir_len; ++i) {
            if (ops[i].op!=IR_PROLOGUE_SUB_RSP) continue;
            job.frame_bytes=guarded ? 32u : 16u+unsigned(ops[i].imm);
            if (job.frame_bytes>env.warnings.frame_limit) job.warnings |= AW_FRAME;
            break;
        }
    }
    if (job.warnings) atomicMin(bumps+41,j);
    bool saves_lr = force_frame && simple;
    if (!a.error && !sibling && !simple && (env.compile_flags & CF_A64_PAC_RET)) {
        for (unsigned i=0; i<fm.ir_len; ++i) {
            const IrOp& op = ops[i];
            // A Rust leaf without a frameless fast path also spills LR.
            if ((ts.rust && op.op==IR_PUSH && op.r1==RBP) ||
                op.op == IR_CALL_SYM || op.op == IR_CALL_R64 || op.op == IR_A64_GUARD_CHECK ||
                ((env.compile_flags & CF_A64_PIC) && (op.op==IR_LEA_RIP_RELOC || op.op==IR_MOV_RIP_GOT) &&
                 op.r2==REL_SYM && op.imm<env.num_syms && env.syms[op.imm].is_tls)) { saves_lr = true; break; }
        }
    }
    a.entry(env.compile_flags, saves_lr && !(guarded && ratio.fallback));
    if (panic && !a.error) a64_rust::emit(a,ops,force_frame);
    else if (sequence) a64_call_sequence::emit(a,ops,fm.ir_len);
    else if (sibling) tail.emit(a);
    else if (simple) leaf.emit(a,nullptr,force_frame);
    else if (guarded) ratio.emit(a,saves_lr);
    else for (unsigned i=0; i<fm.ir_len && !a.error; ++i) {
        if ((env.compile_flags & CF_NO_SSE) && ((ops[i].op>=IR_MOVSD_RR && ops[i].op<=IR_CVTTSS2SI64) || ops[i].op==IR_A64_FCVT_SH || ops[i].op==IR_A64_FP ||
            (ops[i].op>=IR_A64_PMULL && ops[i].op<=IR_A64_STR_Q))) {
            a.error=-105;
            break;
        }
        off[i]=a.pos;
        if (a.optimize && ops[i].op == IR_JMP && ops[i].imm == i+1 && i+1 < fm.ir_len) continue;
        a.lower(ops[i],fm.ir_len-i,fm,off);
    }
    if (!a.error && a.pos >= (1u<<18) && !sibling && !simple && !guarded)
        a.relax(ops,fm.ir_len,off);
    if (!a.error) {
        unsigned bytes=a.pos*4, nr=a.nr;
        unsigned co=atomicAdd(bumps+2,(bytes+15u)&~15u), ro=atomicAdd(bumps+3,nr);
        if (bytes>code_cap || co>code_cap-bytes || nr>reloc_cap || ro>reloc_cap-nr) a.error=-99;
        else {
            a = {};
            a.env = &env;
            a.code = (uint32_t*)(code+co);
            a.rel = relocs+ro;
            a.entry(env.compile_flags, saves_lr && !(guarded && ratio.fallback));
            // Windows can omit unwind records only for verified frameless paths.
            if (env.compile_flags & CF_A64_COFF) {
                job.frame = {};
                job.frame.frameless = sibling || simple;
            }
            if (env.compile_flags & CF_A64_UNWIND) {
                job.frame = {};
                job.frame.pac = a.sign_return;
                job.frame.frameless = sibling || simple;
                job.frame.save_base = fm.callee_save_base;
                a.unwind = &job.frame;
            }
            uint32_t* next_site = &job.bug_head;
            uint32_t* next_jump = &job.jump_head;
            if (panic) a64_rust::emit(a,ops,force_frame);
            else if (sequence) a64_call_sequence::emit(a,ops,fm.ir_len);
            else if (sibling) tail.emit(a);
            else if (simple) leaf.emit(a,next_jump,force_frame);
            else if (guarded) ratio.emit(a,saves_lr);
            else for (unsigned i=0; i<fm.ir_len && !a.error; ++i) {
                if (ops[i].op==IR_A64_JUMP_LABEL || ops[i].op==IR_A64_ALTERNATIVE) {
                    A64JumpSite& site=a64_jump_site(env,ops[i].aux);
                    if (site.pc!=UINT32_MAX || site.replacement()!=(ops[i].op==IR_A64_ALTERNATIVE)) {
                        a.error=-102;
                        break;
                    }
                    if (!site.replacement()) {
                        if (site.key>=env.num_syms) { a.error=-102; break; }
                        site.target=4*off[ops[i].imm];
                        atomicOr((uint32_t*)&env.syms[site.key].is_referenced,4u);
                    }
                    site.pc=4*a.pos;
                    *next_jump=ops[i].aux;
                    next_jump=&site.next;
                }
                if (ops[i].op == IR_A64_SYSTEM && ops[i].aux) {
                    *next_site = ops[i].aux;
                    A64BugSite& site = a64_bug_site(env, ops[i].aux);
                    if (site.pc != UINT32_MAX) { a.error = -102; break; }
                    site.pc = 4*a.pos;
                    next_site = &site.next;
                }
                if (a.optimize && ops[i].op == IR_JMP && ops[i].imm == i+1 && i+1 < fm.ir_len) continue;
                a.lower(ops[i],fm.ir_len-i,fm,off);
            }
            if (!a.error && ts.rust && (env.compile_flags & CF_NO_SSE) &&
                !a64_rust::integer_code(a)) a.error=-105;
            if (!a.error && (job.func_flags & FJ_RUST_FORWARD) &&
                !a64_rust_forward(ts,env,job,a)) a.error=-118;
            job.code_off=co; job.code_len=bytes;
            job.reloc_off=ro; job.reloc_count=nr;
        }
    }
    if (a.error) {
        job.error_code=a.error;
        atomicMin(bumps+40,j);
    }
}
