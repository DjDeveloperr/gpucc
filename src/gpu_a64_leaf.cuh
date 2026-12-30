#pragma once
#include "gpu_a64_popcount.cuh"
#include "gpu_a64_power.cuh"
#include "gpu_a64_subtract.cuh"
#include "gpu_a64_reverse_compare.cuh"
#include "gpu_a64_predicate.cuh"
#include "gpu_a64_lookup.cuh"
#include "gpu_a64_indexed_pair.cuh"
#include "gpu_a64_fields.cuh"
#include "gpu_a64_zero_return.cuh"
#include "gpu_a64_sign.cuh"
#include "gpu_a64_constant_store.cuh"
#include "gpu_a64_alt_copy.cuh"
#include "gpu_a64_global_store.cuh"

// Select short, frameless integer expressions after register allocation.
// Value IDs describe the low 32 bits. Track zero-extension separately:
// a 64-bit right shift can see the high half, even for a 32-bit result.
struct A64Leaf {
    uint32_t code[20];
    unsigned count;
    a64_lookup::Plan lookup;
    const IrOp* literal;
    const IrOp* indexed_pair;
    a64_constant_store::Plan stores;
    a64_alt_copy::Plan copy;
    a64_global_store::Plan global;

    __device__ void emit(A64Emitter& a, uint32_t* jumps=nullptr, bool frame=false) const {
        // The forced-frame caller excludes plans with their own exits.
        if (frame) {
            a.emit(0xa9bf7bfd); // stp x29,x30,[sp,#-16]!
            a.addr(29,31,0);
        }
        if (copy.load) return copy.emit(a,jumps);
        if (global.count) return global.emit(a);
        if (stores.count) return stores.emit(a);
        if (lookup.table) return lookup.emit(a);
        if (indexed_pair) return a64_indexed_pair::emit(a,indexed_pair);
        if (literal) {
            a.reloc(*literal,275);
            a.emit(0x90000000); // adrp x0, literal
            a.reloc(*literal,277);
            a.emit(0x91000000); // add x0, x0, :lo12:literal
        }
        for (unsigned i=0; i<count; ++i) a.emit(code[i]);
        if (frame) {
            a.emit(0xa8c17bfd); // ldp x29,x30,[sp],#16
            if (a.sign_return) a.emit(0xd50323bf);
        }
        a.emit(0xd65f03c0);
    }
    __device__ bool mov(unsigned reg, unsigned value) {
        if (value <= 65535) code[count++] = 0x52800000 | value<<5 | reg;
        else if (~value <= 65535) code[count++] = 0x12800000 | (~value)<<5 | reg;
        else return false;
        return true;
    }

    // For x>0, (63-clz(x)) & ~1 == 62-(clz(x) & 62). Form the
    // initial bit with a right shift. Use the same unsigned comparison
    // for both conditional updates, shifting the next bit in parallel.
    __device__ void digit_loop(const IrOp& op) {
        constexpr unsigned x=0, y=8, m=9, trial=10, increment=11, zr=31;
        code[count++]=0xf100001f | op.aux<<10 | x<<5; // cmp x,limit
        code[count++]=0x54000002 | 2u<<5; // b.hs past ret
        code[count++]=0xd65f03c0;
        code[count++]=0xdac01000 | x<<5 | y; // clz
        code[count++]=0xd2800000 | 3u<<21 | (1u<<14)<<5 | m; // movz m,#0x4000,lsl #48
        code[count++]=0x92400000 | 63u<<16 | 4u<<10 | y<<5 | y; // and y,y,#62
        code[count++]=0x9ac02400 | y<<16 | m<<5 | m; // lsrv
        code[count++]=0xaa000000 | zr<<16 | zr<<5 | y;
        unsigned head=count;
        code[count++]=0x8b000000 | m<<16 | y<<5 | trial;
        code[count++]=0xeb00001f | trial<<16 | x<<5;
        code[count++]=0x9a800000 | m<<16 | 3u<<12 | zr<<5 | increment; // csel lo
        code[count++]=0xd340fc00 | op.r2<<16 | m<<5 | m;
        code[count++]=0x9a800000 | trial<<16 | 3u<<12 | zr<<5 | trial;
        code[count++]=0x8b400000 | y<<16 | op.r1<<10 | increment<<5 | y;
        code[count++]=0xcb000000 | trial<<16 | x<<5 | x;
        unsigned back=(head-count) & 0x7ffff;
        code[count++]=0xb5000000 | back<<5 | m; // cbnz
        code[count++]=0xaa000000 | y<<16 | zr<<5 | x;
    }

    enum Kind : uint8_t { Unknown, Input, Constant, Mask, Mul, Left, Right, Add, Sub, Or };
    struct Node {
        Kind kind;
        uint8_t x, y;
        unsigned imm;
    };
    struct Value {
        uint8_t id;
        bool zero_high;
    };

    __device__ bool select(const Node* nodes, unsigned root, unsigned bits) {
        unsigned mask = UINT32_MAX >> (32-bits);
        while (nodes[root].kind == Mask && (nodes[root].imm & mask) == mask)
            root = nodes[root].x;
        const Node& expr = nodes[root];
        const Node& l = nodes[expr.x];
        const Node& r = nodes[expr.y];
        if (expr.kind == Constant) return mov(0,expr.imm & mask);
        if (expr.kind == Input) {
            if (bits < 32) code[count++] = 0x53000000 | (bits-1)<<10; // uxtb/uxth
            return true;
        }
        if (expr.kind == Mask && l.kind == Input) {
            unsigned m = mask & expr.imm;
            if (!m) return mov(0,0);
            if (m & (m+1)) return false;
            if (m != UINT32_MAX) code[count++] = 0x12000000 | (31-__clz(m))<<10;
            return true;
        }
        if ((expr.kind == Add || expr.kind == Sub) && l.kind == Input && r.kind == Mul &&
            nodes[r.x].kind == Input) {
            unsigned factor = (expr.kind == Add ? r.imm : 0u-r.imm) & mask;
            if (!mov(8,factor)) return false;
            code[count++] = 0x1b080000; // madd w0,w0,w8,w0
            return true;
        }
        if (expr.kind == Add) {
            // (x & (2^s-1)) + (x >> s)*k = x + (x >> s)*(k-2^s).
            const Node& low = l.kind == Mul ? r : l;
            const Node& mul = l.kind == Mul ? l : r;
            const Node& high = nodes[mul.x];
            const Node& x = nodes[high.x];
            if (low.kind != Mask || mul.kind != Mul || high.kind != Right ||
                high.x != low.x || low.imm != (1u<<high.imm)-1) return false;
            unsigned m = x.kind == Input ? UINT32_MAX : x.imm;
            if (x.kind != Input && (x.kind != Mask || nodes[x.x].kind != Input ||
                (m & (m+1)) || m <= low.imm)) return false;
            unsigned last = 31-__clz(m);
            code[count++] = 0x53000008 | high.imm<<16 | last<<10; // ubfx
            if (!mov(9,(mul.imm - (1u<<high.imm)) & mask)) return false;
            unsigned base = 0;
            if (last < 31) {
                code[count++] = 0x1200000a | last<<10;
                base = 10;
            }
            code[count++] = 0x1b090100 | base<<10;
            return true;
        }
        if (expr.kind == Or) {
            // Pack a scaled quotient and a multiply-add residual. Both
            // operands share the same shift result. A narrow return only
            // observes the low bits, so the multiplier can be reduced too.
            const Node& shift = l.kind == Left ? l : r;
            const Node& sum = l.kind == Left ? r : l;
            const Node& scaled = nodes[sum.y];
            const Node& q = nodes[shift.x];
            const Node& prod = nodes[q.x];
            if (shift.kind != Left || (sum.kind != Sub && sum.kind != Add) ||
                nodes[sum.x].kind != Input || scaled.kind != Mul || scaled.x != shift.x ||
                q.kind != Right || prod.kind != Mul || nodes[prod.x].kind != Input) return false;
            if (!mov(8,prod.imm) || !mov(9,(sum.kind == Sub ? 0u-scaled.imm : scaled.imm) & mask))
                return false;
            code[count++] = 0x1b087c08; // mul w8,w0,w8
            code[count++] = 0x53007d08 | q.imm<<16;
            code[count++] = 0x1b090109; // madd w9,w8,w9,w0
            code[count++] = 0x2a080120 | shift.imm<<10;
            return true;
        }
        return false;
    }

    // A direct address return needs no frame. Keep the exact relocation
    // target even for embedded NULs that cannot use a mergeable section.
    __device__ bool literal_return(const TuEnv& env, const IrOp* ops, unsigned n) {
        if (n<6 || n>32 || (env.compile_flags & (CF_A64_TINY | CF_A64_COFF)) ||
            ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
            ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP) return false;
        for (unsigned i=3; i<n; ++i) {
            const IrOp& op=ops[i];
            if (op.flags & 0x30) return false;
            if (op.op==IR_NOP) continue;
            if (!literal && op.op==IR_LEA_RIP_RELOC && op.r1==RAX && !op.aux) {
                // A private block static is bound locally even in PIC. Keep
                // its symbol ID until section splitting and page relocation.
                if (op.r2==REL_SYM && op.imm<env.num_syms && op.imm<env.max_syms) {
                    const auto& s=env.syms[op.imm];
                    if (!s.function_static || s.kind!=SYM_VAR || s.linkage!=LINK_STATIC ||
                        !s.is_defined || s.is_tls || s.is_alias || s.is_weak || s.explicit_section ||
                        (s.section!=SEC_DATA && s.section!=SEC_BSS)) return false;
                } else if (op.r2!=REL_RODATA || op.imm>=env.rodata_size) return false;
                literal=&op;
                continue;
            }
            if (!literal) return false;
            if (op.op==IR_JMP && op.imm>i && op.imm<n) {
                i=op.imm-1;
                continue;
            }
            return op.op==IR_LEAVE && i+1<n && ops[i+1].op==IR_RET;
        }
        return false;
    }

    __device__ __noinline__ bool match(const TuEnv& env, const TypeRec& ft,
                                       const IrOp* ops, unsigned n) {
        if ((env.compile_flags & (CF_KERNEL_MODEL | CF_A64_COFF)) && !(env.compile_flags & CF_A64_GNU)) {
            if (unsigned word=a64_zero_return::select(env,ft,ops,n)) {
                code[count++]=word;
                return true;
            }
        }
        if ((env.compile_flags & CF_A64_COFF) && (ft.base==TID_F32 || ft.base==TID_F64)) {
            unsigned word;
            if (a64_sign::coff_unary(env,ft,ops,n,word)) {
                if (word) code[count++]=word;
                return true;
            }
        }
        if ((ft.base==TID_F32 || ft.base==TID_F64) && a64_sign::clear(env,ft,ops,n)) {
            code[count++]=ft.base==TID_F32 ? 0x1e20c000 : 0x1e60c000; // fabs s0,s0 or d0,d0
            return true;
        }
        if (n==1 && ops[0].op==IR_A64_FABS128) {
            // Only bit 127 changes, even for subnormals and signaling NaNs.
            code[count++]=0x9eae0009; // fmov x9,v0.d[1]
            code[count++]=0x9240f929; // and x9,x9,#0x7fffffffffffffff
            code[count++]=0x9eaf0120; // fmov v0.d[1],x9
            return true;
        }
        if (n==2 && ops[0].op==IR_A64_INDEXED_PAIR) {
            indexed_pair=ops;
            return true;
        }
        if (n==1 && ops[0].op==IR_A64_MEMBERSHIP) {
            count=a64_predicate::select(ops[0].imm,code);
            return true;
        }
        if (n==1 && ops[0].op==IR_A64_REVERSE_COMPARE) {
            count=a64_reverse_compare::select(ops[0],code);
            return true;
        }
        if (n==1 && ops[0].op==IR_A64_SUB_COUNT) {
            count=a64_subtract::select(ops[0],code);
            return true;
        }
        if (n==1 && ops[0].op==IR_A64_DIGIT_LOOP) {
            digit_loop(ops[0]);
            return true;
        }
        if (n==1 && ops[0].op==IR_A64_COUNT) {
            unsigned base=ops[0].r1==64 ? 0xdac00000 : 0x5ac00000;
            unsigned src=0;
            if (ops[0].aux<ops[0].r1) {
                code[count++]=0x2a0003e8; // clear unspecified upper argument bits
                src=8;
            }
            if (ops[0].r2) {
                code[count++]=base | src<<5 | 8; // rbit
                src=8;
            }
            code[count++]=base | 0x1000 | src<<5; // clz
            return true;
        }
        if (ft.base==TID_VOID && ft.members_count==3 && n>=46 && n<=51)
            return a64_alt_copy::select(env,ft,ops,n,copy);
        if (ft.base==TID_VOID && ft.members_count>=2 && n>=16 && n<=48 &&
            (env.compile_flags & CF_KERNEL_MODEL) && a64_global_store::select(env,ft,ops,n,global))
            return true;
        if (ft.base==TID_VOID && n<=48 && (env.compile_flags & CF_A64_GNU) &&
            a64_constant_store::select(env,ft,ops,n,stores)) return true;
        if (n<=64 && !ft.is_variadic && ft.members_count>=1 && ft.members_count<=2 &&
            (env.compile_flags & CF_A64_OPT)) {
            unsigned first=env.types[env.params[ft.members_start].type_id].kind;
            if (first==TY_PTR || first==TY_STRUCT) {
                count=a64_fields::select(env,ft,ops,n,code);
                if (count) return true;
            }
        }
        if (n>=16 && n<=96 && !ft.is_variadic && ft.members_count==3)
            return a64_lookup::select(env,ft,ops,n,lookup);
        if (n<=80 && !ft.is_variadic && ft.members_count==2 &&
            env.types[ft.base].kind==TY_U64 &&
            env.types[env.params[ft.members_start].type_id].kind==TY_U64 &&
            env.types[env.params[ft.members_start+1].type_id].kind==TY_U32) {
            count=a64_power::select(ops,n,code);
            return count!=0;
        }
        if (n<=128 && !ft.is_variadic && ft.members_count==1) {
            const auto& arg=env.types[env.params[ft.members_start].type_id];
            const auto& result=env.types[ft.base];
            if ((arg.kind==TY_U32 || arg.kind==TY_U64) && ty_is_int(result) && result.size>=4) {
                unsigned bits=a64_popcount::match(ops,n,arg.size*8);
                if (bits) {
                    count=a64_popcount::select(code,bits);
                    return true;
                }
            }
        }
        if (n>64 || ft.is_variadic || ft.members_count>1) return false;
        unsigned ret = env.types[ft.base].kind;
        if (ret==TY_PTR && !ft.members_count) return literal_return(env,ops,n);
        if (ret<TY_I8 || ret>TY_U32) return false;
        unsigned bits = env.types[ft.base].size * 8u;
        if (bits!=8 && bits!=16 && bits!=32) return false;
        Node nodes[16]{};
        Value regs[16]{}, stack[8]{};
        unsigned sp=0, spill=0, used=2;
        nodes[1].kind = Input;
        if (ft.members_count) {
            unsigned k = env.types[env.params[ft.members_start].type_id].kind;
            if (k<TY_I8 || k>TY_U32) return false;
            regs[RDI] = {1,false};
        }
        for (unsigned i=0; i<n; ++i) {
            const IrOp& op = ops[i];
            unsigned a=op.r1, b=op.r2, v=op.imm;
            if (op.flags & 0x30) return false;
            if (op.op==IR_NOP) continue;
            if (op.op==IR_JMP && op.imm>i && op.imm<n) { i=op.imm-1; continue; }
            if (op.op==IR_PUSH && i==0 && a==RBP) continue;
            if (op.op==IR_MOV_RR64 && a==RBP && b==RSP && i==1) continue;
            if (op.op==IR_PROLOGUE_SUB_RSP) continue;
            if (op.op==IR_LEAVE)
                return !sp && i+1<n && ops[i+1].op==IR_RET && select(nodes,regs[RAX].id,bits);
            if (op.op==IR_MOV_MR64 && a==RBP && b==RDI && !spill && (int)v<0 && regs[b].id==1) {
                spill=v;
                continue;
            }
            if (a>=16 || a==RBP || a==RSP || used>=16) return false;
            Value& dst = regs[a];
            if (op.op==IR_PUSH && sp<8) { stack[sp++]=dst; continue; }
            if (op.op==IR_POP && sp) { dst=stack[--sp]; continue; }
            if (op.op==IR_MOV_RI32 || op.op==IR_MOV_RI64) {
                nodes[used] = {Constant,0,0,v};
                dst = {(uint8_t)used++,op.op==IR_MOV_RI32 || op.imm==v};
                continue;
            }
            if (op.op==IR_SHL_I64 || op.op==IR_SHR_I64 || op.op==IR_SAR_I64) {
                if (!b || b>=32 || !dst.id || (op.op!=IR_SHL_I64 && !dst.zero_high)) return false;
                nodes[used] = {op.op==IR_SHL_I64 ? Left : Right,dst.id,0,b};
                dst = {(uint8_t)used++,op.op!=IR_SHL_I64};
                continue;
            }
            if (b>=16) return false;
            Value src = regs[b];
            if (op.op==IR_MOVZX_RM8 || op.op==IR_MOVZX_RM16) {
                if (!spill || b!=RBP || v!=spill) return false;
                unsigned m = op.op==IR_MOVZX_RM8 ? 255 : 65535;
                // Reuse a single ID for repeated loads of the same width.
                if (nodes[2].kind==Unknown) { nodes[2]={Mask,1,0,m}; ++used; }
                if (nodes[2].kind!=Mask || nodes[2].x!=1 || nodes[2].imm!=m) return false;
                dst={2,true};
                continue;
            }
            if (op.op==IR_MOV_RR32 || op.op==IR_MOV_RR64 || op.op==IR_MOVSXD_RR) {
                dst=src;
                if (op.op==IR_MOV_RR32) dst.zero_high=true;
                if (op.op==IR_MOVSXD_RR)
                    dst.zero_high=nodes[src.id].kind==Mask && nodes[src.id].imm<=INT32_MAX;
                continue;
            }
            if (op.op==IR_MOVZX_RR8 || op.op==IR_MOVZX_RR16 || op.op==IR_AND_RI32) {
                unsigned m = op.op==IR_MOVZX_RR8 ? 255 : op.op==IR_MOVZX_RR16 ? 65535 : v;
                if (op.op==IR_AND_RI32) src=dst;
                if (!src.id) return false;
                nodes[used]={Mask,src.id,0,m};
                dst={(uint8_t)used++,true};
                continue;
            }
            if (op.op==IR_IMUL_RRI64 && src.id) {
                nodes[used]={Mul,src.id,0,v};
                dst={(uint8_t)used++,false};
                continue;
            }
            if (!dst.id || !src.id) return false;
            Kind kind = op.op==IR_ADD_RR32 ? Add : op.op==IR_SUB_RR32 ? Sub :
                        op.op==IR_OR_RR32 ? Or : Unknown;
            if (kind==Unknown) return false;
            nodes[used]={kind,dst.id,src.id,0};
            dst={(uint8_t)used++,true};
        }
        return false;
    }
};
