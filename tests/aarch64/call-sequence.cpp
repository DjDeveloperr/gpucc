// Run the device parser, pre-allocation simplification and both lowering
// passes on CPU. Supply the native ELF envelope for the LLVM layout pass.
#include "emitter-test.hpp"
#include "compiler_api.hpp"
#include "lexer-helpers.h"
#include "gpu_a64_count.cuh"
#include <iostream>
#include <cstdio>
#include <vector>
struct uint4 { unsigned x,y,z,w; };
void __syncthreads();
int __syncthreads_or(bool);
using std::min;
template<class T> T atomicOr(T* p,T v) { return *p|=v; }
#include "gpu_a64_layout.cuh"

static FuncScratch scratch;
static TuEnv env;
static FuncJob jobs[3];
static IrOp ops[384];
static IrFuncMeta meta[3];
static a64_layout::Writer layout;

static void write_object(unsigned j, const char* ident, const char* filename, const uint8_t* code, const RelocRec* rel) {
    using namespace a64_layout;
    alignas(16) uint8_t src[8192]{}, dst[8192]{};
    auto* eh=(Header*)src;
    auto* sh=(Section*)(src+64);
    auto* syms=(Symbol*)(src+1280);
    auto* refs=(Rela*)(src+3072);
    A64Sections native{4096,1,9,src,(char*)src+2048,sh};
    auto& job=jobs[j];
    unsigned sec=env.syms[job.sym_id].section;
    bool custom=sec==SEC_FIRST_CUSTOM;
    assert(env.num_custom_secs==unsigned(custom));
    unsigned align=custom ? env.custom_secs[0].align : function_alignment(env.compile_flags);
    assert(align==8);
    TuDesc tu{};
    tu.func_start=j;
    tu.func_count=1;
    native.add(env,tu,jobs,custom,6,{});
    sh[1]={native.name(".text"),1,6,0,2560,0,0,0,align,0};
    sh[2]={native.name(".rodata"),1,2,0,0,0,0,0,1,0};
    sh[3]={native.name(".data"),1,3,0,0,0,0,0,1,0};
    sh[4]={native.name(".bss"),8,3,0,0,0,0,0,1,0};
    std::string text=".text";
    if (custom) {
        auto& cs=env.custom_secs[0];
        text.assign(env.wave_src+cs.name_off,cs.name_len);
        sh[5]={native.name(text.c_str()),1,6,0,2560,0,0,0,align,0};
    }
    sh[sec].sh_size=job.code_len;
    memcpy(src+2560,code+job.code_off,job.code_len);
    unsigned first=5+custom;
    for (unsigned i=1;i<first;++i) elf_write_sym_64(syms,i,0,3,0,i,0,0);
    auto name=[&](unsigned id) {
        const SymRec& s=env.syms[id];
        return native.name(std::string(env.wave_src+s.name_off,s.name_len).c_str());
    };
    unsigned map[32]{};
    unsigned next=first;
    if (env.rodata_size) {
        assert(env.rodata_size<=2048);
        sh[2].sh_offset=6144;
        sh[2].sh_size=env.rodata_size;
        memcpy(src+6144,env.rodata,env.rodata_size);
        unsigned id=rel[job.reloc_off].target_id;
        const SymRec& array=env.syms[id];
        assert(array.section==SEC_RODATA && !array.val && (array.is_referenced & REF_ADDRESS_ARG));
        elf_write_sym_64(syms,next,name(id),1,0,SEC_RODATA,0,env.rodata_size);
        map[id]=next++;
        first=next;
        // The native writer sees the external declaration first.
        unsigned fn=rel[job.reloc_off+2].target_id;
        assert(!env.syms[fn].is_defined);
        elf_write_sym_64(syms,next,name(fn),16,0,0,0,0);
        map[fn]=next++;
    }
    // Exercise native declaration order with the two external functions
    // declared in the reverse of their call order.
    if (job.reloc_count==2 && !env.rodata_size) {
        for (int i=1;i>=0;--i) {
            unsigned fn=rel[job.reloc_off+i].target_id;
            assert(!env.syms[fn].is_defined);
            elf_write_sym_64(syms,next,name(fn),16,0,0,0,0);
            map[fn]=next++;
        }
    }
    elf_write_sym_64(syms,next++,name(job.sym_id),18,0,sec,8,job.code_len-8);
    for (unsigned i=0;i<job.reloc_count;++i) {
        auto& r=rel[job.reloc_off+i];
        assert(r.target_kind==REL_SYM && r.target_id<env.num_syms);
        unsigned id=map[r.target_id];
        if (!id) {
            assert(!env.syms[r.target_id].is_defined);
            id=next++;
            elf_write_sym_64(syms,id,name(r.target_id),16,0,0,0,0);
        }
        elf_write_rela_64(refs,i,r.offset,(uint64_t(id)<<32)|(r.type_hi<<8)|r.type,r.addend);
    }
    sh[6]={native.name(".symtab"),2,0,0,1280,24*next,7,first,8,24};
    sh[7]={native.name(".strtab"),3,0,0,2048,0,0,0,1,0};
    sh[8]={native.name((".rela"+text).c_str()),4,0x40,0,3072,
           24*job.reloc_count,6,sec,8,24};
    sh[7].sh_size=native.names;
    memcpy(eh->e_ident,"\177ELF\2\1\1",7);
    eh->e_type=1; eh->e_machine=183; eh->e_version=1; eh->e_shoff=64; eh->e_ehsize=64;
    eh->e_shentsize=64; eh->e_shnum=native.count; eh->e_shstrndx=7;
    A64LayoutOptions opts{};
    opts.kind=1;
    assert(strlen(ident)<sizeof(opts.ident));
    strcpy(opts.ident,ident);
    unsigned size=layout.emit(src,dst,sizeof(dst),env,filename,strlen(filename),opts,map);
    assert(size);
    for (unsigned i=1;i<layout.nsec;++i)
        if (layout.copy_from[i]) memcpy(dst+layout.sec[i].sh_offset,layout.copy_from[i],layout.sec[i].sh_size);
    assert(fwrite(dst,1,size,stdout)==size);
}

int main(int argc,char** argv) {
    assert(argc==3 || argc==4);
    TypeRec types[128]{};
    SymRec syms[32]{};
    int heads[TU_SYM_HASH_CAP],tags[TU_SYM_HASH_CAP];
    std::fill_n(heads,TU_SYM_HASH_CAP,-1);
    std::fill_n(tags,TU_SYM_HASH_CAP,-1);
    env.sym_hash=heads; env.tag_hash=tags; env.syms=syms; env.max_syms=32;
    env.types=types; env.max_types=128; env.single_threaded=1;
    env.compile_flags=CF_AARCH64|CF_A64_OPT|CF_KERNEL_MODEL|CF_NO_SSE|CF_A64_PAC_RET|
        CF_A64_NO_TAIL|CF_A64_PATCH_4_2|CF_STACK_SYSREG|(512ull<<16)|CF_AUTO_ZERO|CF_ALIGN_8;
    bool vararg=std::string(argv[1])=="vararg" || std::string(argv[1])=="reject-vararg";
    if (vararg) env.compile_flags=CF_AARCH64|CF_A64_OPT|CF_A64_OPT3|CF_A64_GNU|
        CF_A64_PIC|CF_A64_UNWIND|CF_FUNC_SECTIONS|CF_DATA_SECTIONS;
    tu_init_builtin_types(env);
    char synth[1024]{};
    env.synth_names=synth; env.synth_cap=1024;
    CustomSecRec sections[4]{};
    env.custom_secs=sections; env.max_custom_secs=4;
    FieldRec fields[16]{};
    env.fields=fields; env.max_fields=16;
    FuncParamRec params[16]{};
    env.params=params; env.max_params=16;
    uint8_t data[2048]{}, ro[2048]{};
    env.data=data; env.data_cap=sizeof(data);
    env.rodata=ro; env.rodata_cap=sizeof(ro);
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
    run_tu_decl_pass_dev(ts,tu,env,jobs,3,tu.func_count,&scratch.dscr);
    bool reverse=std::atoi(argv[1])==8 || std::atoi(argv[1])==9;
    if (reverse) {
        // The device links parentheses and brackets only inside function
        // bodies. Also exercise the recorder before subscript indexing.
        if (argc==4) env.compile_flags&=~CF_AUTO_ZERO;
        for (unsigned i=0;i<ts.total_tokens;++i)
            if (kinds[i]!=TK_LBRACE && kinds[i]!=TK_RBRACE &&
                (i<jobs[0].body_start || argc==4)) match[i]=UINT32_MAX;
    }
    bool pointer=std::atoi(argv[1])==1;
    bool array=std::atoi(argv[1])==3;
    bool store_void=std::atoi(argv[1])==5;
    bool guarded=std::atoi(argv[1])==10;
    bool select=std::atoi(argv[1])==6;
    bool store=std::atoi(argv[1])==4 || store_void;
    assert(tu.func_count==((pointer || vararg) ? 2 : 1));
    for (unsigned j=0;j<tu.func_count;++j) {
        auto& job=jobs[j];
        scratch.dscr.init();
        FuncCompilerT<X64IrRec,true,true> fc{};
        fc.cur=TokCursor{&ts,job.body_start,job.body_end+1,&scratch.dscr};
        fc.env=&env; fc.sc=&scratch;
        std::fill_n(scratch.local_hash,256,-1);
        fc.a={ops+128*j,0,128}; fc.func_sym_id=job.sym_id; fc.func_type_id=job.type_id;
        fc.compile_function();
        assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==job.body_end+1);
        meta[j]={128*j,fc.a.pos};
    }
    unsigned j=tu.func_count-1;
    unsigned bumps[48]{},positions[384]{};
    alignas(16) uint8_t code[1024]{};
    RelocRec rel[8]{};
    auto lower=[&] {
        env.warnings.enabled=AW_FRAME;
        env.warnings.frame_limit=15;
        threadIdx.x=j;
        k_arch_d_lower_a64(jobs,tu.func_count,&env,ops,meta,positions,code,bumps,sizeof(code),rel,8,ts,&tu,nullptr);
    };
    if (vararg) {
        auto fold=[&] { return a64_vararg_forward::fold(env,ts,tu,jobs,ops,meta,j); };
        auto reject=[&] {
            IrOp before[384];
            unsigned length=meta[j].ir_len;
            memcpy(before,ops,sizeof(ops));
            assert(!fold() && length==meta[j].ir_len && !memcmp(before,ops,sizeof(ops)));
        };
        if (std::string(argv[1])=="reject-vararg") { reject(); return 0; }
        for (auto flag:{CF_A64_OPT,CF_A64_OPT3,CF_A64_GNU,CF_A64_PAC_RET,CF_A64_COFF,CF_A64_PATCH_4_2}) {
            env.compile_flags^=flag; reject(); env.compile_flags^=flag;
        }
        for (unsigned k=0;k<=j;++k) {
            for (unsigned i=0;i<meta[k].ir_len;++i) {
                auto& op=ops[meta[k].ir_off+i];
                auto saved=op;
                op.op=IR_CALL_R64; reject(); op=saved;
                op.flags=16; reject(); op=saved;
                if (op.op==IR_MOV_RM64 || op.op==IR_MOVSXD_RM || op.op==IR_MOV_MR64 ||
                    op.op==IR_MOV_MR32 || op.op==IR_JMP) { ++op.imm; reject(); op=saved; }
            }
        }
        auto& helper=syms[jobs[0].sym_id];
        helper.is_weak=1; reject(); helper.is_weak=0;
        assert(fold() && ops[meta[j].ir_off].op==IR_A64_CALL_SEQUENCE);
        lower();
        const auto& f=jobs[j];
        assert(!f.error_code && f.reloc_count==1 && f.frame_bytes==16 && f.frame.fixed_sp &&
               !f.frame.frameless && (f.warnings&AW_FRAME));
        auto& r=rel[f.reloc_off];
        assert(r.target_kind==REL_SYM && r.target_id<env.num_syms && !r.addend &&
               (r.type | r.type_hi<<8)==283);
        const auto& callee=syms[r.target_id];
        const auto& fn=syms[f.sym_id];
        std::string name(ts.d_src+fn.name_off,fn.name_len);
        std::cout<<".section .text."<<name<<",\"ax\"\n.global "<<name<<"\n"<<name<<":\n";
        for (unsigned i=0;i<f.code_len/4;++i)
            std::cout<<".inst "<<reinterpret_cast<uint32_t*>(code+f.code_off)[i]<<"\n";
        std::cout<<".reloc "<<r.offset<<", R_AARCH64_CALL26,"
                 <<std::string(ts.d_src+callee.name_off,callee.name_len)<<"\n";
        tu.func_start=j; tu.func_count=1;
        alignas(8) uint8_t data[256]{};
        Elf64_Shdr_Dev headers[2]{};
        A64Sections native{0,1,0,data,nullptr,headers};
        native.unwind(env,tu,jobs,3);
        auto* file=std::fopen(argv[2],"wb");
        assert(file && std::fwrite(data,headers[0].sh_size,1,file)==1 && !std::fclose(file));
        return 0;
    }
    if (reverse) {
        auto fold=[&] { return a64_reverse_compare::fold(env,ts,tu,jobs[j],ops,meta[j]); };
        if (std::atoi(argv[1])==9) {
            assert(!fold());
            return 0;
        }
        for (unsigned i=0;i<meta[j].ir_len;++i) {
            auto& op=ops[i];
            auto saved=op;
            op={IR_MOV_MR64,RDI,RAX}; assert(!fold()); op=saved;
            op.flags=16; assert(!fold()); op=saved;
            if (op.op==IR_JCC || op.op==IR_JMP) {
                ++op.imm; assert(!fold()); op=saved;
            }
        }
        assert(fold() && meta[j].ir_len==1 && ops[0].op==IR_A64_REVERSE_COMPARE);
        lower();
        assert(!jobs[j].error_code && !jobs[j].reloc_count && !jobs[j].frame_bytes);
        write_object(j,argv[2],"sample.c",code,rel);
        return 0;
    }
    auto fold=[&] { return a64_call_sequence::fold(env,ts,tu,jobs,ops,meta,j); };
    if (std::atoi(argv[1])==7) {
        assert(!fold());
        return 0;
    }
    for (unsigned k=0;k<=j;++k) {
        for (unsigned i=0;i<meta[k].ir_len;++i) {
            auto& op=ops[meta[k].ir_off+i];
            auto saved=op;
            op={IR_MOV_MR64,RDI,RAX};
            assert(!fold());
            op=saved;
        }
    }
    unsigned nops=meta[j].ir_len;
    auto& target=types[syms[ops[meta[j].ir_off+(array ? nops-4 : pointer ? 20 : store ? 16 : guarded ? 13 : 9)].imm].type_id];
    if (guarded) {
        for (int edge : {17,19,33,35,37}) {
            ++ops[edge].imm; assert(!fold()); --ops[edge].imm;
        }
        unsigned shift=ops[6].r2;
        ops[6].r2=0; assert(!fold());
        ops[6].r2=64; assert(!fold()); ops[6].r2=shift;
        auto& other=types[syms[ops[27].imm].type_id];
        target.base=TID_I32; assert(!fold()); target.base=TID_BOOL;
        other.base=TID_U32; assert(!fold()); other.base=TID_I32;
        for (auto* ft : {&target,&other,&types[jobs[j].type_id]}) {
            auto& arg=params[ft->members_start].type_id;
            arg=TID_U32; assert(!fold()); arg=TID_U64;
        }
    }
    if (select) {
        auto result=target.base;
        target.base=TID_U64; assert(!fold()); target.base=result;
        auto& selected=ops[nops-6].imm;
        auto value=selected;
        selected=65536; assert(!fold()); selected=value;
        auto& edge=ops[nops-7].imm;
        ++edge; assert(!fold()); --edge;
        auto& token=kinds[jobs[j].body_start+1];
        auto kind=token;
        token=TK_VOLATILE; assert(!fold()); token=kind;
    }
    if (store) {
        auto& dest=syms[ops[4].imm];
        auto& type=types[dest.type_id];
        dest.retain_object=1; assert(!fold()); dest.retain_object=0;
        type.is_atomic=1; assert(!fold()); type.is_atomic=0;
        dest.is_tls=1; assert(!fold()); dest.is_tls=0;
        auto align=dest.object_align;
        dest.object_align=4; assert(!fold()); dest.object_align=align;
        if (!store_void) {
            auto& load=ops[20].imm;
            ++load; assert(!fold()); --load;
            auto& error=ops[26].imm;
            auto value=error;
            error=4; assert(!fold());
            error=uint64_t(-65537); assert(!fold()); error=value;
        } else {
            auto& ret=types[jobs[j].type_id].base;
            ret=TID_I32; assert(!fold()); ret=TID_VOID;
        }
        auto& token=kinds[jobs[j].body_start+1];
        auto kind=token;
        token=TK_VOLATILE; assert(!fold()); token=kind;
        auto result=target.base;
        target.base=TID_U64; assert(!fold()); target.base=result;
    }
    if (array) {
        auto& table=syms[ops[8].imm];
        table.is_tls=1; assert(!fold()); table.is_tls=0;
        auto& byte=params[target.members_start+4].type_id;
        byte=TID_I8; assert(!fold()); byte=TID_U8;
        auto& first=types[jobs[j].type_id];
        auto& ptr=params[first.members_start].type_id;
        auto type=ptr;
        ptr=TID_U64; assert(!fold()); ptr=type;
        auto& star=kinds[jobs[j].body_start-3];
        star=TK_VOLATILE; assert(!fold()); star=TK_STAR;
        auto& disp=ops[nops-18].imm;
        auto saved=disp; disp=4096; assert(!fold()); disp=saved;
        if (nops>=39) {
            auto div=ops[12].imm;
            ops[12].imm=0; assert(!fold()); ops[12].imm=div;
        }
    }
    target.is_variadic=1; assert(!fold()); target.is_variadic=0;
    if (j==1) {
        auto& helper=syms[jobs[0].sym_id];
        helper.prior_declaration=1; assert(!fold()); helper.prior_declaration=0;
        auto& star=kinds[jobs[0].body_start-3];
        star=TK_VOLATILE; assert(!fold()); star=TK_STAR;
        auto& member=ops[meta[0].ir_len-5].imm;
        auto saved=member;
        member=8192; assert(!fold()); member=saved;
        if (meta[0].ir_len==16) {
            auto base=ops[7].imm;
            ops[7].imm=member+1; assert(!fold()); ops[7].imm=base;
        }
        ops[5].flags=16; assert(!fold()); ops[5].flags=0;
    }
    IrOp helper[128];
    if (pointer) std::copy_n(ops,meta[0].ir_len,helper);
    assert(fold());
    if (pointer) assert(!memcmp(helper,ops,meta[0].ir_len*sizeof(IrOp)));
    lower();
    assert(!jobs[j].error_code && jobs[j].reloc_count==(guarded ? 2 : store ? 5 : (j==1 || select) ? 1 : 3));
    assert(jobs[j].frame_bytes==(guarded ? 32u : 16u) && (jobs[j].warnings & AW_FRAME));
    if (store) {
        assert(meta[j].ir_len==4 && ops[0].r1==2);
        assert((ops[0].imm==0)==store_void);
        unsigned types[]={275,277,283,275,286}, offsets[]={24,28,40,60,64};
        if (store_void) { offsets[3]=44; offsets[4]=48; }
        for (unsigned i=0; i<5; ++i) {
            const auto& r=rel[jobs[j].reloc_off+i];
            assert(r.offset==offsets[i] && !r.addend && (r.type|(r.type_hi<<8))==types[i]);
            assert(r.target_kind==(i<2 ? REL_RODATA : REL_SYM));
            assert(r.target_id==ops[i<2 ? 1 : i==2 ? 2 : 3].imm);
        }
        unsigned len=jobs[j].code_len;
        assert(fwrite(code+jobs[j].code_off,1,len,stdout)==len);
        return 0;
    }
    if (array) {
        unsigned failed=UINT32_MAX;
        k_a64_split_sections(&env,ts.d_src,&failed,&tu,jobs,rel,true);
        assert(failed==UINT32_MAX && env.rodata_size);
    }
    write_object(j,argv[2],argc==4 ? argv[3] : "sample.c",code,rel);
}
