// Feed the .text from nonleaf.s to the real writer. Only compiler job and
// relocation records are synthesized here. No unwind input goes to the writer.
#include "gpu_a64_coff.cuh"
#include <cassert>
#include <cstdio>

int main(int argc, char** argv) {
    using namespace a64_coff;
    assert(argc==3);
    uint8_t code[8+92+84];
    FILE* f=fopen(argv[1],"rb");
    assert(f && fread(code,1,sizeof(code),f)==sizeof(code) && fgetc(f)==EOF && !fclose(f));

    TuEnv e{};
    TypeRec types[20]{};
    SymRec syms[4]{};
    FuncParamRec param{};
    e.compile_flags=required | CF_A64_OPT | CF_A64_OPT3;
    e.types=types; e.max_types=20;
    tu_init_builtin_types(e);
    types[18].kind=TY_FUNC; types[18].base=TID_I32;
    types[19]=types[18];
    e.num_types=20;
    e.params=&param; e.max_params=e.num_params=1;
    param.type_id=TID_I32;
    e.syms=syms; e.max_syms=e.num_syms=4;
    TokenStreamSoA ts{};
    char names[]="answerincrementforwardcallee";
    ts.d_src=names; ts.src_size=sizeof(names)-1;
    unsigned offsets[]={0,6,15,22,28};
    for (unsigned i=0; i<4; ++i) {
        SymRec& s=syms[i];
        s.kind=SYM_FUNC; s.type_id=i==3 ? 19 : 18;
        s.linkage=i==3 ? LINK_EXTERN : LINK_GLOBAL;
        s.section=i==3 ? SEC_UNDEF : SEC_TEXT;
        s.is_defined=i!=3;
        s.name_off=offsets[i]; s.name_len=offsets[i+1]-offsets[i];
    }
    FuncJob jobs[3]{};
    for (unsigned i=0; i<3; ++i) {
        jobs[i].sym_id=i; jobs[i].type_id=18;
    }
    jobs[0].code_len=8; jobs[0].frame.frameless=1;
    jobs[1].code_off=8; jobs[1].code_len=92; jobs[1].reloc_count=1;
    jobs[2].code_off=100; jobs[2].code_len=84; jobs[2].reloc_count=1; jobs[2].reloc_off=1;
    RelocRec calls[]={{44,3,0,27,REL_SYM,0,1},{44,3,0,27,REL_SYM,0,1}};
    uint8_t out[capacity];
    Result res{};
    auto run=[&](unsigned cap=capacity) {
        res=write(e,ts,jobs,3,code,sizeof(code),calls,2,out,cap);
        assert((res.error==ok)==(res.bytes!=0) && res.bytes<=cap);
        return res.error;
    };
    assert(run()==ok && res.text==sizeof(code));
    unsigned bytes=res.bytes;
    e.compile_flags|=CF_FUNC_SECTIONS;
    assert(run()==split_frame);
    e.compile_flags|=CF_A64_COFF_ASYNC;
    assert(run()==split_frame);
    e.compile_flags&=~CF_FUNC_SECTIONS;
    assert(run(bytes)==ok);
    f=fopen(argv[2],"wb");
    assert(f && fwrite(out,1,bytes,f)==bytes && !fclose(f));
    assert(run(bytes-1)==limit);

    // Corrupt each instruction, including the BL addend, SP manipulation,
    // FP establishment, result adjustment and register restores.
    for (unsigned pos=8; pos<sizeof(code); pos+=4) {
        code[pos]^=1;
        assert(run()==frame);
        code[pos]^=1;
    }
    code[8+17*4+3]=0x71; assert(run()==ok); // subs w8,w8,#1
    code[8+17*4+3]=0x31;
    jobs[1].code_len-=4; assert(run()==frame); jobs[1].code_len+=4;
    jobs[1].reloc_count=2; assert(run()==relocation);
    jobs[1].reloc_count=0; assert(run()==frame);
    jobs[1].frame.frameless=1; assert(run()==async_frame);
    e.compile_flags&=~CF_A64_COFF_ASYNC;
    assert(run()==frame);
    jobs[1].frame.frameless=0; jobs[1].reloc_count=1;
    calls[1].offset=UINT32_MAX; assert(run()==relocation); calls[1].offset=44;
    calls[1].type=26; assert(run()==relocation); calls[1].type=27;
    calls[1].addend=4; assert(run()==relocation); calls[1].addend=0;
    calls[1].target_kind=REL_RODATA; assert(run()==relocation); calls[1].target_kind=REL_SYM;
    calls[1].target_id=999; assert(run()==relocation); calls[1].target_id=3;
    types[19].members_count=1; assert(run()==abi); types[19].members_count=0;
    types[18].base=TID_F64; assert(run()==abi); types[18].base=TID_I32;
    assert(run()==ok);
}
