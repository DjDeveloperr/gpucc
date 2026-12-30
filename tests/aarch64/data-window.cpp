// Exercise the device ELF checks on CPU, including opaque references that
// must keep the complete initializer arena.
#include "gpu_a64_data_window.cuh"
#include "gpu_a64_addrsig.cuh"
#include <cassert>
#include <initializer_list>

static void address_order() {
    Elf64_Sym_Dev symbols[8]{};
    Elf64_Rela_Dev refs[3]{};
    uint16_t next[8]={0,2,3,0,5,6};
    bool live[8]={false,true,true,true,true,true,true};
    for (unsigned i=0; i<3; ++i) {
        symbols[i+1]={0,1,0,5,8*i,8};
        symbols[i+4]={0,17,0,4,4*i,4};
        refs[i]={8*i,(uint64_t(i+4)<<32)|257,0};
    }
    auto valid=[&] { return a64_layout::retained_pairs(symbols,8,next,live,5,1,4,refs,3); };
    assert(valid());
    for (unsigned i=0; i<3; ++i) {
        live[i+1]=false; assert(!valid()); live[i+1]=true;
        live[i+4]=false; assert(!valid()); live[i+4]=true;
        refs[i].r_addend=1; assert(!valid()); refs[i].r_addend=0;
        refs[i].r_offset+=4; assert(!valid()); refs[i].r_offset-=4;
        refs[i].r_info^=1ull<<32; assert(!valid()); refs[i].r_info^=1ull<<32;
        symbols[i+4].st_shndx=3; assert(!valid()); symbols[i+4].st_shndx=4;
        symbols[i+1].st_size=4; assert(!valid()); symbols[i+1].st_size=8;
    }
    next[6]=1; assert(!valid()); next[6]=0;
    next[2]=8; assert(!valid());
}

static void text_order() {
    Elf64_Sym_Dev sym[6]{};
    sym[3]={1,18,0,1,56,16};
    sym[4]={2,18,0,1,8,16};
    sym[5]={3,18,0,1,32,16};
    unsigned order[3], tmp[3];
    auto valid=[&] { return a64_layout::text_definitions(sym,6,3,72,order,tmp); };
    assert(valid() && order[0]==4 && order[1]==5 && order[2]==3);
    for (auto offset : {8ull,20ull,44ull,57ull,~0ull}) {
        sym[5].st_value=offset;
        assert(!valid());
    }
    sym[5].st_value=32;
    sym[3].st_info=34; assert(!valid());
    sym[3].st_info=18;
    sym[4].st_shndx=0; assert(!valid());
    sym[4].st_shndx=1;
    sym[5].st_size=0; assert(!valid());
}

int main() {
    text_order();
    address_order();
    Elf64_Shdr_Dev sec[7]{};
    sec[3].sh_type=1;
    sec[3].sh_flags=3;
    sec[3].sh_size=64;
    Elf64_Sym_Dev sym[7]{};
    sym[3]={0,3,0,3,0,0};
    sym[5]={1,1,0,3,24,16};
    Elf64_Rela_Dev rel[]={
        {24,(5ull<<32)|257,8}, // self reference to the second field
        {32,(6ull<<32)|257,0},
        {4,(5ull<<32)|275,8}, // incoming ADRP + ADD
        {8,(5ull<<32)|277,8},
    };
    sec[5].sh_type=sec[6].sh_type=4;
    sec[5].sh_size=sec[6].sh_size=2*sizeof(*rel);
    sec[5].sh_info=3;
    sec[6].sh_info=1;
    sec[6].sh_offset=sec[5].sh_size;
    auto plan=[&] {
        return a64_layout::DataWindow::plan((uint8_t*)rel,sec,7,sym,7);
    };
    auto valid=[&] {
        auto w=plan();
        assert(w.object==5 && w.begin==24 && w.size==16);
    };
    valid();
    sym[5].st_info=17; // global
    valid();
    sym[6]={9,1,0,3,8,8};
    assert(!plan().object);
    sym[6]={};
    for (unsigned i=0;i<4;++i) {
        auto saved=rel[i];
        rel[i].r_info=(3ull<<32)|uint32_t(saved.r_info);
        assert(!plan().object);
        rel[i]=saved;
    }
    rel[2].r_addend=-1;
    assert(!plan().object);
    rel[2].r_addend=17;
    assert(!plan().object);
    rel[2].r_addend=8;
    rel[0].r_offset=23;
    assert(!plan().object);
    rel[0].r_offset=24;
    rel[1].r_offset=33;
    assert(!plan().object);
    rel[1].r_offset=32;
    rel[1].r_info=(6ull<<32)|258;
    assert(!plan().object);
    rel[1].r_info=(6ull<<32)|257;
    sym[5].st_size=UINT64_MAX;
    assert(!plan().object);
    sym[5].st_size=16;
    sym[5].st_value=UINT64_MAX;
    assert(!plan().object);
    sym[5].st_value=24;
    valid();

    // Three definitions previously declared in a different order.
    Elf64_Sym_Dev globals[8]{};
    globals[3]=sym[3];
    globals[5]={1,17,0,3,40,24};
    globals[6]={3,17,0,3,12,16};
    globals[7]={5,17,0,3,28,12};
    unsigned order[3]{}, tmp[3]{};
    auto tables=[&](unsigned align=4) {
        return a64_layout::DataWindow::tables(sec,7,globals,8,5,align,order,tmp);
    };
    assert(!tables()); // relocations still live
    sec[5].sh_size=sec[6].sh_size=0;
    assert(tables() && order[0]==6 && order[1]==7 && order[2]==5);
    assert(!tables(8)); // shifting breaks alignment
    globals[7].st_value=27;
    assert(!tables()); // overlap
    globals[7].st_value=29;
    assert(!tables()); // hole
    globals[7].st_value=28;
    globals[5].st_size=25;
    assert(!tables()); // out of bounds
    globals[5].st_size=24;
    globals[4]={7,1,0,3,0,12};
    assert(!tables()); // local reference to prefix
    globals[4]={};
    globals[7].st_info=33;
    assert(!tables()); // weak object
    globals[7].st_info=17;
    sec[1].sh_flags=6;
    sec[1].sh_size=4;
    assert(!tables()); // executable code
    sec[1].sh_size=0;
    assert(tables());
}
