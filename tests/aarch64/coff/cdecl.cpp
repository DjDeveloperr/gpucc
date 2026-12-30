// Exercise the device lexer, serial and deferred declaration parsers, and
// the COFF token gate as ordinary CPU functions.
#include "../emitter-test.hpp"
#include "gpu_a64_coff.cuh"
#include "lexer-helpers.h"
#include <string>
#include <vector>

static void check(std::string source, unsigned ret=0) {
    unsigned n=source.size()+1;
    source.resize(n+128);
    std::vector<uint8_t> kind(n);
    std::vector<uint16_t> flags(n);
    std::vector<unsigned> off(n),len(n),match(n,UINT32_MAX);
    std::vector<uint64_t> val(n);
    TokenStreamSoA ts{};
    ts.d_src=source.data(); ts.src_size=ts.cap_tokens=n; ts.src_cap=source.size();
    ts.d_kind=kind.data(); ts.d_off=off.data(); ts.d_len=len.data();
    ts.d_val=val.data(); ts.d_flags=flags.data(); ts.d_match=match.data();
    ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    for (unsigned i=0;i<ts.total_tokens;++i)
        lex_classify_and_store_one(ts.d_src,i,kind[i],flags[i],off[i],len[i],
                                   ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    assert(a64_coff::supported_tokens(ts)==bool(ret));
    if (!ret) return;

    TuEnv env{};
    TypeRec types[64]{};
    FuncParamRec params[16]{}, buf[4]{};
    SymRec syms[8]{};
    std::vector<int> heads(TU_SYM_HASH_CAP,-1);
    env.sym_hash=heads.data(); env.wave_src=ts.d_src; env.single_threaded=1;
    env.types=types; env.max_types=64; env.params=params; env.max_params=16;
    env.syms=syms; env.max_syms=8; env.compile_flags=a64_coff::required;
    tu_init_builtin_types(env);
    static FuncScratch scratch;
    TuDesc tu{};
    tu.tok_count=ts.total_tokens;
    FuncJob job{};
    run_tu_decl_pass_dev(ts,tu,env,&job,1,tu.func_count,&scratch.dscr);
    assert(!tu.error_code && tu.func_count==1 && env.num_syms==1);
    auto& s=syms[job.sym_id];
    assert(s.kind==SYM_FUNC && s.is_defined && std::string(ts.d_src+s.name_off,s.name_len)=="sample");
    auto verify=[&] {
        assert(s.type_id==job.type_id && job.type_id<env.num_types);
        const auto& ft=types[job.type_id];
        assert(ft.kind==TY_FUNC && ft.base==ret && ft.members_count==1 && !ft.is_variadic);
        assert(params[ft.members_start].type_id==ret);
    };
    verify();
    DeferredFuncDecl df{};
    df.end_pos=std::find(kind.begin(),kind.end(),TK_SEMI)-kind.begin()+1;
    assert(df.end_pos<ts.total_tokens);
    for (auto cap : {4u,0u}) {
        s.type_id=job.type_id=UINT32_MAX;
        run_deferred_func_decl_dev(ts,df,env,&job,buf,cap);
        verify();
    }

    // On ELF the exact same spelling remains an ordinary identifier.
    env.compile_flags=CF_AARCH64;
    unsigned pos=std::find(kind.begin(),kind.end(),TK_IDENT)-kind.begin();
    TokCursor cur{&ts,pos,df.end_pos};
    unsigned name=UINT32_MAX;
    assert(parse_declarator(cur,env,ret,name,false,0)==ret && name==pos && cur.pos==pos+1);
}

int main() {
    check("extern double __cdecl sample(double); double __cdecl sample(double x){return x;}",TID_F64);
    check("float __cdecl sample(float); float __cdecl sample(float x){return x;}",TID_F32);
    for (auto word : {"__stdcall","__fastcall","__thiscall","__vectorcall","__regcall","__cdeclx","__CDECL"})
        check(std::string("int ")+word+" f(void){return 1;}");
    for (auto bad : {"__cdecl f(void);","int __cdecl;","int __cdecl x;",
                     "int __cdecl (*p)(void);","int __cdecl __cdecl f(void);",
                     "int f(int __cdecl x);","int f(void){int __cdecl g(void);return 0;}",
                     "int f(void){return __cdecl g();}","int f(void){return 0; __try {}}",
                     "int __cdecl f(int,...);","long __cdecl f(void);",
                     "int __cdecl f(void) __attribute__((weak));"})
        check(bad);
}
