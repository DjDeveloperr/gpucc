#pragma once

namespace a64_forward {
// Both matchers require the recorder's complete stack alignment sequence.
// The saved SP must be at [sp], with no outgoing stack arguments.
__device__ inline bool align_call(const IrOp* s, unsigned n) {
    return n>=4 && s[0].op==IR_MOV_RR64 && s[0].r1==R11 && s[0].r2==RSP &&
           s[1].op==IR_SUB_RI64 && s[1].r1==RSP && s[1].imm==16 &&
           s[2].op==IR_AND_RI64 && s[2].r1==RSP && s[2].imm==uint64_t(-16) &&
           s[3].op==IR_MOV_MR64 && s[3].r1==RSP && s[3].r2==R11 && !s[3].imm &&
           !((s[0].flags | s[1].flags | s[2].flags | s[3].flags) & 0x30);
}

// Four bits per register or aligned eight-byte slot. Zero is unknown,
// bits 0..2 identify an input and bit 3 proves its high word is intact.
// A wider reload never recovers bits lost to an earlier 32-bit copy.
struct Identities {
    uint64_t bits;

    __device__ unsigned get(unsigned i) const { return (bits >> (4*i)) & 15; }
    __device__ void set(unsigned i, unsigned id) {
        bits=(bits & ~(15ull << (4*i))) | (uint64_t(id) << (4*i));
    }
};

__device__ inline unsigned scalar_width(const TuEnv& env, unsigned id) {
    if (id>=env.num_types) return 0;
    const TypeRec& t=env.types[id];
    if (t.is_atomic || t.addr_space) return 0;
    if (t.kind==TY_PTR) return t.size==8 ? 8 : 0;
    return ty_is_int(t) && (t.size==4 || t.size==8) ? t.size : 0;
}

__device__ inline bool fixed_signature(const TuEnv& env, const TypeRec& f) {
    return f.kind==TY_FUNC && !f.is_variadic && f.members_count<=6 &&
           f.members_start<=env.num_params && f.members_count<=env.num_params-f.members_start &&
           (f.base==TID_VOID || f.base==TID_BOOL || scalar_width(env,f.base));
}

// Either project a contiguous range toward x0, or make room in w0
// for a constant Boolean by shifting all incoming X registers up one.
struct Projection {
    unsigned first, count;
    bool prepend, value;

    __device__ void emit(A64Emitter& a) const {
        auto copy=[&](unsigned dst, unsigned src) {
            a.emit(0xaa0003e0 | src<<16 | dst);
        };
        if (!prepend) {
            for (unsigned j=0; j<count; ++j) copy(j,first+j);
            return;
        }
        // Break the dependency chain of the top three copies using
        // the first free argument register, as in GNU's schedule.
        unsigned left=count;
        if (left>=3) {
            copy(left+1,left-2);
            copy(left,left-1);
            copy(left-2,left-3);
            copy(left-1,left+1);
            left-=3;
        }
        for (; left; --left) copy(left,left-1);
        a.emit(0x52800000 | unsigned(value)<<5);
    }
};

__device__ __noinline__ const IrOp* scalar(const TuEnv& env, const TypeRec& ft,
                                          const IrOp* ops, unsigned n, Projection& moves) {
    if (n<11 || n>64 || !fixed_signature(env,ft) ||
        ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
        ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP ||
        ops[2].r1!=RSP || (ops[2].imm&15) || ops[2].imm>UINT32_MAX ||
        ops[n-2].op!=IR_LEAVE || ops[n-1].op!=IR_RET) return nullptr;
    constexpr unsigned args[]={RDI,RSI,RDX,RCX,R8,R9};
    Identities regs{}, slots{};
    for (unsigned j=0; j<ft.members_count; ++j) {
        unsigned width=scalar_width(env,env.params[ft.members_start+j].type_id);
        if (!width) return nullptr;
        regs.set(args[j],j+1+(width==8 ? 8 : 0));
    }
    const Identities inputs=regs;
    // There are at most six scalar inputs, leaving identity 7 free.
    constexpr unsigned flag_id=7|8;
    bool frame=false, prepend=false, value=false;
    for (unsigned i=3; i<n-2; ++i) {
        const IrOp& op=ops[i];
        unsigned a=op.r1, b=op.r2;
        if (op.flags & 0x30) return nullptr;
        if (op.op==IR_NOP) continue;
        if (a>=16 || b>=16) return nullptr;
        // The recorder converts the literal to _Bool with a test and
        // setne. Track the normalized value through the same slots as
        // the other arguments, never inferring its position from syntax.
        if (!frame && !prepend && op.op==IR_MOV_RI64 && a==RAX && i+2<n-2 &&
            ops[i+1].op==IR_TEST_RR64 && ops[i+1].r1==a && ops[i+1].r2==a &&
            ops[i+2].op==IR_SETCC && ops[i+2].r1==CC_NE && ops[i+2].r2==a) {
            prepend=true;
            value=op.imm!=0;
            regs.set(a,flag_id);
            i+=2;
            continue;
        }
        if (!frame && align_call(ops+i,n-i)) {
            frame=true;
            regs.set(R11,0);
            i+=3;
            continue;
        }
        if (op.op==IR_CALL_SYM) {
            if (!frame || b!=REL_SYM || op.aux || op.imm>=env.num_syms) return nullptr;
            const SymRec& sym=env.syms[op.imm];
            if (sym.kind!=SYM_FUNC || sym.no_return || sym.type_id>=env.num_types) return nullptr;
            const TypeRec& to=env.types[sym.type_id];
            if (!fixed_signature(env,to) || ((prepend || ft.base!=TID_VOID) && ft.base!=to.base))
                return nullptr;
            unsigned first=0;
            if (prepend) {
                if (!ft.members_count || to.members_count!=ft.members_count+1 ||
                    env.params[to.members_start].type_id!=TID_BOOL || regs.get(RDI)!=flag_id)
                    return nullptr;
                for (unsigned k=0; k<n; ++k) if (ops[k].flags & 0x30) return nullptr;
            } else if (to.members_count>ft.members_count || to.base==TID_BOOL) return nullptr;
            else if (to.members_count<ft.members_count) {
                unsigned source=regs.get(RDI)&7;
                if (!to.members_count || source<2 || source-1>ft.members_count-to.members_count ||
                    ft.base!=to.base) return nullptr;
                first=source-1;
            }
            unsigned count=to.members_count-unsigned(prepend);
            for (unsigned j=0; j<count; ++j) {
                unsigned dst=j+unsigned(prepend);
                unsigned type=env.params[to.members_start+dst].type_id;
                unsigned width=scalar_width(env,type);
                unsigned id=inputs.get(args[first+j]);
                if (width!=((id&8) ? 8u : 4u) || regs.get(args[dst])!=id) return nullptr;
                if ((first || prepend) &&
                    (width!=8 || type!=env.params[ft.members_start+first+j].type_id)) return nullptr;
            }
            const IrOp& restore=ops[++i];
            if (restore.op!=IR_MOV_RM64 || restore.r1!=RSP || restore.r2!=RSP ||
                restore.imm || (restore.flags & 0x30)) return nullptr;
            ++i;
            // Only the low byte is part of the _Bool return value.
            if (to.base==TID_BOOL) {
                if (ops[i].op!=IR_MOVZX_RR8 || ops[i].r1!=RAX || ops[i].r2!=RAX) return nullptr;
                ++i;
            } else if (scalar_width(env,to.base)==4 && ops[i].r1==RAX && ops[i].r2==RAX &&
                       (ops[i].op==IR_MOVSXD_RR || ops[i].op==IR_MOV_RR32)) {
                // A 32-bit result may be normalized before return or discard.
                ++i;
            }
            if (!(i==n-2 && ft.base==TID_VOID) &&
                !(i==n-3 && ops[i].op==IR_JMP && ops[i].imm==n-2)) return nullptr;
            moves={first,(first || prepend) ? count : 0,prepend,value};
            return &op;
        }
        if (ir_is_store_local(op.op) || ir_is_load_local(op.op)) {
            bool store=ir_is_store_local(op.op);
            uint64_t off=0-op.imm;
            if ((store ? a : b)!=RBP || !off || (off&7) || off>128 || off>ops[2].imm ||
                (!store && (a==RSP || a==RBP))) return nullptr;
            unsigned slot=unsigned(off/8)-1;
            unsigned id=store ? regs.get(b) : slots.get(slot);
            if (!id) return nullptr;
            if (store) slots.set(slot,op.op==IR_MOV_MR64 ? id : id&7);
            else regs.set(a,op.op==IR_MOV_RM64 ? id : id&7);
        } else if (a==RSP || a==RBP) return nullptr;
        else if (op.op==IR_MOV_RR64 || op.op==IR_MOV_RR32 || op.op==IR_MOVSXD_RR) {
            unsigned id=regs.get(b);
            if (!id) return nullptr;
            regs.set(a,op.op==IR_MOV_RR64 ? id : id&7);
        } else if (a==RAX && (op.op==IR_MOV_RI32 || op.op==IR_MOV_RI64) && !op.imm) {
            // Clear AL for a zero-parameter call, or discard a constant zero.
            regs.set(RAX,0);
        } else return nullptr;
    }
    return nullptr;
}

// A typedef can hide a volatile spill or a different ABI class. For a
// projected signature, accept only direct integer and enum aliases whose
// declaration is available in this token stream.
__device__ inline bool integer_spec(unsigned k) {
    return k==TK_INT_KW || k==TK_LONG || k==TK_SIGNED || k==TK_UNSIGNED;
}

__device__ inline int alias_symbol(const TuEnv& env, const TokenStreamSoA& ts, unsigned use) {
    if (!env.sym_hash || !ts.d_src || !ts.d_val || !ts.d_off || !ts.d_len) return -1;
    int id=tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[use],
                          ts.d_src+ts.d_off[use],ts.d_len[use]);
    return id>=0 && env.syms[id].kind==SYM_TYPEDEF ? id : -1;
}

__device__ inline unsigned alias_declaration(const TuEnv& env, const TokenStreamSoA& ts,
                                              unsigned start, unsigned use) {
    int id=alias_symbol(env,ts,use);
    if (id<0) return UINT32_MAX;
    unsigned off=env.syms[id].name_off, lo=start, hi=use;
    while (lo<hi) {
        unsigned mid=lo+(hi-lo)/2;
        if (ts.d_off[mid]<off) lo=mid+1;
        else hi=mid;
    }
    const auto* k=ts.d_kind;
    if (lo==use || lo<=start || ts.d_off[lo]!=off || k[lo]!=TK_IDENT || k[lo+1]!=TK_SEMI)
        return UINT32_MAX;
    return lo;
}

__device__ inline bool plain_alias(const TuEnv& env, const TokenStreamSoA& ts,
                                   unsigned start, unsigned use, unsigned hops=0) {
    const auto* k=ts.d_kind;
    unsigned lo=alias_declaration(env,ts,start,use);
    // A chain of plain aliases may hide volatile or atomic qualifiers.
    // Follow only complete "typedef A B;" declarations in this TU.
    while (lo!=UINT32_MAX && hops && k[lo-1]==TK_IDENT) {
        if (lo<start+2 || k[lo-2]!=TK_TYPEDEF ||
            (lo>start+2 && k[lo-3]!=TK_SEMI && k[lo-3]!=TK_RBRACE)) return false;
        lo=alias_declaration(env,ts,start,lo-1);
        --hops;
    }
    if (lo==UINT32_MAX) return false;
    if (k[lo-1]==TK_RBRACE) {
        if (!ts.d_match) return false;
        unsigned open=ts.d_match[lo-1];
        if (open<=start || open>=lo-1 || k[open]!=TK_LBRACE) return false;
        lo=open;
        if (k[lo-1]==TK_IDENT) --lo;
        if (lo<=start || k[--lo]!=TK_ENUM) return false;
    } else {
        if (!integer_spec(k[lo-1])) return false;
        while (lo>start && integer_spec(k[lo-1])) --lo;
    }
    return lo>start && k[lo-1]==TK_TYPEDEF &&
           (lo-1==start || k[lo-2]==TK_SEMI || k[lo-2]==TK_RBRACE);
}

// IR omits volatile qualifiers. Check the parameter declarations and
// body, including typedefs of pointers and their pointees.
__device__ inline bool plain_slots(const TuEnv& env, const TokenStreamSoA& ts,
                                    const TuDesc& tu, const FuncJob& job) {
    const auto* k=ts.d_kind;
    unsigned first=tu.tok_start, start=job.body_start;
    if (env.pch_src || !env.sym_hash || start<=first || start>=job.body_end ||
        job.body_end>=ts.total_tokens || k[start-1]!=TK_RPAREN) return false;
    while (start>first && k[start-1]!=TK_SEMI && k[start-1]!=TK_RBRACE) --start;
    for (unsigned i=start;i<job.body_end;++i) {
        if (k[i]==TK_VOLATILE || k[i]==TK_ASM || k[i]==TK_TYPEDEF || k[i]==TK_TYPEOF ||
            k[i]==TK_ATTRIBUTE) return false;
        if (k[i]!=TK_IDENT) continue;
        if (ts.d_val[i]==decl_fnv1a_cstr("_Atomic")) return false;
        int id=tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[i],ts.d_src+ts.d_off[i],ts.d_len[i]);
        if (id<0 || env.syms[id].kind!=SYM_TYPEDEF) continue;
        if (a64_forward::plain_alias(env,ts,first,i,8)) continue;
        unsigned p=a64_forward::alias_declaration(env,ts,first,i);
        if (p==UINT32_MAX || p<=first+2 || k[--p]!=TK_STAR) return false;
        if (k[p-1]==TK_IDENT) {
            if (!a64_forward::plain_alias(env,ts,first,--p,8)) return false;
        } else {
            if (!a64_forward::integer_spec(k[p-1])) return false;
            while (p>first && a64_forward::integer_spec(k[p-1])) --p;
        }
        if (p<=first || k[p-1]!=TK_TYPEDEF ||
            (p>first+1 && k[p-2]!=TK_SEMI && k[p-2]!=TK_RBRACE)) return false;
    }
    return true;
}

// The recorder loses top-level qualifiers on private slots. Require named
// parameters, no local declarations and a single call with bare arguments.
// A preceding discarded constant (e.g. a disabled assertion) is harmless.
__device__ __noinline__ bool plain_wrapper(const TuEnv& env, const TokenStreamSoA& ts,
                                          const TuDesc& tu, const FuncJob& job,
                                          const TypeRec& ft, const Projection& moves) {
    unsigned pos=job.body_start;
    const auto* k=ts.d_kind;
    if (env.pch_src || pos<=tu.tok_start || pos>=job.body_end || job.body_end>=ts.total_tokens ||
        k[--pos]!=TK_RPAREN) return false;
    auto plain_type=[&]() {
        unsigned end=pos;
        while (pos>tu.tok_start) {
            unsigned token=k[pos-1];
            // An alias before an explicit star cannot qualify the pointer itself.
            bool pointee=moves.prepend && pos<end && k[pos]==TK_STAR;
            if (!integer_spec(token) && token!=TK_VOID && token!=TK_STAR && token!=TK_CONST &&
                !(pointee && token==TK_CHAR_KW) && !(moves.prepend && token==TK_BOOL) &&
                !(token==TK_IDENT && (pointee ? alias_symbol(env,ts,pos-1)>=0 :
                                     plain_alias(env,ts,tu.tok_start,pos-1)))) break;
            --pos;
        }
        return pos<end;
    };
    for (unsigned a=0; a<ft.members_count; ++a) {
        if (pos<=tu.tok_start || k[--pos]!=TK_IDENT || !plain_type() || pos<=tu.tok_start ||
            k[--pos]!=(a+1==ft.members_count ? TK_LPAREN : TK_COMMA)) return false;
    }
    if (pos<=tu.tok_start || k[--pos]!=TK_IDENT || !plain_type()) return false;
    while (pos>tu.tok_start && (k[pos-1]==TK_STATIC || k[pos-1]==TK_INLINE || k[pos-1]==TK_EXTERN)) --pos;
    if (pos>tu.tok_start && k[pos-1]!=TK_SEMI && k[pos-1]!=TK_RBRACE) return false;
    pos=job.body_start+1;
    auto take=[&](unsigned token) {
        if (pos>=job.body_end || k[pos]!=token) return false;
        ++pos;
        return true;
    };
    if (!moves.prepend)
        while (take(TK_LPAREN) || take(TK_RPAREN) || take(TK_VOID) || take(TK_INT) || take(TK_SEMI)) {}
    if (ft.base!=TID_VOID && !take(TK_RETURN)) return false;
    if (!take(TK_IDENT) || !take(TK_LPAREN)) return false;
    if (moves.prepend && (!take(TK_INT) || !ts.d_val || (ts.d_val[pos-1]!=0)!=moves.value ||
                          !take(TK_COMMA))) return false;
    for (unsigned i=0; i<moves.count; ++i)
        if ((i && !take(TK_COMMA)) || !take(TK_IDENT)) return false;
    return take(TK_RPAREN) && take(TK_SEMI) && pos==job.body_end;
}

// The unary pointer path also permits a first-field address and an extra null.
struct Values {
    unsigned pointer, zero;

    __device__ void copy(unsigned dst, Values src, unsigned bit) {
        pointer = (pointer & ~dst) | ((src.pointer & bit) ? dst : 0u);
        zero = (zero & ~dst) | ((src.zero & bit) ? dst : 0u);
    }
};

__device__ inline bool pointer_params(const TuEnv& env, const TypeRec& f) {
    if (f.kind!=TY_FUNC || f.is_variadic || f.members_start>env.num_params ||
        f.members_count>env.num_params-f.members_start) return false;
    for (unsigned i=0; i<f.members_count; ++i) {
        unsigned id=env.params[f.members_start+i].type_id;
        if (id>=env.num_types || env.types[id].kind!=TY_PTR || env.types[id].is_atomic ||
            env.types[id].addr_space) return false;
    }
    return true;
}

__device__ __noinline__ const IrOp* match(const TuEnv& env, const TypeRec& ft,
                                         const IrOp* ops, unsigned n, bool& second) {
    if (n<10 || n>64 || ft.members_count!=1 || !pointer_params(env,ft) ||
        (ft.base!=TID_I32 && ft.base!=TID_U32 && ft.base!=TID_I64 && ft.base!=TID_U64) ||
        ops[0].op!=IR_PUSH || ops[0].r1!=RBP || ops[1].op!=IR_MOV_RR64 ||
        ops[1].r1!=RBP || ops[1].r2!=RSP || ops[2].op!=IR_PROLOGUE_SUB_RSP) return nullptr;

    Values regs{1u<<RDI,0}, slots{};
    const IrOp* call=nullptr;
    bool frame=false, restored=false;
    for (unsigned i=3; i<n; ++i) {
        const IrOp& op=ops[i];
        unsigned a=op.r1, b=op.r2;
        if (a>=16 || b>=16 || (op.flags & 0x30)) return nullptr;
        if (op.op==IR_NOP) continue;
        if (call) {
            if (!restored) {
                if (op.op!=IR_MOV_RM64 || a!=RSP || b!=RSP || op.imm) return nullptr;
                restored=true;
                continue;
            }
            // AAPCS64 leaves the high half of a 32-bit result unspecified.
            if ((ft.base==TID_I32 || ft.base==TID_U32) && a==RAX && b==RAX &&
                (op.op==IR_MOVSXD_RR || op.op==IR_MOV_RR32)) continue;
            if (op.op==IR_JMP && op.imm>i && op.imm<n) {
                i=unsigned(op.imm)-1;
                continue;
            }
            return op.op==IR_LEAVE && i+1<n && ops[i+1].op==IR_RET ? call : nullptr;
        }

        if (!frame && align_call(ops+i,n-i)) {
            regs.copy(1u<<R11,{},0);
            frame=true;
            i+=3;
            continue;
        }
        if (op.op==IR_CALL_SYM) {
            if (!frame || b!=REL_SYM || op.aux || op.imm>=env.num_syms ||
                !(regs.pointer & (1u<<RDI))) return nullptr;
            const auto& sym=env.syms[op.imm];
            if (sym.kind!=SYM_FUNC || sym.no_return || sym.type_id>=env.num_types) return nullptr;
            const auto& to=env.types[sym.type_id];
            if (to.base!=ft.base || (to.members_count!=1 && to.members_count!=2) ||
                !pointer_params(env,to)) return nullptr;
            second=to.members_count==2;
            if (second && !(regs.zero & (1u<<RSI))) return nullptr;
            call=&op;
            continue;
        }
        unsigned dst=1u<<a, src=1u<<b;
        if (op.op==IR_MOV_MR64 || op.op==IR_MOV_RM64 || op.op==IR_LEA) {
            bool store=op.op==IR_MOV_MR64;
            unsigned off=0u-unsigned(op.imm);
            if ((store ? a : b)!=RBP || !off || (off&7) || off>256 ||
                off>ops[2].imm || (!store && (a==RSP || a==RBP))) return nullptr;
            unsigned slot=1u<<((off-1)/8);
            // Addressing a first field can materialize &param on the way
            // to reloading param. Require an immediate, full-width reload
            // into the same register so that the slot address never escapes.
            if (op.op==IR_LEA) {
                if (++i>=n || ops[i].op!=IR_MOV_RM64 || ops[i].r1!=a ||
                    ops[i].r2!=a || ops[i].imm || (ops[i].flags & 0x30)) return nullptr;
            }
            if (store) slots.copy(slot,regs,src);
            else regs.copy(dst,slots,slot);
        } else if (a==RSP || a==RBP) return nullptr;
        else if (op.op==IR_MOV_RR64) regs.copy(dst,regs,src);
        else if ((op.op==IR_MOV_RI64 || op.op==IR_MOV_RI32) && !op.imm)
            regs.copy(dst,{0,1},1);
        else return nullptr;
    }
    return nullptr;
}
} // namespace a64_forward
