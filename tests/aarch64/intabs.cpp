// Single-lane execution of the production lexer, C++ lowering, declaration
// parser, IR recorder and AArch64 code generator. Emit words and the call relocation.
#include "emitter-test.hpp"
#include "gpu_cxx.cuh"
#include "lexer-helpers.h"
#include <cstdio>
#include <fstream>
#include <string>
#include <vector>

template<class T> T atomicOr(T* p, T v) { return std::atomic_ref(*p).fetch_or(v); }

static void emit(std::string source, uint64_t flags) {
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
    {
        gpu_cxx::Symbol symbols[gpu_cxx::max_symbols];
        gpu_cxx::Parser parser{ts,symbols};
        assert(parser.lower());
    }
    std::vector<unsigned> stack;
    for (unsigned i=0;i<ts.total_tokens;++i) {
        if (kind[i]==TK_LPAREN || kind[i]==TK_LBRACE) stack.push_back(i);
        if (kind[i]==TK_RPAREN || kind[i]==TK_RBRACE) {
            assert(!stack.empty());
            match[i]=stack.back();
            match[stack.back()]=i;
            stack.pop_back();
        }
    }
    assert(stack.empty());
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
    FuncScratch scratch{};
    scratch.dscr.init();
    std::fill_n(scratch.local_hash,256,-1);
    TuDesc tu{};
    tu.tok_count=ts.total_tokens;
    FuncJob jobs[4]{};
    unsigned count=0;
    run_tu_decl_pass_dev(ts,tu,env,jobs,4,count,&scratch.dscr);
    assert(!tu.error_code && count==3);
    const char* names[]={"_ZStL3absn","wrapped","direct"};
    for (unsigned j=0;j<count;++j) {
        FuncJob& job=jobs[j];
        const auto& sym=syms[job.sym_id];
        assert(std::string(ts.d_src+sym.name_off,sym.name_len)==names[j]);
        assert(sym.linkage==(j==0 ? LINK_STATIC : LINK_GLOBAL));
        const auto& ft=types[job.type_id];
        assert(ft.kind==TY_FUNC && ft.base==TID_I128 && ft.members_count==1 &&
               !ft.is_variadic && params[ft.members_start].type_id==TID_I128);
        IrOp ops[256]{};
        FuncCompilerT<X64IrRec,false,false> fc{};
        fc.cur={&ts,job.body_start,job.body_end+1,&scratch.dscr};
        fc.env=&env;
        fc.sc=&scratch;
        fc.func_type_id=job.type_id;
        fc.func_sym_id=job.sym_id;
        fc.a={ops,0,256};
        fc.compile_function();
        assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==fc.cur.end);
        IrFuncMeta fm{};
        fm.ir_len=fc.a.pos;
        unsigned positions[256]{}, bumps[48]{}, words[1024]{};
        RelocRec relocs[8]{};
        k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(words),
                           bumps,sizeof(words),relocs,8,ts,&tu,nullptr);
        assert(!job.error_code && job.code_len && job.reloc_count==(j==1));
        if (j) printf(".global %s\n",names[j]);
        printf("%s:\n",names[j]);
        if (job.reloc_count) {
            const auto& r=relocs[0];
            assert(r.target_kind==REL_SYM && r.target_id==jobs[0].sym_id && !r.addend &&
                   (r.type | (r.type_hi<<8))==283 && r.offset<job.code_len &&
                   r.offset%4==0 && words[r.offset/4]==0x94000000);
            printf(".reloc .+%u,R_AARCH64_CALL26,%s\n",r.offset,names[0]);
        }
        for (unsigned i=0;i<job.code_len/4;++i) printf(".inst 0x%08x\n",words[i]);
    }
}

int main(int argc, char** argv) {
    assert(argc==2 || argc==3);
    const std::string mode=argv[1];
    assert(mode=="plain" || mode=="opt");
    const uint64_t opt=CF_A64_OPT | CF_A64_OPT3 | CF_A64_GNU | CF_NO_SSE | CF_ERR_RETURN;
    std::string body=R"cpp(  __extension__ inline constexpr __int128
  abs(__int128 __x) { return __x >= 0 ? __x : -__x; }
)cpp";
    if (argc>2) {
        std::ifstream in(argv[2]);
        assert(in);
        body.assign(std::istreambuf_iterator<char>(in),std::istreambuf_iterator<char>());
    }
    emit("namespace std {\n"+body+R"cpp(
    }
    extern "C" __int128 wrapped(__int128 y) { return std::abs(y); }
    extern "C" __int128 direct(__int128 x) { return x >= 0 ? x : -x; }
    )cpp",mode=="opt" ? opt : 0);
}
