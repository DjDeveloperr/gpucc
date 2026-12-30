// Single-lane execution of the production lexer, C++ lowering, declaration
// parser, IR recorder and AArch64 code generator. Print only emitted words.
#include "emitter-test.hpp"
#include "gpu_cxx.cuh"
#include "lexer-helpers.h"
#include <cstdio>
#include <string>
#include <vector>

template<class T> T atomicOr(T* p, T v) { return std::atomic_ref(*p).fetch_or(v); }

static void check(std::string source, uint64_t flags, int expected, bool cxx=false) {
    const unsigned n=source.size()+1;
    source.resize(n+gpu_cxx::source_tail);
    std::vector<uint8_t> kind(n);
    std::vector<uint16_t> tf(n);
    std::vector<unsigned> off(n),len(n),match(n,UINT32_MAX);
    std::vector<uint64_t> val(n);
    TokenStreamSoA ts{};
    ts.d_src=source.data();
    ts.src_size=ts.cap_tokens=n;
    ts.src_cap=source.size();
    ts.d_kind=kind.data();
    ts.d_off=off.data();
    ts.d_len=len.data();
    ts.d_val=val.data();
    ts.d_flags=tf.data();
    ts.d_match=match.data();
    ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    for (unsigned i=0;i<ts.total_tokens;++i)
        lex_classify_and_store_one(ts.d_src,i,kind[i],tf[i],off[i],len[i],
                                   ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    if (cxx) {
        gpu_cxx::Symbol symbols[gpu_cxx::max_symbols];
        gpu_cxx::Parser parser{ts,symbols};
        assert(parser.lower());
    }
    std::vector<unsigned> stack;
    for (unsigned i=0;i<ts.total_tokens;++i) {
        if (kind[i]==TK_LPAREN || kind[i]==TK_LBRACE) stack.push_back(i);
        if (kind[i]==TK_RPAREN || kind[i]==TK_RBRACE) {
            match[i]=stack.back();
            match[stack.back()]=i;
            stack.pop_back();
        }
    }
    TuEnv env{};
    TypeRec types[64]{};
    FuncParamRec params[16]{};
    SymRec syms[8]{};
    std::vector<int32_t> heads(TU_SYM_HASH_CAP,-1);
    env.types=types;
    env.max_types=64;
    env.params=params;
    env.max_params=16;
    env.syms=syms;
    env.max_syms=8;
    env.sym_hash=heads.data();
    env.wave_src=ts.d_src;
    env.compile_flags=CF_AARCH64 | flags;
    env.single_threaded=1;
    tu_init_builtin_types(env);
    assert(!a64_abi_type(env,TID_F80)); // generic calls must still reject binary128
    FuncScratch scratch{};
    scratch.dscr.init();
    std::fill_n(scratch.local_hash,256,-1);
    TokCursor cur{&ts,0,ts.total_tokens,&scratch.dscr};
    unsigned definitions=0;
    while (cur.kind()!=TK_EOF) {
        if (cur.match(TK_SEMI)) continue;
        uint16_t attrs=0,alignment=0;
        unsigned name=UINT32_MAX;
        unsigned base=parse_type_specifiers(cur,env,attrs,alignment,0);
        FuncJob job{};
        job.type_id=parse_declarator(cur,env,base,name,false,0);
        assert(name!=UINT32_MAX && cur.kind()==TK_LBRACE);
        job.body_start=cur.pos;
        job.body_end=match[cur.pos];
        assert(job.body_end<ts.total_tokens);
        cur.pos=job.body_end+1;
        ++definitions;

        IrOp ops[128]{};
        FuncCompilerT<X64IrRec,false,false> fc{};
        fc.cur={&ts,job.body_start,job.body_end+1,&scratch.dscr};
        fc.env=&env;
        fc.sc=&scratch;
        fc.func_type_id=job.type_id;
        fc.a={ops,0,128};
        fc.compile_function();
        assert(!fc.a.overflow);
        job.error_code=fc.err_code;
        if (!fc.err_code)
            assert(fc.cur.pos==fc.cur.end && fc.a.pos==1 && ops[0].op==IR_A64_FABS128);
        IrFuncMeta fm{};
        fm.ir_len=fc.a.pos;
        unsigned positions[128]{}, bumps[48]{}, words[64]{};
        TuDesc tu{};
        RelocRec relocs[8]{};
        k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(words),
                           bumps,sizeof(words),relocs,8,ts,&tu,nullptr);
        assert(job.error_code==expected && job.reloc_count==0);
        if (expected) {
            assert(!job.code_len);
            continue;
        }
        assert(job.code_len==16);
        if (flags & CF_A64_UNWIND) assert(job.frame.frameless);
        const char* id=ts.d_src+off[name];
        printf(".global %.*s\n%.*s:\n",len[name],id,len[name],id);
        for (unsigned i=0;i<job.code_len/4;++i) printf(".inst 0x%08x\n",words[i]);
    }
    assert(definitions==(cxx ? 2u : 1u));
}

int main() {
    const char* direct="long double direct(long double x) { return __builtin_fabsl(x); }";
    check(direct,0,0);
    check(R"cpp(namespace std {
        inline constexpr long double abs(long double x) { return __builtin_fabsl(x); }
    }
    extern "C" long double wrapped(long double y) { return std::abs(y); }
    )cpp",CF_A64_OPT | CF_A64_OPT3 | CF_A64_GNU | CF_A64_UNWIND | CF_ERR_RETURN,0,true);
    check(direct,CF_NO_SSE,-105);
    check(direct,CF_A64_COFF,-101);
    for (auto bad : {
        "_Complex long double f(long double x) { return __builtin_fabsl(x); }",
        "long double f(long double x) { return x; }",
        "long double f(long double __builtin_fabsl) { return __builtin_fabsl(__builtin_fabsl); }",
        "long double f(volatile long double x) { return __builtin_fabsl(x); }",
        "long double f(double x) { return __builtin_fabsl(x); }",
        "long double f(long double x, ...) { return __builtin_fabsl(x); }",
        "long double f(long double x) { return __builtin_fabsl(y); }",
        "long double f(long double x) { return __builtin_fabsl(x,x); }",
        "long double f(long double x) { return __builtin_fabs(x); }",
        "long double f(long double x) { return __builtin_fabsl(x) + x; }",
        "long double f(long double x) { return __builtin_fabsl(x); return x; }",
        "double f(double x) { return __builtin_fabsl(x); }"
    }) check(bad,0,-101);
}
