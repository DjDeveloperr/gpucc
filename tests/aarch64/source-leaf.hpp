#pragma once
// Run the device C parser, recorder and AArch64 emitter on the host.
#include "emitter-test.hpp"
#include "lexer-helpers.h"
#include <iostream>
#include <vector>

// Lane zero runs the peephole pass. It cannot model warp-wide promotion.
#undef __popc
unsigned __popc(unsigned x) { return __builtin_popcount(x); }
void __syncwarp() {}
unsigned __any_sync(unsigned, bool v) { return v; }
template<class T> T __shfl_sync(unsigned,T v,int) { return v; }
template<class T> T __shfl_xor_sync(unsigned,T v,int) { return v; }
template<class T> T __shfl_down_sync(unsigned,T v,int) { return v; }
template<class T> T atomicOr(T* p,T v) { return std::atomic_ref(*p).fetch_or(v); }
template<class T> T atomicMax(T* p,T v) { T old=*p; *p=std::max(old,v); return old; }

template<class Test>
void with_leaf_source(uint64_t compile_flags, Test test) {
    static FuncScratch scratch;
    TuEnv env{};
    FuncJob job{};
    TypeRec types[128]{};
    SymRec syms[32]{};
    int heads[TU_SYM_HASH_CAP],tags[TU_SYM_HASH_CAP];
    std::fill_n(heads,TU_SYM_HASH_CAP,-1);
    std::fill_n(tags,TU_SYM_HASH_CAP,-1);
    env.sym_hash=heads; env.tag_hash=tags; env.syms=syms; env.max_syms=32;
    env.types=types; env.max_types=128; env.single_threaded=1;
    env.compile_flags=compile_flags;
    uint8_t data[2048]{}, rodata[2048]{};
    env.data=data; env.data_cap=sizeof(data);
    env.rodata=rodata; env.rodata_cap=sizeof(rodata);
    tu_init_builtin_types(env);
    FieldRec fields[16]{};
    env.fields=fields; env.max_fields=16;
    FuncParamRec params[16]{};
    env.params=params; env.max_params=16;
    std::string source((std::istreambuf_iterator<char>(std::cin)),{});
    unsigned n=source.size()+1;
    source.resize(n+128);
    std::vector<uint8_t> kinds(n);
    std::vector<uint32_t> off(n),len(n),match(n,UINT32_MAX);
    std::vector<uint16_t> flags(n);
    std::vector<uint64_t> val(n);
    TokenStreamSoA ts{};
    env.wave_src=ts.d_src=source.data();
    ts.src_size=ts.cap_tokens=n;
    ts.src_cap=source.size();
    ts.d_kind=kinds.data(); ts.d_off=off.data(); ts.d_len=len.data();
    ts.d_flags=flags.data(); ts.d_val=val.data(); ts.d_match=match.data();
    ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    std::vector<unsigned> stack;
    for (unsigned i=0;i<ts.total_tokens;++i) {
        lex_classify_and_store_one(ts.d_src,i,kinds[i],flags[i],off[i],len[i],
                                   ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
        unsigned k=kinds[i];
        if (k==TK_LPAREN || k==TK_LBRACE || k==TK_LBRACK) stack.push_back(i);
        if (k==TK_RPAREN || k==TK_RBRACE || k==TK_RBRACK) {
            assert(!stack.empty());
            match[i]=stack.back(); match[stack.back()]=i; stack.pop_back();
        }
    }
    assert(stack.empty());
    TuDesc tu{};
    tu.tok_count=ts.total_tokens;
    run_tu_decl_pass_dev(ts,tu,env,&job,1,tu.func_count,&scratch.dscr);
    assert(!tu.error_code && tu.func_count==1);
    scratch.dscr.init();
    std::fill_n(scratch.local_hash,256,-1);
    IrOp ops[128]{};
    FuncCompilerT<X64IrRec,false,false> fc{};
    fc.cur={&ts,job.body_start,job.body_end+1,&scratch.dscr};
    fc.env=&env;
    fc.sc=&scratch;
    fc.a={ops,0,128};
    fc.func_sym_id=job.sym_id;
    fc.func_type_id=job.type_id;
    fc.compile_function();
    assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==job.body_end+1);
    IrFuncMeta fm{0,fc.a.pos};
    test(env,ts,tu,job,ops,fm);
}
