#pragma once
#include "gpu_elf_format.cuh"

namespace a64_layout {
// Shared by text and data. Both index arrays borrow the name table's
// scratch before serialization. Avoid sorting already ordered definitions.
__device__ inline void sort_definitions(const Elf64_Sym_Dev* syms, unsigned count,
                                        unsigned* order, unsigned* tmp) {
    unsigned i=1;
    while (i<count && syms[order[i-1]].st_value<=syms[order[i]].st_value) ++i;
    if (i>=count) return;
    for (unsigned w=1; w<count; w*=2) {
        for (unsigned lo=0; lo<count; lo+=2*w) {
            unsigned mid=lo+w<count ? lo+w : count;
            unsigned hi=mid+w<count ? mid+w : count;
            unsigned a=lo,b=mid;
            for (unsigned k=lo; k<hi; ++k)
                tmp[k]=b==hi || (a<mid && syms[order[a]].st_value<syms[order[b]].st_value)
                       ? order[a++] : order[b++];
        }
        for (unsigned i=0; i<count; ++i) order[i]=tmp[i];
    }
}

// LLVM MC encounters unreferenced functions at their labels. A prototype
// can reserve an earlier native symbol ID. Require disjoint definitions
// in the primary text section and exclude weak symbols and aliases.
__device__ inline bool text_definitions(const Elf64_Sym_Dev* syms, unsigned ns,
                                        unsigned first, uint64_t size,
                                        unsigned* order, unsigned* tmp) {
    if (first>=ns || ns-first<2) return false;
    for (unsigned j=first; j<ns; ++j) {
        const auto& s=syms[j];
        if (s.st_shndx!=1 || s.st_info!=18 || !s.st_name || !s.st_size ||
            s.st_size>size || s.st_value>size-s.st_size) return false;
        order[j-first]=j;
    }
    sort_definitions(syms,ns-first,order,tmp);
    uint64_t end=0;
    for (unsigned i=0; i<ns-first; ++i) {
        const auto& s=syms[order[i]];
        if (s.st_value<end) return false;
        end=s.st_value+s.st_size;
    }
    return true;
}

// Initializers for custom sections also occupy the native .data arena.
// Once they have been copied out, retain only the sole named writable
// object if all remaining uses are relative to that symbol. Direct section
// references could address anonymous storage, so leave the arena intact.
struct DataWindow {
    unsigned object;
    uint64_t begin, size;

    // Extern declarations can reserve symbol IDs long before definitions.
    // In a data-only unit, recover definition order from the staging offsets
    // when every object is global and together they fill one unbroken range.
    // Reuse the name table's merge scratch before string serialization.
    __device__ static bool tables(const Elf64_Shdr_Dev* in, unsigned n, const Elf64_Sym_Dev* syms,
                                  unsigned ns, unsigned first, unsigned align,
                                  unsigned* order, unsigned* tmp) {
        constexpr unsigned data=3;
        if (n<=data || first<=data || first>=ns || !align || !in[data].sh_size ||
            in[data].sh_type!=1 || in[data].sh_flags!=3 || syms[data].st_info!=3 ||
            syms[data].st_shndx!=data) return false;
        for (unsigned i=1; i<n; ++i) {
            if (i==data || !in[i].sh_size) continue;
            if (in[i].sh_type==4 || in[i].sh_type==9 ||
                ((in[i].sh_flags&2) && in[i].sh_type!=7)) return false;
        }
        for (unsigned j=1; j<first; ++j)
            if (j!=data && syms[j].st_shndx==data) return false;
        unsigned count=ns-first;
        for (unsigned i=0; i<count; ++i) {
            const auto& s=syms[first+i];
            if (s.st_shndx!=data || s.st_info!=17 || !s.st_name || !s.st_size ||
                s.st_size>in[data].sh_size || s.st_value>in[data].sh_size-s.st_size) return false;
            order[i]=first+i;
        }
        sort_definitions(syms,count,order,tmp);
        uint64_t end=syms[order[0]].st_value;
        if (end%align) return false;
        for (unsigned i=0; i<count; ++i) {
            const auto& s=syms[order[i]];
            if (s.st_value!=end) return false;
            end+=s.st_size;
        }
        return end==in[data].sh_size;
    }

    __device__ static DataWindow plan(const uint8_t* src, const Elf64_Shdr_Dev* in, unsigned n,
                                      const Elf64_Sym_Dev* syms, unsigned ns) {
        constexpr unsigned data=3;
        if (n<=data || ns<=data || in[data].sh_type!=1 || in[data].sh_flags!=3 ||
            !in[data].sh_size || syms[data].st_info!=3 || syms[data].st_shndx!=data) return {};
        DataWindow window{};
        for (unsigned j=1; j<ns; ++j) {
            const auto& s=syms[j];
            if (j==data || s.st_shndx!=data) continue;
            if (window.object || (s.st_info!=1 && s.st_info!=17) || !s.st_name ||
                !s.st_size || s.st_size>=in[data].sh_size || s.st_value>in[data].sh_size-s.st_size)
                return {};
            window={j,s.st_value,s.st_size};
        }
        if (!window.object) return {};
        for (unsigned i=1; i<n; ++i) {
            const auto& sec=in[i];
            if (sec.sh_type==9) return {}; // SHT_REL has implicit addends
            if (sec.sh_type!=4) continue;
            if (sec.sh_size%sizeof(Elf64_Rela_Dev)) return {};
            const auto* rel=(const Elf64_Rela_Dev*)(src+sec.sh_offset);
            for (unsigned k=0; k<sec.sh_size/sizeof(Elf64_Rela_Dev); ++k) {
                const auto& r=rel[k];
                unsigned target=r.r_info>>32;
                if (target==data || (target==window.object &&
                    (r.r_addend<0 || uint64_t(r.r_addend)>window.size))) return {};
                if (sec.sh_info!=data) continue;
                if (uint32_t(r.r_info)!=257 || window.size<8 || r.r_offset<window.begin ||
                    r.r_offset-window.begin>window.size-8) return {};
            }
        }
        return window;
    }
};
}
