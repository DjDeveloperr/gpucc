#pragma once

// Specialize two-argument unsigned division by the result of a call.
// The only predicates we can prove here are tests for zero, so four
// input classes suffice. Keep identities symbolic even on a zero path.
namespace a64_ratio {
enum Value : uint8_t { Unknown, Zero, One, X, Y, Call, QuotX, QuotY, Product };

struct Trace {
    const IrOp* call;
    Value numerator, factor, result;

    __device__ __noinline__ bool run(const IrOp* ops, unsigned n, unsigned nonzero) {
        if (n<8 || n>96 || ops[0].op!=IR_PUSH || ops[0].r1!=RBP ||
            ops[1].op!=IR_MOV_RR64 || ops[1].r1!=RBP || ops[1].r2!=RSP ||
            ops[2].op!=IR_PROLOGUE_SUB_RSP) return false;
        Value r[16]{}, saved=Unknown, test=Unknown;
        r[RDI]=X;
        r[RSI]=Y;
        bool pushed=false;
        unsigned frame=0;
        for (unsigned i=3; i<n; ++i) {
            const IrOp& o=ops[i];
            unsigned a=o.r1,b=o.r2;
            if (a>=16 || b>=16 || (o.flags & 0x30)) return false;
            if (o.op==IR_NOP) continue;
            if (o.op==IR_LEAVE) {
                if (frame || pushed || i+1>=n || ops[i+1].op!=IR_RET) return false;
                result=r[RAX];
                return result!=Unknown;
            }
            if (o.op==IR_JMP || o.op==IR_JCC) {
                if (o.imm<=i || o.imm>=n || frame) return false;
                bool take=true;
                if (o.op==IR_JCC) {
                    if (test<Zero || test>Call || (a!=CC_E && a!=CC_NE)) return false;
                    bool nz=test==One || (test>=X && (nonzero & (1u<<(test-X))));
                    take=nz==(a==CC_NE);
                }
                if (take) i=unsigned(o.imm)-1;
                test=Unknown;
                continue;
            }
            test=Unknown;
            // Recognize the recorder's complete call frame. Never discard
            // general stores, stack arguments or effects from another call.
            if (!frame && o.op==IR_MOV_RR64 && a==R11 && b==RSP) {
                r[R11]=Unknown; frame=1; continue;
            }
            if (frame==1 && o.op==IR_SUB_RI64 && a==RSP && o.imm==16) { frame=2; continue; }
            if (frame==2 && o.op==IR_AND_RI64 && a==RSP && int(o.imm)==-16) { frame=3; continue; }
            if (frame==3 && o.op==IR_MOV_MR64 && a==RSP && b==R11 && !o.imm) { frame=4; continue; }
            if (frame==4 && o.op==IR_CALL_SYM && !call && !o.aux && !b && r[RDI]==X && r[RSI]==Y) {
                call=&o;
                for (unsigned k=0;k<12;++k) if (k!=RBX) r[k]=Unknown;
                r[RAX]=Call;
                frame=5;
                continue;
            }
            if (frame==5 && o.op==IR_MOV_RM64 && a==RSP && b==RSP && !o.imm) { frame=0; continue; }
            if (a==RSP || a==RBP || (frame && (frame!=4 || o.op!=IR_MOV_RR64))) return false;
            if (o.op==IR_MOV_RR64) r[a]=r[b];
            else if (o.op==IR_TEST_RR64 && a==b) test=r[a];
            else if ((o.op==IR_MOV_RI64 || o.op==IR_MOV_RI32) && o.imm<=1) r[a]=o.imm ? One : Zero;
            else if (o.op==IR_XOR_RR32 && a==b) r[a]=Zero;
            else if (o.op==IR_PUSH && !pushed) { pushed=true; saved=r[a]; }
            else if (o.op==IR_POP && pushed) { r[a]=saved; pushed=false; }
            else if (o.op==IR_DIV64 && !numerator && r[RDX]==Zero &&
                     r[a]==Call && (r[RAX]==X || r[RAX]==Y)) {
                numerator=r[RAX];
                r[RDX]=Unknown;
                r[RAX]=numerator==X ? QuotX : QuotY;
            } else if (o.op==IR_IMUL_RR64 && !factor) {
                Value q=r[a], v=r[b];
                if (v==QuotX || v==QuotY) { v=r[a]; q=r[b]; }
                if ((q!=QuotX && q!=QuotY) || (v!=X && v!=Y)) return false;
                factor=v;
                r[a]=Product;
            } else return false;
        }
        return false;
    }
};

__device__ inline bool binary(const TuEnv& env, unsigned tid) {
    if (tid>=env.num_types) return false;
    const auto& t=env.types[tid];
    return t.kind==TY_FUNC && !t.is_variadic && t.members_count==2 &&
           env.types[t.base].kind==TY_U64 &&
           env.types[env.params[t.members_start].type_id].kind==TY_U64 &&
           env.types[env.params[t.members_start+1].type_id].kind==TY_U64;
}

__device__ inline bool eligible(const TuEnv& env, const TokenStreamSoA& ts,
                                const TuDesc& tu, const FuncJob& job) {
    if ((job.func_flags & (16u|64u|256u)) || !binary(env,job.type_id) ||
        job.body_end>=ts.total_tokens || job.body_start>=job.body_end) return false;
    unsigned start=job.body_start;
    while (start>tu.tok_start && ts.d_kind[start-1]!=TK_SEMI && ts.d_kind[start-1]!=TK_RBRACE) --start;
    for (unsigned i=start; i<job.body_end; ++i) {
        unsigned k=ts.d_kind[i];
        if (k==TK_ASM || k==TK_VOLATILE || k==TK_ATTRIBUTE) return false;
    }
    return true;
}

struct Plan {
    const IrOp* divisor;
    Value numerator, factor, fallback;

    __device__ bool guarded(const IrOp* ops, unsigned n) {
        for (unsigned m=0; m<8; ++m) {
            Trace t{};
            if (!t.run(ops,n,m)) return false;
            if ((m&3)==3) {
                if (t.result!=Product || !t.call || (divisor && (t.call!=divisor ||
                    t.numerator!=numerator || t.factor!=factor))) return false;
                divisor=t.call;
                numerator=t.numerator;
                factor=t.factor;
            } else if (t.call || (t.result!=Zero && !(t.result==X && !(m&1)) &&
                       !(t.result==Y && !(m&2)))) return false;
        }
        return true;
    }

    // A wrapper may substitute the first nonzero argument when the
    // computed product is zero. This includes wraparound and a quotient
    // of zero even when both inputs are nonzero.
    __device__ const IrOp* wrapper(const IrOp* ops, unsigned n) {
        const IrOp* call=nullptr;
        for (unsigned m=0; m<8; ++m) {
            Trace t{};
            if (!t.run(ops,n,m) || !t.call || (call && t.call!=call) || t.numerator) return nullptr;
            call=t.call;
            if (m&4) {
                if (t.result!=Call) return nullptr;
            } else if (m==3) {
                if (t.result!=X && t.result!=Y) return nullptr;
                fallback=t.result;
            } else if (m==0 ? t.result!=Zero && t.result!=X && t.result!=Y :
                       t.result!=(m==1 ? X : Y)) return nullptr;
        }
        return call;
    }

    __device__ __noinline__ bool match(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                      const FuncJob* jobs, unsigned count, const IrFuncMeta* meta,
                                      const IrOp* ir, unsigned j) {
        if (meta[j].ir_len>96 || !eligible(env,ts,tu,jobs[j])) return false;
        const auto* ops=ir+meta[j].ir_off;
        if (!guarded(ops,meta[j].ir_len)) {
            divisor=nullptr;
            auto* outer=wrapper(ops,meta[j].ir_len);
            if (!outer || outer->imm>=env.num_syms || tu.func_start>count ||
                tu.func_count>count-tu.func_start) return false;
            const auto& fn=env.syms[outer->imm];
            if (fn.kind!=SYM_FUNC || !fn.is_defined || fn.is_weak || fn.is_alias ||
                fn.no_return || fn.asm_name_len || !binary(env,fn.type_id)) return false;
            unsigned end=tu.func_start+tu.func_count,k=tu.func_start;
            while (k<end && jobs[k].sym_id!=outer->imm) ++k;
            if (k==end || k==j || jobs[k].tu_id!=jobs[j].tu_id ||
                !eligible(env,ts,tu,jobs[k]) || !guarded(ir+meta[k].ir_off,meta[k].ir_len)) return false;
            // A prototype can carry a noinline attribute even if the
            // definition has none. Accept only a lone GNU const marker.
            if (fn.prior_declaration) {
                bool named=false, attr=false;
                for (unsigned i=tu.tok_start;i<jobs[k].body_start;++i) {
                    unsigned kind=ts.d_kind[i];
                    if (kind==TK_SEMI || kind==TK_RBRACE) { named=attr=false; continue; }
                    if (kind==TK_IDENT && ts.d_val[i]==fn.name_hash) named=true;
                    if (kind==TK_ATTRIBUTE) {
                        if (i+5<jobs[k].body_start && ts.d_kind[i+1]==TK_LPAREN &&
                            ts.d_kind[i+2]==TK_LPAREN && ts.d_kind[i+3]==TK_CONST &&
                            ts.d_kind[i+4]==TK_RPAREN && ts.d_kind[i+5]==TK_RPAREN) i+=5;
                        else attr=true;
                    }
                    if (named && attr) return false;
                }
            }
        }
        if (!divisor || divisor->imm>=env.num_syms) return false;
        const auto& sym=env.syms[divisor->imm];
        return sym.kind==SYM_FUNC && !sym.no_return && binary(env,sym.type_id);
    }

    __device__ void emit(A64Emitter& a, bool pac) const {
        // The wrapper has a separate frameless exit. Its zero guards
        // must precede PACIASP so that path returns with the original LR.
        unsigned guard=a.pos;
        if (fallback) {
            a.emit(0); a.emit(0);
            if (pac) a.emit(0xd503233f);
        }
        a.emit(0xa9be7bfd); // stp x29,x30,[sp,#-32]!
        a.emit(0xa9014ff4); // stp x20,x19,[sp,#16]
        if (fallback) a.emit(0x910003fd); // mov x29,sp
        a.emit(0xaa0003f3); // mov x19,x0
        if (!fallback) {
            a.emit(0xaa1f03e0); // mov x0,xzr
            a.emit(0x910003fd);
            guard=a.pos;
            a.emit(0); a.emit(0);
            a.emit(0xaa1303e0); // mov x0,x19
        }
        a.emit(0xaa0103f4); // mov x20,x1
        a.reloc(*divisor,283);
        a.emit(0x94000000);
        unsigned num=numerator==X ? 19 : 20, mul=factor==X ? 19 : 20;
        a.emit(0x9ac00808 | num<<5); // udiv x8,xN,x0
        a.emit(0x9b007d00 | mul<<16 | (fallback ? 8 : 0)); // mul xD,x8,xM
        if (fallback) {
            a.emit(0xf100011f); // cmp x8,#0
            a.emit(0x9a880000 | (fallback==X ? 19 : 20)<<5); // csel x0,xN,x8,eq
        }
        unsigned exit=a.pos;
        a.emit(0xa9414ff4);
        a.emit(0xa8c27bfd);
        if (pac) a.emit(0xd50323bf);
        a.emit(0xd65f03c0);
        if (fallback) {
            exit=a.pos;
            a.emit(0xf100003f); // cmp x1,#0
            a.emit(0x9a810000); // csel x0,x0,x1,eq
            a.emit(0xd65f03c0);
        }
        if (a.code) {
            a.code[guard]=0xb4000000 | (exit-guard)<<5 | (fallback ? 0 : 19);
            a.code[guard+1]=0xb4000001 | (exit-guard-1)<<5;
        }
    }
};
} // namespace a64_ratio
