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
