// Single-lane replay of the LLVM writer on a native ELF envelope.
#include "emitter-test.hpp"
#include "compiler_api.hpp"
#include <cstdio>
struct uint4 { unsigned x,y,z,w; };
void __syncthreads();
int __syncthreads_or(bool);
using std::min;
template<class T> T atomicOr(T* p,T v) { return *p|=v; }
#include "gpu_a64_layout.cuh"

using namespace a64_layout;
static Writer layout;
int main(int argc,char** argv) {
    assert(argc==3);
    unsigned variant=atoi(argv[1]);
    alignas(16) uint8_t src[8192]{}, dst[8192]{};
    auto* h=(Header*)src;
    auto* sh=(Section*)(src+64);
    auto* sym=(Symbol*)(src+1280);
    auto* refs=(Rela*)(src+3072);
    A64Sections native{4096,1,10,src,(char*)src+2048,sh};
    TuEnv env{};
    env.compile_flags=CF_KERNEL_MODEL|CF_AARCH64|CF_A64_OPT|CF_A64_PAC_RET|CF_A64_PATCH_4_2|CF_ALIGN_8;
    TuDesc tu{};
    tu.func_count=2;
    FuncJob jobs[2]{};
    SymRec rec[5]{};
    unsigned map[]={9,6,7,10,8};
    env.syms=rec;
    env.num_syms=env.max_syms=5;
    CustomSecRec links{};
    env.custom_secs=&links;
    env.num_custom_secs=env.max_custom_secs=1;
    CustomDataItem items[]={{2,0,8,8,0,0},{4,16,8,8,8,0}};
    env.cdata_items=items;
    env.num_cdata_items=env.max_cdata_items=2;
    env.data_size=24;
    for (unsigned j=0;j<2;++j) {
        jobs[j].sym_id=j;
        jobs[j].text_sec_off=24*j;
        rec[j].kind=SYM_FUNC;
        rec[j].section=SEC_TEXT;
        rec[j].is_defined=1;
        A64Emitter a{};
        a.env=&env;
        a.code=(uint32_t*)(src+2560+24*j);
        a.entry(env.compile_flags,false);
        A64Leaf body{};
        assert(body.mov(0,j ? 7 : 1));
        body.emit(a);
        assert(!a.error && a.pos==6);
    }
    for (unsigned i=2;i<5;++i) {
        rec[i].kind=SYM_VAR;
        rec[i].is_defined=1;
        rec[i].used_object=i!=3;
        rec[i].object_align=8;
        rec[i].section=i==3 ? SEC_DATA : SEC_FIRST_CUSTOM;
    }
    // Inconsistent arena, retention and packing information must leave the
    // native order alone, as must nonzero addends in either pointer list.
    if (variant==1) items[0].data_off=8;
    if (variant==2) rec[4].used_object=0;
    if (variant==3) items[1].sec_off=0;
    native.add(env,tu,jobs,1,6,{});
    sh[1]={native.name(".text"),1,6,0,2560,48,0,0,8,0};
    sh[2]={native.name(".rodata"),1,2,0,0,0,0,0,1,0};
    sh[3]={native.name(".data"),1,3,0,2816,24,0,0,16,0};
    sh[4]={native.name(".bss"),8,3,0,0,0,0,0,1,0};
    sh[5]={native.name(".links"),1,3,0,2840,16,0,0,8,0};
    sh[6]={native.name(".symtab"),2,0,0,1280,24*11,7,9,8,24};
    sh[7]={native.name(".strtab"),3,0,0,2048,0,0,0,1,0};
    sh[8]={native.name(".rela.data"),4,64,0,3072,24,6,3,8,24};
    sh[9]={native.name(".rela.links"),4,64,0,3096,48,6,5,8,24};
    for (unsigned i=1;i<=5;++i) elf_write_sym_64(sym,i,0,3,0,i,0,0);
    elf_write_sym_64(sym,6,native.name("fallback"),2,0,1,32,16);
    elf_write_sym_64(sym,7,native.name("keep_fn"),1,0,5,0,8);
    elf_write_sym_64(sym,8,native.name("keep_ptr"),1,0,5,8,8);
    elf_write_sym_64(sym,9,native.name("start"),18,0,1,8,16);
    elf_write_sym_64(sym,10,native.name("slot"),17,0,3,8,8);
    elf_write_rela_64(refs,0,8,(6ull<<32)|257,variant==4 ? 4 : 0);
    elf_write_rela_64(refs,1,0,(9ull<<32)|257,0);
    elf_write_rela_64(refs,2,8,(10ull<<32)|257,variant==6 ? 1 : 0);
    sh[7].sh_size=native.names;
    memcpy(h->e_ident,"\177ELF\2\1\1",7);
    h->e_type=1; h->e_machine=183; h->e_version=1; h->e_shoff=64; h->e_ehsize=64;
    h->e_shentsize=64; h->e_shnum=native.count; h->e_shstrndx=7;
    A64LayoutOptions opts{};
    opts.kind=1;
    opts.addrsig=variant!=5;
    assert(strlen(argv[2])<sizeof(opts.ident));
    strcpy(opts.ident,argv[2]);
    unsigned size=layout.emit(src,dst,sizeof(dst),env,"sample.c",8,opts,map);
    assert(size);
    if (variant && variant!=5) assert(layout.new_sec[3]<layout.new_sec[5]);
    for (unsigned i=1;i<layout.nsec;++i)
        if (layout.copy_from[i]) memcpy(dst+layout.sec[i].sh_offset,layout.copy_from[i],layout.sec[i].sh_size);
    assert(fwrite(dst,1,size,stdout)==size);
}
