// Run the actual device lowerer, shared section pass and writer on one CPU
// lane. Supply post-allocation IR for sections.c, including a pruned job.
#include "../emitter-test.hpp"
#include "gpu_a64_coff.cuh"
#include <cstdio>

template<class T> T atomicOr(T* p, T v) { return std::atomic_ref(*p).fetch_or(v); }

enum : unsigned { constant=TID_FIRST_CUSTOM, forward_fp, scaled_fp, pointer, type_count };

// Exercise the last section, five-digit string offsets and exact output
// bounds with distinct maximum-length MinGW keys.
static void full_object() {
    using namespace a64_coff;
    TuEnv e{};
    TypeRec types[type_count]{};
    e.types=types; e.max_types=type_count;
    tu_init_builtin_types(e);
    types[constant].kind=TY_FUNC; types[constant].base=TID_I32;
    e.num_types=constant+1;
    e.compile_flags=required | CF_FUNC_SECTIONS | CF_A64_COFF_MINGW;
    SymRec syms[max_functions]{};
    e.syms=syms; e.max_syms=e.num_syms=max_functions;
    FuncJob jobs[max_functions]{};
    char names[255*max_functions];
    memset(names,'a',sizeof(names));
    TokenStreamSoA ts{};
    ts.d_src=names; ts.src_size=sizeof(names);
    uint8_t code[max_functions*8], out[capacity];
    for (unsigned i=0; i<max_functions; ++i) {
        SymRec& s=syms[i];
        s.kind=SYM_FUNC; s.type_id=constant; s.linkage=LINK_GLOBAL;
        s.section=SEC_TEXT; s.is_defined=1;
        s.name_off=i*255; s.name_len=255;
        names[s.name_off+1]='0'+i/10; names[s.name_off+2]='0'+i%10;
        jobs[i].sym_id=i; jobs[i].type_id=constant; jobs[i].frame.frameless=1;
        jobs[i].code_off=8*i; jobs[i].code_len=8;
        put(code+8*i,0x52800000 | (i<<5));
        put(code+8*i+4,0xd65f03c0);
    }
    auto run=[&](unsigned count, unsigned cap) {
        return write(e,ts,jobs,count,code,sizeof(code),nullptr,0,out,cap);
    };
    auto r=run(max_functions,capacity);
    assert(r.error==ok && r.text==sizeof(code) && out[2]==4+max_functions);
    auto* h=out+20+40*(3+max_functions);
    unsigned symtab=instruction(out+8), strtab=symtab+18*instruction(out+12);
    auto* p=out+symtab+18*(8+3*(max_functions-1));
    unsigned off=instruction(p+4);
    assert(h[0]=='/' && strtoul((char*)h+1,nullptr,10)==off && off>=10000);
    assert(off+262<=r.bytes-strtab && !memcmp(out+strtab+off,".text$",6));
    assert(!memcmp(out+strtab+off+6,names+255*(max_functions-1),255));
    assert(p[32]==1 && p[30]==out[2] && p[36+12]==out[2]);
    assert(run(max_functions,r.bytes-1).error==limit);
    assert(run(max_functions+1,capacity).error==limit);
    assert(run(max_functions-1,capacity).error==symbol);
}

int main(int argc, char** argv) {
    full_object();
    using namespace a64_coff;
    assert(argc==3);
    TuEnv e{};
    TypeRec types[type_count]{};
    FuncParamRec params[2]{};
    SymRec syms[7]{};
    e.compile_flags=required | CF_FUNC_SECTIONS | CF_A64_OPT | CF_A64_OPT3;
    e.types=types; e.max_types=type_count;
    tu_init_builtin_types(e);
    e.params=params; e.num_params=e.max_params=2;
    params[0].type_id=TID_F64; params[1].type_id=TID_I32;
    types[constant].kind=TY_FUNC; types[constant].base=TID_I32;
    types[forward_fp].kind=TY_FUNC; types[forward_fp].base=TID_F64; types[forward_fp].members_count=1;
    types[scaled_fp]=types[forward_fp]; types[scaled_fp].members_count=2;
    types[pointer]=types[TID_VOIDPTR]; types[pointer].base=constant;
    e.num_types=type_count;
    e.syms=syms; e.max_syms=7;
    char names[128]{};
    TokenStreamSoA ts{};
    ts.d_src=names;
    auto add=[&](const char* name, unsigned type, unsigned linkage=LINK_GLOBAL) {
        auto& s=syms[e.num_syms++];
        s.kind=types[type].kind==TY_FUNC ? SYM_FUNC : SYM_VAR;
        s.type_id=type; s.linkage=linkage;
        s.is_defined=linkage==LINK_GLOBAL || linkage==LINK_STATIC;
        s.section=!s.is_defined ? SEC_UNDEF : s.kind==SYM_FUNC ? SEC_TEXT : SEC_DATA;
        s.name_off=ts.src_size; s.name_len=strlen(name);
        memcpy(names+ts.src_size,name,s.name_len);
        ts.src_size+=s.name_len;
    };
    // Symbol, job, arena and final COFF symbol orders all differ.
    add("ptr",pointer);
    add("scale_by",scaled_fp,LINK_EXTERN);
    add("answer",forward_fp);
    add("x",constant,LINK_STATIC);
    add("forward_scale",forward_fp);
    add("unused",constant);
    add("pruned",constant,LINK_LOCAL);
    uint8_t data[8]{};
    RelocRec ptr{0,3,0,R_X86_64_64,REL_SYM,SEC_DATA,0};
    e.data=data; e.data_size=e.data_cap=8;
    e.data_relocs=&ptr; e.num_data_relocs=e.max_data_relocs=1;

    uint8_t kinds[]={TK_LBRACE,TK_RETURN,TK_SEMI,TK_RBRACE};
    uint16_t flags[4]{};
    ts.d_kind=kinds; ts.d_flags=flags; ts.total_tokens=4;
    IrOp ir[]={
        {IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},{IR_PROLOGUE_SUB_RSP},
        {IR_MOV_RI32,RAX,0,0,0,42},{IR_LEAVE},{IR_RET},
        {IR_MOV_RI32,RDI,0,0,0,7},{IR_CALL_SYM,0,REL_SYM,0,0,1},{IR_LEAVE},{IR_RET},
        {IR_CALL_SYM,0,REL_SYM,0,0,4},{IR_LEAVE},{IR_RET},
        {IR_PUSH,RBP},{IR_MOV_RR64,RBP,RSP},{IR_PROLOGUE_SUB_RSP},
        {IR_MOV_RI32,RAX,0,0,0,31},{IR_LEAVE},{IR_RET}
    };
    TuDesc tu{};
    tu.func_count=5;
    FuncJob jobs[5]{};
    IrFuncMeta meta[5]{};
    unsigned ids[]={3,6,4,2,5}, offsets[]={0,6,6,10,13,19};
    for (unsigned i=0; i<5; ++i) {
        jobs[i].sym_id=ids[i]; jobs[i].type_id=syms[ids[i]].type_id;
        jobs[i].body_end=3;
        meta[i].ir_off=offsets[i]; meta[i].ir_len=offsets[i+1]-offsets[i];
    }
    jobs[1].func_flags=16;
    unsigned bumps[48]{}, positions[19]{};
    alignas(16) uint8_t code[64]{};
    RelocRec branches[2]{};
    blockDim.x=1;
    for (unsigned i : {3,4,1,0,2}) {
        blockIdx.x=i;
        k_arch_d_lower_a64(jobs,5,&e,ir,meta,positions,code,bumps,sizeof(code),branches,2,ts,&tu,nullptr);
        assert(!jobs[i].error_code);
    }
    blockIdx.x=0;
    unsigned failed=UINT32_MAX;
    k_a64_split_sections(&e,names,&failed,&tu,jobs,branches,false);
    assert(failed==UINT32_MAX && !e.num_custom_secs && syms[3].section==SEC_TEXT);
    assert(branches[0].target_id==4 && branches[0].offset==0);
    assert(branches[1].target_id==1 && branches[1].offset==4);

    uint8_t out[capacity];
    Result res{};
    auto run=[&](unsigned cap=capacity) {
        res=write(e,ts,jobs,5,code,sizeof(code),branches,2,out,cap);
        assert((res.error==ok)==(res.bytes!=0) && res.bytes<=cap);
        return res.error;
    };
    for (int n : {1,2}) {
        auto mode=n==1 ? CF_A64_COFF_ASYNC : CF_A64_COFF_MINGW;
        e.compile_flags|=mode;
        assert(run()==ok && res.text==28);
        unsigned size=res.bytes;
        assert(run(size)==ok);
        FILE* f=fopen(argv[n],"wb");
        assert(f && fwrite(out,1,size,f)==size && !fclose(f));
        assert(run(size-1)==limit);
        e.compile_flags&=~mode;
    }
    assert(run()==ok);
    auto reject=[&](auto& field, auto bad, Error error) {
        auto saved=field; field=bad;
        assert(run()==error);
        field=saved;
    };
    reject(e.compile_flags,e.compile_flags|CF_DATA_SECTIONS,abi);
    reject(e.compile_flags,e.compile_flags|CF_A64_COFF_MINGW|CF_A64_COFF_ASYNC,abi);
    reject(e.num_custom_secs,1,abi);
    reject(jobs[0].frame.frameless,0,split_frame);
    reject(jobs[0].frame.frameless,2,split_frame);
    reject(jobs[0].frame.pac,1,split_frame);
    reject(jobs[0].frame.save_pc[3],1,split_frame);
    reject(kinds[1],TK_COUNT,abi);
    reject(ts.cap_tokens,3,limit);
    reject(jobs[1].code_len,4,symbol);
    reject(jobs[3].code_off,UINT32_MAX,limit);
    reject(jobs[4].code_off,jobs[0].code_off,frame);
    reject(jobs[4].sym_id,3,symbol);
    reject(jobs[2].reloc_off,0,relocation);
    reject(jobs[2].reloc_off,UINT32_MAX,limit);
    reject(jobs[2].reloc_count,0,split_frame);
    reject(branches[1].offset,0,relocation);
    reject(branches[1].type,27,relocation);
    reject(branches[1].addend,4,relocation);
    reject(branches[0].target_id,0,relocation);
    reject(branches[0].target_id,6,relocation);
    reject(branches[0].target_id,3,abi);
    reject(branches[0].target_id,UINT32_MAX,relocation);
    reject(ptr.target_id,6,relocation);
    reject(params[1].type_id,TID_F64,abi);
    reject(syms[3].name_len,256,symbol);
    reject(syms[3].name_off,UINT32_MAX,symbol);
    reject(names[syms[3].name_off],'\0',symbol);
    reject(syms[5].name_off,syms[2].name_off,symbol);
    reject(code[jobs[2].code_off+4],1,split_frame); // nonzero branch addend
    reject(code[jobs[0].code_off+3],0x94,split_frame); // hidden BL
    assert(run()==ok);
}
