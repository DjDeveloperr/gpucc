// Run the device lowerer and COFF emitter on a single CPU lane. Keep the
// original and preprocessed buffers distinct, including their whitespace.
#include "../emitter-test.hpp"
#include "gpu_a64_coff.cuh"
#include <cstdio>
#include <string>

template<class T> T atomicOr(T* p, T v) { return std::atomic_ref(*p).fetch_or(v); }

static void save(const std::string& path, const void* buf, unsigned size) {
    FILE* f=fopen(path.c_str(),"wb");
    assert(f && fwrite(buf,1,size,f)==size && !fclose(f));
}

int main(int argc, char** argv) {
    assert(argc==2);
    using namespace a64_coff;
    std::string dir=argv[1], path=dir+"/leaf.c";
    std::string source=std::string(129,'\n')+"int debug_answer(void)\n{\n    return 42;\n}\n";
    save(path,source.data(),source.size());
    source+='\n'; // host VFS sentinel
    VfsFileEntry file{};
    file.path_len=path.size();
    file.data_len=source.size();
    TuDesc tu{};
    tu.tok_count=11;
    tu.func_count=1;
    DebugInput in{&tu,&file,path.data(),source.data(),1,file.path_len,file.data_len};
    char pp[]="int debug_answer(void){return 42;}";
    uint8_t kinds[]={TK_INT_KW,TK_IDENT,TK_LPAREN,TK_VOID,TK_RPAREN,TK_LBRACE,
                     TK_RETURN,TK_INT,TK_SEMI,TK_RBRACE,TK_EOF};
    unsigned offsets[]={0,4,16,17,21,22,23,30,32,33,34};
    unsigned lengths[]={3,12,1,4,1,1,6,2,1,1,1};
    uint16_t flags[11]{};
    TokenStreamSoA ts{};
    ts.d_src=pp; ts.src_size=sizeof(pp); ts.total_tokens=11;
    ts.d_kind=kinds; ts.d_off=offsets; ts.d_len=lengths; ts.d_flags=flags;
    TuEnv e{};
    TypeRec types[TID_FIRST_CUSTOM+1]{};
    e.compile_flags=required | CF_A64_OPT | CF_A64_DWARF4 | CF_A64_COFF_MAYTRAP;
    e.types=types; e.max_types=TID_FIRST_CUSTOM+1;
    tu_init_builtin_types(e);
    TypeRec& ft=types[e.num_types++];
    ft.kind=TY_FUNC; ft.base=TID_I32;
    SymRec s{};
    e.syms=&s; e.max_syms=e.num_syms=1;
    s.kind=SYM_FUNC; s.linkage=LINK_GLOBAL; s.section=SEC_TEXT;
    s.type_id=TID_FIRST_CUSTOM; s.name_off=4; s.name_len=12; s.is_defined=1;
    FuncJob j{};
    j.type_id=s.type_id; j.body_start=5; j.body_end=9;
    IrOp ir[]={{IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},{IR_PROLOGUE_SUB_RSP},
               {IR_MOV_RI32,RAX,0,0,0,42},{IR_LEAVE},{IR_RET}};
    IrFuncMeta meta{};
    meta.ir_len=6;
    unsigned bumps[48]{}, positions[6]{};
    alignas(16) uint8_t code[16]{};
    RelocRec reloc{};
    blockDim.x=1;
    k_arch_d_lower_a64(&j,1,&e,ir,&meta,positions,code,bumps,sizeof(code),&reloc,1,ts,&tu,nullptr);
    assert(!j.error_code && j.code_len==8 && j.frame.frameless);
    uint8_t out[capacity];
    auto run=[&](unsigned cap=capacity) {
        auto r=write(e,ts,&j,1,code,sizeof(code),&reloc,1,out,cap,in);
        assert((r.error==ok)==(r.bytes!=0) && r.bytes<=cap);
        return r;
    };
    for (auto mode : {"plain","ms","gnu"}) {
        e.compile_flags&=~(CF_FUNC_SECTIONS|CF_A64_COFF_MINGW|CF_A64_COFF_ASYNC);
        if (strcmp(mode,"plain")) e.compile_flags|=CF_FUNC_SECTIONS;
        e.compile_flags|=!strcmp(mode,"gnu") ? CF_A64_COFF_MINGW : CF_A64_COFF_ASYNC;
        Result r{};
        emit(&e,ts,&j,1,code,sizeof(code),&reloc,1,out,&r,in);
        assert(r.error==ok && r.text==8);
        save(dir+"/leaf-"+mode+".obj",out,r.bytes);
        out[r.bytes]=0x55;
        assert(run(r.bytes).error==ok && out[r.bytes]==0x55);
        assert(run(r.bytes-1).error==limit);
    }
    auto reject=[&]() { assert(run().error==debug_source); };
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
