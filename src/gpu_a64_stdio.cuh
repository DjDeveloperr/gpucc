#pragma once

// A discarded fprintf(stream, literal) can use fwrite(literal, 1, n, stream).
// Prove the complete wrapper before the post-IR scan so that only the new
// call contributes to symbol liveness. Never synthesize a libc declaration.
namespace a64_stdio {
__device__ inline bool enabled(uint64_t flags) {
    constexpr uint64_t required=CF_AARCH64|CF_A64_GNU|CF_A64_OPT|CF_A64_OPT3;
    return (flags&required)==required &&
           !(flags&(CF_A64_COFF|CF_A64_TINY|CF_NO_SSE|CF_A64_NO_TAIL|CF_NO_BUILTIN|CF_FREESTANDING));
}

__device__ inline bool candidate(const TokenStreamSoA& ts, const FuncJob& f) {
    unsigned b=f.body_start, e=f.body_end;
    return b<e && e-b>=8 && e<ts.total_tokens && ts.d_kind[b+1]==TK_IDENT &&
           ts.d_val[b+1]==decl_fnv1a_cstr("fprintf") && ts.d_kind[b+2]==TK_LPAREN &&
           ts.d_kind[b+3]==TK_IDENT && ts.d_kind[b+4]==TK_COMMA && ts.d_kind[b+5]==TK_STR &&
           ts.d_kind[e-2]==TK_RPAREN && ts.d_kind[e-1]==TK_SEMI;
}

__device__ inline bool pointer_to(const TuEnv& env, unsigned id, unsigned base) {
    return a64_call_sequence::pointer(env,id) && env.types[id].size==8 && env.types[id].base==base;
}

__device__ inline unsigned declaration(const TokenStreamSoA& ts, unsigned lo, unsigned end,
                                       const SymRec& s) {
    unsigned hi=end;
    while (lo<hi) {
        unsigned mid=lo+(hi-lo)/2;
        if (ts.d_off[mid]<s.name_off) lo=mid+1;
        else hi=mid;
    }
    return lo<end && ts.d_off[lo]==s.name_off ? lo : end;
}

// The type table merges unsigned long with unsigned long long. Require
// the LP64 size type, either directly or through a simple typedef.
__device__ inline bool size_type(const TuEnv& env, const TokenStreamSoA& ts,
                                 unsigned first, unsigned end) {
    if (end<=first) return false;
    if (ts.d_kind[end-1]==TK_IDENT) {
        unsigned i=end-1;
        unsigned id=tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[i],
                                    ts.d_src+ts.d_off[i],ts.d_len[i]);
        if (id>=env.num_syms || env.syms[id].kind!=SYM_TYPEDEF || env.syms[id].type_id!=TID_U64)
            return false;
        end=declaration(ts,first,i,env.syms[id]);
        if (end==i) return false;
    }
    unsigned longs=0;
    bool uns=false;
    while (end>first) {
        unsigned k=ts.d_kind[--end];
        if (k==TK_LONG) ++longs;
        else if (k==TK_UNSIGNED) uns=true;
        else if (k!=TK_INT_KW) break;
    }
    return uns && longs==1;
}

// Pointee qualifiers and the distinction between plain and unsigned char
// are also lost in the shared IR. Check them on the actual prototypes.
__device__ inline bool inputs(const TuEnv& env, const TokenStreamSoA& ts, unsigned first,
                              unsigned end, const SymRec& s, bool print) {
    unsigned name=declaration(ts,first,end,s);
    if (name==end || ts.d_kind[name+1]!=TK_LPAREN || (!print && !size_type(env,ts,first,name)))
        return false;
    TokCursor cur{&ts,name+2,end};
    auto stream=[&] {
        cur.match(TK_STRUCT);
        return cur.match(TK_IDENT) && cur.match(TK_STAR);
    };
    auto comma=[&] {
        cur.match(TK_RESTRICT);
        cur.match(TK_IDENT);
        return cur.match(TK_COMMA);
    };
    if (print && (!stream() || !comma())) return false;
    bool qualified=cur.match(TK_CONST);
    if (!cur.match(print ? TK_CHAR_KW : TK_VOID) || (!qualified && !cur.match(TK_CONST)) ||
        !cur.match(TK_STAR) || !comma()) return false;
    if (print) return cur.kind()==TK_ELLIPSIS;
    for (unsigned i=0; i<2; ++i) {
        if (!cur.match(TK_IDENT))
            while (cur.kind()==TK_LONG || cur.kind()==TK_UNSIGNED || cur.kind()==TK_INT_KW) ++cur.pos;
        if (!size_type(env,ts,first,cur.pos) || !comma()) return false;
    }
    return stream();
}

__device__ inline bool prototype(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 unsigned end, unsigned id, unsigned file, bool print) {
    if (id>=env.num_syms) return false;
    const SymRec& s=env.syms[id];
    if (s.kind!=SYM_FUNC || s.linkage!=LINK_EXTERN || s.is_defined || s.is_weak || s.is_alias ||
        s.asm_name_len || s.no_return || s.type_id>=env.num_types ||
        !inputs(env,ts,tu.tok_start,end,s,print)) return false;
    const TypeRec& t=env.types[s.type_id];
    if (t.kind!=TY_FUNC || t.is_variadic!=print || t.members_count!=(print ? 2u : 4u) ||
        t.members_start>env.num_params || t.members_count>env.num_params-t.members_start) return false;
    const FuncParamRec* args=env.params+t.members_start;
    if (print)
        return t.base==TID_I32 && pointer_to(env,args[0].type_id,file) &&
               pointer_to(env,args[1].type_id,(env.compile_flags&CF_UNSIGNED_CHAR) ? TID_U8 : TID_I8);
    return t.base==TID_U64 && pointer_to(env,args[0].type_id,TID_VOID) &&
           args[1].type_id==TID_U64 && args[2].type_id==TID_U64 && pointer_to(env,args[3].type_id,file);
}

// Check every recorder operation, including the private argument spills.
// Only the stream parameter is read again, as a full-width pointer.
__device__ inline bool recorded(const TuEnv& env, const TypeRec& ft, const IrOp* p, unsigned n,
                                unsigned print, unsigned reg) {
    using a64_call_sequence::op;
    unsigned count=ft.members_count;
    if (n!=19+count || !a64_call_sequence::frame(p,n,((count+3)&~1u)*8)) return false;
    constexpr unsigned regs[]={RDI,RSI,RDX,RCX,R8,R9};
    for (unsigned i=0; i<count; ++i) {
        unsigned w=a64_forward::scalar_width(env,env.params[ft.members_start+i].type_id);
        if (!w || !op(p[3+i],w==8 ? IR_MOV_MR64 : IR_MOV_MR32,RBP,regs[i],0ull-8*(i+1))) return false;
    }
    p+=3+count;
    uint64_t stream=0ull-8*(count+1), text=stream-8;
    return op(p[0],IR_MOV_RM64,RAX,RBP,0ull-8*(reg+1)) &&
           op(p[1],IR_MOV_MR64,RBP,RAX,stream) &&
           op(p[2],IR_LEA_RIP_RELOC,RAX,REL_RODATA,p[2].imm) &&
           op(p[3],IR_MOV_MR64,RBP,RAX,text) &&
           op(p[4],IR_MOV_RR64,R11,RSP) && op(p[5],IR_SUB_RI64,RSP,0,16) &&
           op(p[6],IR_AND_RI64,RSP,0,uint64_t(-16)) && op(p[7],IR_MOV_MR64,RSP,R11) &&
           op(p[8],IR_MOV_RM64,RDI,RBP,stream) && op(p[9],IR_MOV_RM64,RSI,RBP,text) &&
           op(p[10],IR_MOV_RI32,RAX) && op(p[11],IR_CALL_SYM,0,REL_SYM,print) &&
           op(p[12],IR_MOV_RM64,RSP,RSP) && op(p[13],IR_MOVSXD_RR,RAX,RAX);
}

__device__ __noinline__ bool fold(const TuEnv& env, const TokenStreamSoA& ts, const TuDesc& tu,
                                 const FuncJob& f, IrOp* ir, IrFuncMeta& fm) {
    unsigned b=f.body_start, e=f.body_end;
    if (!enabled(env.compile_flags) || f.error_code || (f.func_flags&(16u|64u|256u|512u|1024u)) ||
        f.type_id>=env.num_types || b<tu.tok_start || !candidate(ts,f)) return false;
    const TypeRec& ft=env.types[f.type_id];
    if (!a64_forward::fixed_signature(env,ft) || ft.base!=TID_VOID || !ft.members_count) return false;
    unsigned reg=0;
    while (reg<ft.members_count && env.params[ft.members_start+reg].name_hash!=ts.d_val[b+3]) ++reg;
    if (reg==ft.members_count) return false;
    const FuncParamRec& param=env.params[ft.members_start+reg];
    if (!param.name_len || param.name_off>=ts.d_off[b] ||
        !dev_streq(ts.d_src+param.name_off,param.name_len,ts.d_src+ts.d_off[b+3],ts.d_len[b+3]))
        return false;
    // Volatile qualifiers disappear from the shared IR. Require an explicit
    // pointer declarator for the stream, excluding a volatile pointer typedef.
    unsigned i=b;
    while (i>tu.tok_start && ts.d_off[i-1]>param.name_off) --i;
    if (i<tu.tok_start+2 || ts.d_off[i-1]!=param.name_off || ts.d_kind[i-2]!=TK_STAR) return false;

    while (i>tu.tok_start && ts.d_kind[i-1]!=TK_SEMI && ts.d_kind[i-1]!=TK_RBRACE) --i;
    for (; i<b; ++i)
        if (ts.d_kind[i]==TK_VOLATILE || ts.d_kind[i]==TK_ASM || ts.d_kind[i]==TK_LBRACK) return false;

    unsigned fid=tu_find_sym_ro(env,ts.d_src,env.sym_hash,decl_fnv1a_cstr("FILE"),"FILE",4);
    if (fid>=env.num_syms || env.syms[fid].kind!=SYM_TYPEDEF) return false;
    unsigned file=env.syms[fid].type_id;
    if (file>=env.num_types || env.types[file].kind!=TY_STRUCT || !pointer_to(env,param.type_id,file))
        return false;
    unsigned print=tu_find_sym_ro(env,ts.d_src,env.sym_hash,decl_fnv1a_cstr("fprintf"),"fprintf",7);
    unsigned write=tu_find_sym_ro(env,ts.d_src,env.sym_hash,decl_fnv1a_cstr("fwrite"),"fwrite",6);
    IrOp* ops=ir+fm.ir_off;
    if (!prototype(env,ts,tu,b,print,file,true) || !prototype(env,ts,tu,b,write,file,false) ||
        !recorded(env,ft,ops,fm.ir_len,print,reg)) return false;

    // Measure all fragments, including bytes after an embedded NUL. Inspect
    // the decoder's actual output, so escaped '%' is also a format directive.
    TokCursor cur{&ts,b+5,e-2};
    for (unsigned k=cur.pos; k<cur.end; ++k)
        if (ts.d_kind[k]!=TK_STR || (ts.d_flags[k]&TF_WIDE)) return false;
    unsigned size=decode_literal(cur,1);
    IrOp literal=ops[5+ft.members_count];
    // GCC uses other builtins for zero or one byte. Bound the count to MOVZ.
    if (size<3 || size>65536 || env.storage_exhausted || !env.rodata ||
        env.rodata_size>env.rodata_cap || size>env.rodata_size || literal.imm>env.rodata_size-size)
        return false;
    const uint8_t* bytes=env.rodata+literal.imm;
    if (bytes[size-1]) return false;
    for (unsigned k=0; k<size-1; ++k)
        if (!bytes[k] || bytes[k]=='%') return false;

    ops[0]={IR_A64_FWRITE,(uint8_t)reg,0,0,size-1,0};
    ops[1]=literal;
    ops[2]={IR_CALL_SYM,0,REL_SYM,0,0,write};
    fm.ir_len=3;
    return true;
}
} // namespace a64_stdio
