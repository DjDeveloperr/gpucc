// Exercise all phases of the device pass as a single CPU lane.
#include "ir-test.hpp"
#include <cstring>
#include <cstdio>
Threads threadIdx{}, blockIdx{}, blockDim{1};
void __syncthreads() {}
void atomicMin(unsigned* dst,unsigned value) { if (value<*dst) *dst=value; }
#include "gpu_a64_icf.cuh"

int main() {
    TuDesc tu{};
    // Compaction may place this TU after earlier live jobs.
    tu.func_start=2;
    tu.func_count=3;
    TuEnv env{};
    TypeRec types[21]{};
    FuncParamRec params[3]{};
    SymRec syms[6]{};
    env.types=types; env.max_types=21;
    tu_init_builtin_types(env);
    env.num_types=21;
    env.num_params=3; env.params=params;
    env.num_syms=6; env.syms=syms;
    syms[3].kind=syms[4].kind=syms[5].kind=SYM_FUNC;
    env.compile_flags=a64_icf::required | CF_A64_UNWIND;
    uint8_t tokens[]={TK_STATIC,TK_VOID,TK_IDENT,TK_LPAREN,TK_RPAREN,TK_LBRACE,TK_RBRACE};
    TokenStreamSoA ts{};
    ts.d_kind=tokens;
    ts.total_tokens=sizeof(tokens);
    FuncJob originals[3]{};
    IrFuncMeta meta[3]{};
    IrOp ir[3]{};
    uint32_t original_code[12]{};
    RelocRec original_relocs[6]{};
    for (unsigned i=0;i<3;++i) {
        auto& ft=types[18+i];
        ft.kind=TY_FUNC; ft.base=TID_VOID; ft.members_count=1; ft.members_start=i;
        params[i].type_id=TID_U32;
        auto& sym=syms[i];
        sym.kind=SYM_FUNC; sym.type_id=18+i; sym.linkage=LINK_STATIC;
        sym.section=SEC_TEXT; sym.is_defined=1;
        auto& job=originals[i];
        job.sym_id=i; job.type_id=18+i; job.code_off=16*i; job.code_len=16;
        job.reloc_off=2*i; job.reloc_count=2;
        job.body_start=5; job.body_end=6;
        job.frame_bytes=32; job.frame.leave_pc=3;
        meta[i].ir_off=i; meta[i].ir_len=1;
        ir[i].op=IR_CALL_SYM;
        original_code[4*i]=0xa9bf7bfd;
        original_code[4*i+1]=original_code[4*i+2]=0x94000000;
        original_code[4*i+3]=0xd65f03c0;
        original_relocs[2*i]={4,3,0,27,REL_SYM,0,1};
        original_relocs[2*i+1]={8,4,0,27,REL_SYM,0,1};
    }
    auto check=[&](unsigned mask,unsigned target=0) {
        FuncJob packed[5]{};
        IrFuncMeta packed_meta[5]{};
        auto jobs=packed+tu.func_start;
        memcpy(packed_meta+tu.func_start,meta,sizeof(meta));
        uint32_t code[12]; RelocRec relocs[6];
        memcpy(jobs,originals,sizeof(originals));
        memcpy(code,original_code,sizeof(code));
        memcpy(relocs,original_relocs,sizeof(relocs));
        a64_icf::fold(&env,&tu,ts,packed,packed_meta,ir,code,relocs);
        for (unsigned i=0;i<3;++i) {
            const auto& job=jobs[i];
            if (mask&(1u<<i)) {
                assert(job.code_len==4 && job.reloc_count==1);
                assert(job.frame.frameless && !job.frame.leave_pc && !job.frame_bytes);
                assert(code[job.code_off/4]==0x14000000);
                const auto& branch=relocs[job.reloc_off];
                assert(!branch.offset && !branch.addend && branch.target_kind==REL_SYM &&
                       branch.type==26 && branch.type_hi==1 && branch.target_id==target);
            } else {
                assert(!memcmp(&job,originals+i,sizeof(job)));
                assert(!memcmp(code+4*i,original_code+4*i,16));
                assert(!memcmp(relocs+2*i,original_relocs+2*i,2*sizeof(RelocRec)));
            }
        }
    };
    check(6);
    auto change=[&](auto& field,auto value,unsigned expected=4) {
        auto saved=field; field=value; check(expected); field=saved;
    };
    change(original_code[6],0x94000001);
    change(original_relocs[3].target_id,3); // identical words, different callee
    change(original_relocs[3].offset,4);
    change(original_relocs[3].addend,4);
    change(original_relocs[3].type,26);
    change(original_relocs[3].target_kind,REL_RODATA);
    change(original_relocs[3].target_id,1);
    change(originals[1].reloc_count,0);
    change(originals[1].jump_head,1);
    change(originals[1].bug_head,1);
    change(originals[1].func_flags,16);
    change(syms[1].is_weak,1);
    change(syms[1].is_alias,1);
    change(syms[1].linkage,LINK_GLOBAL);
    change(syms[1].section,SEC_FIRST_CUSTOM);
    change(types[19].is_variadic,1);
    change(types[19].base,TID_U32);
    change(params[1].type_id,TID_U64);
    change(ir[1].op,IR_INLINE_ASM);
    change(ir[1].op,IR_A64_SYSTEM);
    change(ir[1].op,IR_A64_ALTERNATIVE);
    change(ir[1].op,IR_RAW_BYTES);
    change(tokens[0],TK_ATTRIBUTE,0);
    change(env.num_top_asms,1,0);
    change(env.compile_flags,env.compile_flags|CF_A64_NO_TAIL,0);
    change(env.compile_flags,env.compile_flags|CF_A64_NO_ICF,0);
    change(env.compile_flags,env.compile_flags|CF_A64_DWARF4,0);
    change(env.compile_flags,env.compile_flags|CF_A64_PATCH_4_2,0);
    change(env.compile_flags,env.compile_flags&~CF_FUNC_SECTIONS,0);
    change(tu.func_count,a64_icf::max_functions+1,0);
    // Address materialization must name a single eligible static object.
    // Change all bodies together so mismatched bytes cannot mask bad pairs.
    for (unsigned i=3;i<=4;++i) {
        syms[i].kind=SYM_VAR;
        syms[i].linkage=LINK_STATIC;
        syms[i].section=SEC_DATA;
        syms[i].is_defined=1;
    }
    auto table_check=[&](unsigned lo=277,unsigned offset=8,unsigned id=3,
                         uint32_t add=0x910000a5u,int addend=0,bool other=false) {
        FuncJob packed[5]{};
        IrFuncMeta packed_meta[5]{};
        uint32_t code[12]{};
        RelocRec relocs[9]{};
        for (unsigned i=0;i<3;++i) {
            auto& job=packed[tu.func_start+i];
            job=originals[i];
            packed_meta[tu.func_start+i]=meta[i];
            job.reloc_count=3;
            job.reloc_off=3*i;
            code[4*i]=0x94000000;
            code[4*i+1]=0x90000005;
            code[4*i+2]=add;
            code[4*i+3]=0xd65f03c0;
            unsigned target=(other && i==1) ? 4 : 3;
            relocs[3*i]={0,5,0,27,REL_SYM,0,1};
            relocs[3*i+1]={4,target,0,19,REL_SYM,0,1};
            relocs[3*i+2]={offset,other ? target : id,addend,uint8_t(lo),REL_SYM,0,uint16_t(lo>>8)};
        }
        a64_icf::fold(&env,&tu,ts,packed,packed_meta,ir,code,relocs);
        unsigned mask=0;
        for (unsigned i=0;i<3;++i) {
            if (packed[tu.func_start+i].code_len!=4) continue;
            mask|=1u<<i;
            assert(code[4*i]==0x14000000 && relocs[3*i].target_id==0);
        }
        return mask;
    };
    assert(table_check()==6);
    assert(table_check(277,8,3,0x910000a5u,0,true)==4); // distinct object
    assert(!table_check(312)); // GOT load
    assert(!table_check(277,12)); // nonadjacent
    assert(!table_check(277,8,4)); // different high/low symbols
    assert(!table_check(277,8,3,0x910000c5u)); // wrong base register
    assert(!table_check(277,8,3,0x910000a5u,1));
    syms[3].is_tls=1;
    assert(!table_check());
    syms[3].is_tls=0;
    syms[3].linkage=LINK_GLOBAL;
    assert(!table_check());
    syms[3].kind=syms[4].kind=SYM_FUNC;

    // Manufacture a real bucket collision. If the earliest candidate is
    // different, equivalent later jobs must still find their own leader.
    unsigned key=a64_icf::bucket(originals[0],original_code);
    for (unsigned i=1;i<=100000;++i) {
        original_code[4]=i;
        if (a64_icf::bucket(originals[1],original_code)==key) {
            check(4);
            original_code[8]=i;
            check(4,1);
            return 0;
        }
    }
    return 1;
}
