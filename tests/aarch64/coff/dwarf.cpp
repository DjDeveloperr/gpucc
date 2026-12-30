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
                  std::string pp, bool identity, a64_coff::Error expected=a64_coff::ok) {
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
    unsigned offsets[128]{}, lengths[128]{}, match[128], open[128], depth=0;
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
        if (kinds[i]==TK_LPAREN || kinds[i]==TK_LBRACE) open[depth++]=i;
        if (kinds[i]==TK_RPAREN || kinds[i]==TK_RBRACE) {
            assert(depth);
            match[i]=open[--depth]; match[match[i]]=i;
        }
    }
    assert(!depth);
    TuEnv e{};
    TypeRec types[64]{};
    FuncParamRec params[4]{};
    SymRec syms[4]{};
    int heads[TU_SYM_HASH_CAP];
    std::fill_n(heads,TU_SYM_HASH_CAP,-1);
    e.sym_hash=heads; e.wave_src=ts.d_src; e.single_threaded=1;
    e.compile_flags=required | CF_A64_OPT | CF_A64_DWARF4 | CF_A64_COFF_MAYTRAP |
                    CF_NO_BUILTIN | CF_FUNC_SECTIONS | CF_A64_COFF_ASYNC;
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

    IrOp ir[32]{};
    IrFuncMeta meta{};
    const bool fp=ft.base==TID_F32 || ft.base==TID_F64;
    if (identity && !fp) {
        // Post-allocation IR. The signed int spill and reload have been
        // promoted to RBX. The leaf selector must eliminate both moves.
        meta.ir_len=7;
        ir[0]={IR_PUSH,RBP};
        ir[1]={IR_MOV_RR64,RBP,RSP};
        ir[2]={IR_PROLOGUE_SUB_RSP,RSP,0,0,0,16};
        ir_reserve_callee_saves(ir,meta,1);
        ir[3]={IR_MOVSXD_RR,RBX,RDI};
        ir[4]={IR_MOVSXD_RR,RAX,RBX};
        ir[5]={IR_LEAVE};
        ir[6]={IR_RET};
    } else {
        // A constant return never reloads its incoming spill, so it cannot
        // meet the allocator's two-use threshold. The allocator excludes
        // FP spills from integer promotion. Lower the recorded IR.
        scratch.dscr.init();
        std::fill_n(scratch.local_hash,256,-1);
        FuncCompilerT<X64IrRec,false,false> fc{};
        fc.cur={&ts,j.body_start,j.body_end+1,&scratch.dscr};
        fc.env=&e;
        fc.sc=&scratch;
        fc.a={ir,0,32};
        fc.func_sym_id=j.sym_id;
        fc.func_type_id=j.type_id;
        fc.compile_function();
        assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==j.body_end+1);
        meta.ir_len=fc.a.pos;
    }
    if (fp && expected!=split_frame) {
        unsigned word;
        auto matches=[&] { return a64_sign::coff_unary(e,ft,ir,meta.ir_len,word); };
        assert(matches() && (word==0)==identity);
        ir[meta.ir_len-2].flags=1; // branch target marked by the allocator
        assert(matches());
        for (unsigned i=0; i<meta.ir_len; ++i) {
            auto saved=ir[i];
            ir[i].op=IR_CALL_SYM; assert(!matches()); ir[i]=saved;
            ir[i].flags=16; assert(!matches()); ir[i]=saved;
            ir[i].imm^=1; assert(!matches()); ir[i]=saved;
            ir[i].r2^=1; assert(!matches()); ir[i]=saved;
        }
        if (!identity) {
            auto op=ir[5].r1;
            ir[5].r1=A64Fp::Sqrt; assert(!matches()); ir[5].r1=op;
        }
        e.compile_flags&=~CF_A64_COFF; assert(!matches()); e.compile_flags|=CF_A64_COFF;
        e.compile_flags|=CF_NO_SSE; assert(!matches()); e.compile_flags&=~CF_NO_SSE;
    }
    unsigned bumps[48]{}, positions[32]{};
    alignas(16) uint8_t code[256]{};
    RelocRec reloc{};
    blockDim.x=1;
    k_arch_d_lower_a64(&j,1,&e,ir,&meta,positions,code,bumps,sizeof(code),&reloc,1,ts,&tu,nullptr);
    assert(!j.error_code && j.code_len);
    if (expected==split_frame) assert(!j.frame.frameless && j.code_len>8);
    else assert(j.code_len==(identity ? 4 : 8) && j.frame.frameless);
    uint8_t out[capacity];
    auto run=[&](unsigned cap=capacity) {
        auto r=write(e,ts,&j,1,code,sizeof(code),&reloc,1,out,cap,in);
        assert((r.error==ok)==(r.bytes!=0) && r.bytes<=cap);
        return r;
    };
    auto reject=[&]() { assert(run().error==debug_source); };
    if (expected!=ok) { assert(run().error==expected); return; }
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
    if (ft.members_count) {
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
        if (fp) {
            unsigned op=instruction(code);
            if (!identity) {
                put(code,op ^ 0x400000); reject(); // wrong precision
                put(code,op ^ (0x1e214000 ^ 0x1e20c000)); reject(); // wrong sign operation
                put(code,0xd65f03c0); j.code_len=4; reject();
                j.code_len=8; put(code,op);
            }
            unsigned use=identity ? 8 : kinds[8]==TK_MINUS ? 9 : 10;
            values[use]^=1; reject(); values[use]^=1;
            auto raw_use=source.rfind(pp.substr(offsets[use],lengths[use]));
            assert(raw_use!=std::string::npos);
            source[raw_use]^=1; reject(); source[raw_use]^=1;
            if (use==10) {
                values[8]^=1; reject(); values[8]^=1;
                auto& suffix=pp[offsets[8]+lengths[8]-1];
                suffix^=1; assert(run().error==abi); suffix^=1;
            }
            assert(run().error==ok);
            return;
        }
        if (!identity) {
            // The location change needs a verified W0 write, even if a
            // different prefix would also pass the leaf unwind checks.
            unsigned op=instruction(code);
            put(code,0x52800020); reject(); // mov w0,#1
            put(code,0x1e60c000); reject();
            put(code,0xd65f03c0); j.code_len=4; reject();
            put(code,op); j.code_len=8;
            kinds[8]=TK_IDENT; reject(); kinds[8]=TK_INT;
            values[8]^=1; reject(); values[8]^=1;
            auto raw=source.rfind(pp.substr(offsets[8],lengths[8]));
            assert(raw!=std::string::npos);
            source[raw]^=1; reject(); source[raw]^=1;
            assert(run().error==ok);
            return;
        }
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
        values[7]=value;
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
    check(argv[1],"ignore","int ignore(\n int original)\n{\n   return 42;\n}\n",
          "int ignore(int original){return 42;}",false);
    check(argv[1],"zero","int clear_value(int arg) { return 0; }",
          "int clear_value(int arg){return 0;}",false);
    check(argv[1],"high","int maximum(int in_9) { return 65535; }",
          "int maximum(int in_9){return 65535;}",false);
    check(argv[1],"pass","double pass(double value) { return value; }",
          "double pass(double value){return value;}",true);
    check(argv[1],"passf","float passf(float x) { return x; }",
          "float passf(float x){return x;}",true);
    check(argv[1],"neg","double negate(double x) { return -x; }",
          "double negate(double x){return-x;}",false);
    check(argv[1],"negf","float flip(float y) {\n  return\n    -y;\n}",
          "float flip(float y){return -y;}",false);
    check(argv[1],"abs","double magnitude(double value)\n{\n  return\n"+
          std::string(130,'\n')+"    __builtin_fabs(value);\n}",
          "double magnitude(double value){return __builtin_fabs(value);}",false);
    check(argv[1],"absf","float magf(float x) { return __builtin_fabsf(x); }",
          "float magf(float x){return __builtin_fabsf(x);}",false);
    // Valid C, but different types or expressions.
    std::string u="int convert(unsigned x) { return x; }";
    std::string plus="int positive(int x) { return +x; }";
    std::string octal="int octal(int x) { return 052; }";
    std::string paren="double paren(double x) { return -(x); }";
    std::string vol="double observe(volatile double x) { return -x; }";
    std::string narrow="double narrow(double x) { return __builtin_fabsf(x); }";
    check(argv[1],"volatile",vol,vol,false,a64_coff::split_frame);
    check(argv[1],"narrow",narrow,narrow,false,a64_coff::split_frame);
    check(argv[1],"paren",paren,paren,false,a64_coff::debug_source);
    check(argv[1],"convert",u,u,true,a64_coff::debug_source);
    check(argv[1],"positive",plus,plus,true,a64_coff::debug_source);
    check(argv[1],"octal",octal,octal,false,a64_coff::debug_source);
}
