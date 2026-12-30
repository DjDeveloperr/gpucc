// CPU unit test of the device routine with the post-lowering records for
// fixture.c. The production compiler never includes this CUDA shim.
#include "gpu_a64_coff.cuh"
#include <cassert>
#include <cstdio>
#include <initializer_list>

int main(int argc, char** argv) {
    assert(argc==2);
    TuEnv e{};
    TypeRec types[24]{};
    FuncParamRec param{};
    SymRec syms[8]{};
    uint8_t data[16]={17}, rodata[4]={9};
    e.compile_flags=a64_coff::required | CF_A64_OPT | CF_A64_OPT3;
    e.types=types; e.max_types=24;
    tu_init_builtin_types(e);
    e.params=&param; e.max_params=e.num_params=1;
    param.type_id=TID_F64;
    types[18].kind=TY_FUNC; types[18].base=TID_I32;
    types[19].kind=TY_FUNC; types[19].base=TID_F64; types[19].members_count=1;
    types[20]=types[TID_VOIDPTR]; types[20].base=TID_I32;
    e.num_types=21;
    e.syms=syms; e.max_syms=8;
    e.data=data; e.data_cap=e.data_size=16;
    e.rodata=rodata; e.rodata_cap=e.rodata_size=4;
    e.bss_size=4;
    char names[256]{};
    TokenStreamSoA ts{};
    ts.d_src=names;
    auto add=[&](const char* name, unsigned type, unsigned section, unsigned off=0) {
        auto& s=syms[e.num_syms++];
        s.kind=types[type].kind==TY_FUNC ? SYM_FUNC : SYM_VAR;
        s.linkage=section ? LINK_GLOBAL : LINK_EXTERN;
        s.section=section; s.is_defined=section!=0;
        s.val=off; s.type_id=type;
        s.name_off=ts.src_size; s.name_len=strlen(name);
        memcpy(names+ts.src_size,name,s.name_len);
        ts.src_size+=s.name_len;
    };
    add("answer",18,SEC_TEXT);
    syms[0].is_inline_asm=2; // trivial constant marker
    add("scale",19,SEC_UNDEF);
    add("forward_scale",19,SEC_TEXT);
    add("initialized",TID_I32,SEC_DATA);
    add("zeroed",TID_I32,SEC_BSS);
    add("foreign_counter",TID_I32,SEC_UNDEF);
    add("counter_pointer",20,SEC_DATA,8);
    add("readonly_value",TID_I32,SEC_RODATA);
    FuncJob jobs[2]{};
    jobs[0].type_id=18; jobs[0].code_len=8;
    jobs[1].sym_id=2; jobs[1].type_id=19; jobs[1].code_off=8;
    jobs[1].code_len=4; jobs[1].reloc_count=1;
    jobs[0].frame.frameless=jobs[1].frame.frameless=1;
    uint8_t code[]={0x40,5,0x80,0x52,0xc0,3,0x5f,0xd6,0,0,0,0x14};
    RelocRec branch{0,1,0,26,REL_SYM,0,1};
    RelocRec ptr{8,5,0,R_X86_64_64,REL_SYM,SEC_DATA,0};
    e.data_relocs=&ptr; e.num_data_relocs=e.max_data_relocs=1;

    using namespace a64_coff;
    uint8_t out[capacity];
    Result res{};
    auto run=[&]() {
        emit(&e,ts,jobs,2,code,sizeof(code),&branch,1,out,&res,{});
        assert((res.error==ok)==(res.bytes!=0));
        return res.error;
    };
    assert(run()==ok && res.text==12);
    e.compile_flags|=CF_A64_COFF_MAYTRAP;
    assert(run()==ok && res.text==12);
    put(code,0x1e611800); // fdiv d0,d0,d1
    assert(run()==fp_sequence);
    put(code,0x1e60c000); // fabs d0,d0
    assert(run()==ok);
    put(code,0x52800540);
    e.compile_flags&=~CF_A64_COFF_MAYTRAP;
    e.compile_flags|=CF_A64_COFF_ASYNC;
    assert(run()==ok && res.text==12);
    FILE* f=fopen(argv[1],"wb");
    assert(f && fwrite(out,1,res.bytes,f)==res.bytes && !fclose(f));
    assert(write(e,ts,jobs,2,code,sizeof(code),&branch,1,out,res.bytes-1).error==limit);

    // Each bad prefix still ends in RET and is marked frameless. Check SP,
    // LR, x19, d8, a hidden BL and an invalid MOVZ shift separately.
    unsigned bad[]={0xd10043ff,0x5280001e,0x52800013,0x1e60c008,0x94000000,0x52c00000};
    for (auto op : bad) {
        put(code,op);
        assert(run()==async_frame);
    }
    unsigned moves[]={0x52bfffe0,0x12800000,0x2a1f03e0,0xaa1f03e0};
    for (auto op : moves) {
        put(code,op);
        assert(run()==ok);
    }
    put(code,0x52800540);
    code[11]=0x94; assert(run()==async_frame); code[11]=0x14;
    branch.offset=4; assert(run()==relocation); branch.offset=0;
    uint8_t tail[12]{};
    put(tail+4,0x14000000);
    put(tail,0xd2800001); assert(async_leaf(tail,8,true));
    put(tail,0x52800540); assert(async_leaf(tail,8,true));
    put(tail,0xd280001e); assert(!async_leaf(tail,8,true));
    put(tail+8,0xd65f03c0); assert(!async_leaf(tail,12,false));
    assert(async_leaf(tail+8,4,false));
    // Scalar FABS and FNEG are safe on s0/d0. Writing even the low
    // 32 bits of v8 would change a nonvolatile register.
    for (unsigned op : {0x1e20c000u,0x1e60c000u,0x1e214000u,0x1e614000u}) {
        put(tail+4,op); assert(async_leaf(tail+4,8,false));
        put(tail+4,op|8); assert(!async_leaf(tail+4,8,false));
    }
    e.compile_flags&=~CF_A64_COFF_ASYNC;
    assert(run()==ok);
    jobs[1].frame.frameless=0; assert(run()==frame); jobs[1].frame.frameless=1;
    jobs[1].code_off=UINT32_MAX; assert(run()==limit); jobs[1].code_off=8;
    jobs[1].reloc_off=UINT32_MAX; assert(run()==limit); jobs[1].reloc_off=0;
    branch.type=27; assert(run()==relocation); branch.type=26;
    branch.target_id=3; assert(run()==relocation); branch.target_id=1;
    code[11]=0x94; assert(run()==relocation); code[11]=0x14;
    ptr.type=R_X86_64_PC32; assert(run()==relocation); ptr.type=R_X86_64_64;
    ptr.target_id=999; assert(run()==relocation); ptr.target_id=5;
    ptr.addend=7; assert(run()==relocation); ptr.addend=0;
    ptr.offset=0; assert(run()==relocation); ptr.offset=8;
    ptr.target_kind=REL_RODATA; ptr.target_id=1;
    assert(run()==ok);
    // Third section header, PointerToRawData, then counter_pointer's offset.
    unsigned raw=0;
    for (unsigned i=0; i<4; ++i) raw|=unsigned(out[20+2*40+20+i])<<(8*i);
    assert(raw+16<=res.bytes && out[raw+8]==1);
    ptr.target_kind=REL_SYM; ptr.target_id=5;
    types[19].is_variadic=1; assert(run()==abi); types[19].is_variadic=0;
    syms[3].is_tls=1; assert(run()==symbol); syms[3].is_tls=0;
    unsigned saved=syms[3].name_off;
    syms[3].name_off=UINT32_MAX; assert(run()==symbol); syms[3].name_off=saved;
    e.num_syms=max_symbols+1; assert(run()==limit); e.num_syms=8;
    jobs[1].reloc_count=0; assert(run()==frame); jobs[1].reloc_count=1;
    data[8]=1; assert(run()==relocation); data[8]=0; assert(run()==ok);
    e.compile_flags|=CF_A64_PIC; assert(run()==abi); e.compile_flags&=~CF_A64_PIC;
    uint8_t kind=TK_LONG;
    uint16_t flags=0;
    ts.total_tokens=1; ts.d_kind=&kind; ts.d_flags=&flags;
    assert(run()==abi);
    kind=TK_INT; flags=TF_LONG; assert(run()==abi);
    kind=TK_STR; flags=0; assert(run()==ok);
    flags=TF_WIDE; assert(run()==abi);
    // An alias can expand to an ordinary name or an unsupported extension.
    kind=TK_IDENT; flags=0;
    uint32_t off=syms[0].name_off, len=syms[0].name_len;
    ts.d_off=&off; ts.d_len=&len;
    assert(run()==ok);
    off=ts.src_size;
    e.compile_flags|=CF_A64_COFF_ASYNC;
    for (auto name : {"__stdcall","__try","__except","__finally","__leave"}) {
        len=strlen(name);
        memcpy(names+off,name,len);
        ts.src_size=off+len;
        assert(run()==abi);
    }
}
