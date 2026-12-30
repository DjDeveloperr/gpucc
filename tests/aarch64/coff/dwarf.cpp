// Run the device lowerer and COFF emitter on a single CPU lane. Keep the
// original and preprocessed buffers distinct, including their whitespace.
#include "../emitter-test.hpp"
#include "gpu_a64_coff.cuh"
#include "lexer-helpers.h"
#include <cstdio>
#include <string>

#undef __popc
unsigned __popc(unsigned x) { return __builtin_popcount(x); }
template<class T> T atomicOr(T* p, T v) { return std::atomic_ref(*p).fetch_or(v); }

static void save(const std::string& path, const void* buf, unsigned size) {
    FILE* f=fopen(path.c_str(),"wb");
    assert(f && fwrite(buf,1,size,f)==size && !fclose(f));
}

static void check(const std::string& dir, const std::string& label, std::string source,
                  std::string pp, bool identity, bool supported=true) {
    using namespace a64_coff;
    std::string path=dir+"/"+label+".c";
    save(path,source.data(),source.size());
    source+='\n'; // host VFS sentinel
    VfsFileEntry file{};
    file.path_len=path.size();
    file.data_len=source.size();
    TuDesc tu{};
    DebugInput in{&tu,&file,path.data(),source.data(),1,file.path_len,file.data_len};

    // Exercise the production token and declaration records, including the
    // exact name offset and hash used to bind the incoming argument.
    unsigned n=pp.size()+1;
    assert(n<=128);
    pp.resize(n+128);
    uint8_t kinds[128]{};
    unsigned offsets[128]{}, lengths[128]{}, match[128], open=0;
    uint16_t flags[128]{};
    uint64_t values[128]{};
    TokenStreamSoA ts{};
    ts.d_src=pp.data(); ts.src_size=n; ts.cap_tokens=128;
    ts.d_kind=kinds; ts.d_off=offsets; ts.d_len=lengths; ts.d_flags=flags;
    ts.d_val=values; ts.d_match=match;
    std::fill_n(match,128,UINT32_MAX);
    tu.tok_count=ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,kinds,offsets,lengths,values,flags);
    for (unsigned i=0; i<ts.total_tokens; ++i) {
        lex_classify_and_store_one(ts.d_src,i,kinds[i],flags[i],offsets[i],lengths[i],
                                   kinds,offsets,lengths,values,flags);
        if (kinds[i]==TK_LPAREN || kinds[i]==TK_LBRACE) open=i;
        if (kinds[i]==TK_RPAREN || kinds[i]==TK_RBRACE) { match[i]=open; match[open]=i; }
    }
    TuEnv e{};
    TypeRec types[64]{};
    FuncParamRec params[4]{};
    SymRec syms[4]{};
    int heads[TU_SYM_HASH_CAP];
    std::fill_n(heads,TU_SYM_HASH_CAP,-1);
    e.sym_hash=heads; e.wave_src=ts.d_src; e.single_threaded=1;
    e.compile_flags=required | CF_A64_OPT | CF_A64_DWARF4 | CF_A64_COFF_MAYTRAP;
    e.types=types; e.max_types=64;
    e.syms=syms; e.max_syms=4;
    e.params=params; e.max_params=4;
    tu_init_builtin_types(e);
    FuncJob j{};
    static FuncScratch scratch;
    scratch.dscr.init();
    run_tu_decl_pass_dev(ts,tu,e,&j,1,tu.func_count,&scratch.dscr);
    assert(!tu.error_code && tu.func_count==1);
    TypeRec& ft=types[j.type_id];

    // Post-allocation IR. The incoming signed int spill and reload have
    // been promoted to RBX. The leaf selector must eliminate both moves.
    IrOp ir[]={{IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},{IR_PROLOGUE_SUB_RSP},
               {IR_MOV_RI32,RAX,0,0,0,42},{IR_NOP},{IR_LEAVE},{IR_RET}};
    IrFuncMeta meta{};
    meta.ir_len=7;
    if (identity) {
        ir[2].imm=16;
        ir_reserve_callee_saves(ir,meta,1);
        ir[3]={IR_MOVSXD_RR,RBX,RDI};
        ir[4]={IR_MOVSXD_RR,RAX,RBX};
    } else if (ft.members_count) {
        ir[2].imm=16;
        ir[4]=ir[3];
        ir[3]={IR_MOV_MR32,RBP,RDI,0,0,uint64_t(-8)};
    }
    unsigned bumps[48]{}, positions[7]{};
    alignas(16) uint8_t code[16]{};
    RelocRec reloc{};
    blockDim.x=1;
    k_arch_d_lower_a64(&j,1,&e,ir,&meta,positions,code,bumps,sizeof(code),&reloc,1,ts,&tu,nullptr);
    assert(!j.error_code && j.code_len==(identity ? 4 : 8) && j.frame.frameless);
    uint8_t out[capacity];
    auto run=[&](unsigned cap=capacity) {
        auto r=write(e,ts,&j,1,code,sizeof(code),&reloc,1,out,cap,in);
        assert((r.error==ok)==(r.bytes!=0) && r.bytes<=cap);
        return r;
    };
    auto reject=[&]() { assert(run().error==debug_source); };
    if (!supported) { reject(); return; }
    for (auto mode : {"plain","ms","gnu"}) {
        e.compile_flags&=~(CF_FUNC_SECTIONS|CF_A64_COFF_MINGW|CF_A64_COFF_ASYNC);
        if (strcmp(mode,"plain")) e.compile_flags|=CF_FUNC_SECTIONS;
        e.compile_flags|=!strcmp(mode,"gnu") ? CF_A64_COFF_MINGW : CF_A64_COFF_ASYNC;
        Result r{};
        emit(&e,ts,&j,1,code,sizeof(code),&reloc,1,out,&r,in);
        assert(r.error==ok && r.text==j.code_len);
        save(dir+"/"+label+"-"+mode+".obj",out,r.bytes);
        out[r.bytes]=0x55;
        assert(run(r.bytes).error==ok && out[r.bytes]==0x55);
        assert(run(r.bytes-1).error==limit);
    }
    if (identity) {
        auto& p=params[ft.members_start];
        auto saved=p;
        tu.error_code=1; reject(); tu.error_code=0;
        unsigned start=ft.members_start;
        ft.members_start=UINT32_MAX; assert(run().error==abi); ft.members_start=start;
        ft.is_variadic=1; assert(run().error==abi); ft.is_variadic=0;
        ft.members_count=0; reject(); ft.members_count=1;
        p.type_id=TID_U32; reject(); p=saved;
        p.name_off=offsets[8]; reject(); p=saved;
        p.name_len=0; reject(); p=saved;
        p.name_hash^=1; reject(); p=saved;
        ts.d_val=nullptr; reject(); ts.d_val=values;
        values[8]^=1; reject(); values[8]^=1;
        unsigned use=offsets[8];
        offsets[8]=offsets[4]; reject(); offsets[8]=use;
        // Even matching token hashes cannot stand in for spelling.
        auto raw_use=source.rfind(pp.substr(use,lengths[8]));
        assert(raw_use!=std::string::npos);
        char first=pp[use];
        pp[use]=source[raw_use]='X'; reject();
        pp[use]=source[raw_use]=first;
        // A preprocessor mismatch at the declaration must fail even if
        // the remaining bytes still spell the same return expression.
        auto raw_decl=source.find(pp.substr(use,lengths[8]));
        assert(raw_decl<raw_use);
        source[raw_decl]='Y'; reject(); source[raw_decl]=first;
        // An otherwise valid constant leaf destroys the incoming W0.
        put(code,0x52800540); put(code+4,0xd65f03c0); j.code_len=8; reject();
        j.code_len=4; put(code,0xd65f03c0);
        assert(run().error==ok);
        return;
    }
    in.tu=nullptr; reject(); in.tu=&tu;
    tu.vfs_file_id=-1; reject(); tu.vfs_file_id=0;
    in.paths_size--; reject(); in.paths_size++;
    file.data_off=UINT32_MAX; reject(); file.data_off=0;
    file.path_off=UINT32_MAX; reject(); file.path_off=0;
    path[0]=0; reject(); path[0]='/';
    source[0]='#'; reject(); source[0]='\n';
    source[133]='X'; reject(); source[133]='d';
    j.debug_file=1; reject(); j.debug_file=0;
    j.body_end=10; reject(); j.body_end=9;
    ft.base=TID_U32; reject(); ft.base=TID_I32;
    kinds[3]=TK_INT_KW; reject(); kinds[3]=TK_VOID;
    lengths[7]=UINT32_MAX; reject(); lengths[7]=2;
    offsets[6]=UINT32_MAX; reject(); offsets[6]=23;
    ts.total_tokens=10; reject(); ts.total_tokens=11;
    put(code,0x52800020); reject(); put(code,0x52800540);
    assert(run().error==ok);
    // Vary the immediate, raw lengths and token offsets together. Even a
    // well-formed leaf must fail for an out-of-range or octal spelling.
    for (const char* digits : {"0","1","65535","65536","07","0x2a"}) {
        unsigned n=strlen(digits), value=strtoul(digits,nullptr,0);
        std::string raw="int debug_answer(void){return "+std::string(digits)+";}";
        in.data=raw.data();
        in.data_size=file.data_len=raw.size();
        ts.d_src=raw.data();
        ts.src_size=raw.size()+1;
        lengths[7]=n;
        for (unsigned i=8; i<=10; ++i) offsets[i]=30+n+i-8;
        put(code,value ? (0x52800000 | ((value & 65535)<<5)) : 0x2a1f03e0);
        if (value>65535 || (n>1 && digits[0]=='0')) reject();
        else assert(run().error==ok);
    }
}

int main(int argc, char** argv) {
    assert(argc==2);
    check(argv[1],"leaf",std::string(129,'\n')+"int debug_answer(void)\n{\n    return 42;\n}\n",
          "int debug_answer(void){return 42;}",false);
    check(argv[1],"identity",std::string(254,'\n')+
          "int\nforward_int(\n    int\n    input_7)\n{\n\treturn\n    input_7;\n}\n",
          "int forward_int(int input_7){return input_7;}",true);
    // Valid C, but different types, expression, or parameter lifetime.
    std::string u="int convert(unsigned x) { return x; }";
    std::string plus="int positive(int x) { return +x; }";
    std::string unused="int ignore(int x) { return 42; }";
    check(argv[1],"convert",u,u,true,false);
    check(argv[1],"positive",plus,plus,true,false);
    check(argv[1],"ignore",unused,unused,false,false);
}
