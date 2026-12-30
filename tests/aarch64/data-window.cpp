// Exercise the device ELF checks on CPU, including opaque references that
// must keep the complete initializer arena.
#include "gpu_a64_data_window.cuh"
#include <cassert>

int main() {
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
}
