// Compile a single wrapper using the device lexer, parser and recorder.
#include "emitter-test.hpp"
#include "gpu_a64_count.cuh"
#include "lexer-helpers.h"
#include <iostream>
#include <vector>

template<class T> T atomicOr(T* p,T v) { return std::atomic_ref(*p).fetch_or(v); }
// These wrappers have no inline assembly, so every lane votes false.
unsigned __ballot_sync(unsigned, bool v) { assert(!v); return 0; }
#include "reach.h"

int main(int argc,char** argv) {
    assert(argc==2);
    unsigned expected=std::atoi(argv[1]);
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
    env.compile_flags=CF_AARCH64|CF_A64_OPT|CF_A64_OPT3|CF_A64_UNWIND|CF_A64_GNU|CF_A64_PIC|CF_UNSIGNED_CHAR;
    uint8_t ro[256]={1,2,3};
    env.rodata=ro; env.rodata_size=3; env.rodata_cap=sizeof(ro);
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
    FuncCompilerT<X64IrRec,true,true> fc{};
    fc.cur={&ts,job.body_start,job.body_end+1,&scratch.dscr};
    fc.env=&env;
    fc.sc=&scratch;
    fc.a={ops,0,128};
    fc.func_sym_id=job.sym_id;
    fc.func_type_id=job.type_id;
    fc.compile_function();
    assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==job.body_end+1);
    IrFuncMeta fm{0,fc.a.pos};
    int print=tu_find_sym_ro(env,ts.d_src,heads,decl_fnv1a_cstr("fprintf"),"fprintf",7);
    int write=tu_find_sym_ro(env,ts.d_src,heads,decl_fnv1a_cstr("fwrite"),"fwrite",6);
    auto fold=[&] { return a64_stdio::fold(env,ts,tu,job,ops,fm); };
    assert(print>=0);
    if (!expected) {
        IrOp before[128];
        memcpy(before,ops,sizeof(ops));
        assert(!fold() && fm.ir_len==fc.a.pos && !memcmp(before,ops,sizeof(ops)));
        return 0;
    }
    assert(write>=0 && env.rodata_size==8 && !memcmp(ro,"\1\2\3abc\n",8));
    for (uint64_t bit:{CF_NO_BUILTIN,CF_FREESTANDING,CF_A64_NO_TAIL,CF_A64_COFF,
                       CF_A64_OPT3,CF_A64_OPT,CF_A64_GNU,CF_NO_SSE,CF_A64_TINY}) {
        env.compile_flags^=bit;
        assert(!fold());
        env.compile_flags^=bit;
    }
    for (int id:{print,write}) {
        auto saved=syms[id];
        syms[id].linkage=LINK_STATIC; assert(!fold()); syms[id]=saved;
        syms[id].is_defined=1; assert(!fold()); syms[id]=saved;
        syms[id].is_weak=1; assert(!fold()); syms[id]=saved;
        syms[id].is_alias=1; assert(!fold()); syms[id]=saved;
        syms[id].asm_name_len=1; assert(!fold()); syms[id]=saved;
        syms[id].type_id=UINT32_MAX; assert(!fold()); syms[id]=saved;
    }
    for (unsigned i=0;i<fm.ir_len;++i) {
        auto saved=ops[i];
        ops[i].op=IR_CALL_R64; assert(!fold()); ops[i]=saved;
        ops[i].flags=16; assert(!fold()); ops[i]=saved;
    }

    // Simulate an unclaimed prototype in the lazy declaration path.
    syms[write].type_id=UINT32_MAX;
    syms[write].val=5;
    unsigned map[32],front=0,alive=1,queue=0,tail=0,claims=0,index=0,num=0;
    std::fill_n(map,32,UINT32_MAX);
    blockDim.x=gridDim.x=1;
    k_reach_expand_block(ts,{},&job,&env,map,32,&front,1,&alive,&queue,&tail,&claims,&index,&num,32);
    assert(num==1 && claims==32 && index==5 && !syms[write].is_referenced);
    unsigned begin=a64_stdio::declaration(ts,0,job.body_start,syms[write]),end=begin;
    while (begin && kinds[begin-1]!=TK_SEMI) --begin;
    while (end<job.body_start && kinds[end]!=TK_SEMI) ++end;
    assert(end<job.body_start);
    DeferredFuncDecl df{0,begin,end+1,UINT32_MAX,(unsigned)write,UINT32_MAX};
    FuncParamRec scratch_params[8]{};
    run_deferred_func_decl_dev(ts,df,env,&job,scratch_params,8);
    assert(fold() && fm.ir_len==3 && ops[0].aux==expected && !memcmp(ro,"\1\2\3abc\n",8));
    job.func_flags|=4;
    blockDim.x=32;
    // Lane zero publishes completion last.
    for (int i=31;i>=0;--i) {
        threadIdx.x=i;
        k_post_ir_scan(ts.d_src,&env,nullptr,nullptr,&job,ops,&fm,nullptr,nullptr,1);
    }
    assert(!syms[print].is_referenced && (syms[write].is_referenced&4));
    unsigned bumps[48]{},positions[128]{},code[512]{};
    RelocRec rel[8]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(code),
                       bumps,sizeof(code),rel,8,ts,&tu,nullptr);
    assert(!job.error_code && job.frame.frameless && job.reloc_count==3);
    auto check=[&](unsigned i,unsigned type,unsigned at,unsigned kind,unsigned id) {
        auto& r=rel[i];
        assert((r.type+(r.type_hi<<8))==type && r.offset==at && r.target_kind==kind &&
               r.target_id==id && !r.addend);
    };
    check(0,275,ops[0].r1 && ops[0].r1!=3 ? 4 : 0,REL_RODATA,3);
    check(1,277,job.code_len-12,REL_RODATA,3);
    check(2,282,job.code_len-4,REL_SYM,write);
    std::cout.write((char*)code,job.code_len);
}
