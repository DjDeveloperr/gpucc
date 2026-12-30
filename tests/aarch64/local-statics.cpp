// Single-lane GNU replay from C tokens through lowering and section splitting.
// Supply the native ELF envelope which the parallel ELF packer normally builds.
#include "emitter-test.hpp"
#include "compiler_api.hpp"
#include "lexer-helpers.h"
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
static FuncJob jobs[16];
static IrOp ops[2048];
static IrFuncMeta meta[16];
static a64_layout::Writer layout;

int main(int argc,char** argv) {
    assert(argc==3);
    TypeRec types[128]{};
    SymRec syms[32]{};
    int heads[TU_SYM_HASH_CAP],tags[TU_SYM_HASH_CAP];
    std::fill_n(heads,TU_SYM_HASH_CAP,-1);
    std::fill_n(tags,TU_SYM_HASH_CAP,-1);
    env.sym_hash=heads; env.tag_hash=tags; env.syms=syms; env.max_syms=32;
    env.types=types; env.max_types=128; env.single_threaded=1;
    env.compile_flags=CF_AARCH64|CF_A64_OPT|CF_A64_OPT3|CF_A64_GNU|CF_A64_PIC|
                      CF_A64_UNWIND|CF_DATA_SECTIONS|CF_FUNC_SECTIONS;
    uint8_t data[1024]{}, rodata[1024]{};
    env.rodata=rodata; env.rodata_cap=sizeof(rodata);
    env.data=data; env.data_cap=sizeof(data);
    CustomDataItem items[16]{};
    env.cdata_items=items; env.max_cdata_items=16;
    RelocRec refs[32]{};
    env.data_relocs=refs; env.max_data_relocs=32;
    tu_init_builtin_types(env);
    char synth[1024]{};
    env.synth_names=synth; env.synth_cap=1024;
    CustomSecRec sections[32]{};
    env.custom_secs=sections; env.max_custom_secs=32;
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
    run_tu_decl_pass_dev(ts,tu,env,jobs,16,tu.func_count,&scratch.dscr);
    assert(tu.func_count && tu.func_count<=16);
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

    unsigned bumps[48]{},positions[2048]{};
    alignas(16) uint8_t code[2048]{};
    RelocRec rel[64]{};
    for (unsigned j=0;j<tu.func_count;++j) {
        threadIdx.x=j;
        k_arch_d_lower_a64(jobs,tu.func_count,&env,ops,meta,positions,code,bumps,sizeof(code),rel,64,ts,&tu,nullptr);
        assert(!jobs[j].error_code && jobs[j].frame.frameless);
    }
    unsigned failed=UINT32_MAX;
    threadIdx.x=0;
    k_a64_split_sections(&env,ts.d_src,&failed,&tu,jobs,rel,false);
    assert(failed==UINT32_MAX && env.num_custom_secs==tu.func_count+env.num_cdata_items);
    using namespace a64_layout;
    alignas(16) uint8_t src[16384]{}, dst[16384]{};
    auto* h=(Header*)src;
    auto* sh=(Section*)(src+64);
    auto* sym=(Symbol*)(src+4096);
    auto* r=(Rela*)(src+6144);
    unsigned table=5+env.num_custom_secs;
    A64Sections native{12288,1,table+2,src,(char*)src+8192,sh};
    sh[1]={native.name(".text"),1,6,0,0,0,0,0,16,0};
    sh[2]={native.name(".rodata"),1,2,0,9216,env.rodata_size,0,0,16,0};
    assert(native.names<=1024 && env.rodata_size<=sizeof(rodata));
    memcpy(src+9216,rodata,env.rodata_size);
    sh[3]={native.name(".data"),1,3,0,0,0,0,0,16,0};
    sh[4]={native.name(".bss"),8,3,0,0,0,0,0,16,0};
    for (unsigned i=1;i<table;++i) elf_write_sym_64(sym,i,0,3,0,i,0,0);
    unsigned map[32]{},count=table,first=0;
    for (unsigned pass=0;pass<2;++pass) {
        if (pass) first=count;
        for (unsigned i=0;i<env.num_syms;++i) {
            auto& s=syms[i];
            if ((s.kind!=SYM_VAR && s.kind!=SYM_FUNC) || s.linkage==LINK_LOCAL ||
                (s.linkage==LINK_STATIC)!=(!pass)) continue;
            std::string name(tu_str_ptr(env,ts.d_src,s.name_off),s.name_len);
            map[i]=count++;
            unsigned kind=s.is_defined ? (s.kind==SYM_FUNC ? 2 : 1) : 0;
            elf_write_sym_64(sym,map[i],native.name(name.c_str()),16*pass+kind,0,s.section,0,0);
        }
    }
    sh[table]={native.name(".symtab"),2,0,0,4096,24*count,table+1,first,8,24};
    sh[table+1]={native.name(".strtab"),3,0,0,8192,0,0,0,1,0};
    unsigned used=0;
    auto add=[&](unsigned id,unsigned size,const uint8_t* bytes,const RelocRec* links,unsigned nr) {
        unsigned sec=syms[id].section;
        const auto& cs=sections[sec-5];
        std::string name(tu_str_ptr(env,ts.d_src,cs.name_off),cs.name_len);
        unsigned offset=10240+64*(sec-5);
        assert(size<=64 && offset+size<=12288);
        memcpy(src+offset,bytes,size);
        sym[map[id]].st_size=size;
        sh[sec]={native.name(name.c_str()),cs.is_nobits ? 8u : 1u,cs.is_exec ? 6u : cs.is_write ? 3u : 2u,
                 0,offset,size,0,0,cs.align,0};
        if (!nr) return;
        sh[native.count++]={native.name((".rela"+name).c_str()),4,64,0,6144+24*used,24*nr,table,sec,8,24};
        for (unsigned i=0;i<nr;++i) {
            const auto& x=links[i];
            bool literal=x.target_kind==REL_RODATA;
            assert(literal || (x.target_kind==REL_SYM && map[x.target_id]));
            unsigned target=literal ? SEC_RODATA : map[x.target_id];
            elf_write_rela_64(r,used++,x.offset,(uint64_t(target)<<32)|elf_reloc_type(x,CF_AARCH64),
                              x.addend+(literal ? x.target_id : 0));
        }
    };
    for (unsigned i=0;i<tu.func_count;++i) {
        auto& job=jobs[i];
        add(job.sym_id,job.code_len,code+job.code_off,rel+job.reloc_off,job.reloc_count);
    }
    for (unsigned i=0;i<env.num_cdata_items;++i) {
        auto& item=items[i];
        RelocRec links[32]{};
        unsigned nr=0;
        for (unsigned j=0;j<env.num_data_relocs;++j) {
            if (refs[j].src_sec!=item.sec_idx+5u) continue;
            links[nr]=refs[j];
            links[nr++].offset-=item.data_off;
        }
        if (atoi(argv[1])) std::reverse(links,links+nr);
        unsigned off=item.data_off==UINT32_MAX ? 0 : item.data_off;
        add(item.sym_id,item.size,data+off,links,nr);
    }
    native.unwind(env,tu,jobs,table);
    assert(native.names<=1024);
    sh[table+1].sh_size=native.names;
    memcpy(h->e_ident,"\177ELF\2\1\1",7);
    h->e_type=1; h->e_machine=183; h->e_version=1; h->e_shoff=64; h->e_ehsize=64;
    h->e_shentsize=64; h->e_shnum=native.count; h->e_shstrndx=table+1;
    A64LayoutOptions opts{};
    opts.kind=2;
    assert(strlen(argv[2])<sizeof(opts.ident));
    strcpy(opts.ident,argv[2]);
    unsigned size=layout.emit(src,dst,sizeof(dst),env,"sample.c",8,opts,map);
    assert(size);
    for (unsigned i=1;i<layout.nsec;++i)
        if (layout.copy_from[i]) memcpy(dst+layout.sec[i].sh_offset,layout.copy_from[i],layout.sec[i].sh_size);
    assert(fwrite(dst,1,size,stdout)==size);
}
