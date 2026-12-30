#pragma once
#include "gpu_elf_format.cuh"

namespace a64_layout {
// A retained pointer to a tentative definition materializes its target
// before the pointer itself. The local/global ELF partitions lose this
// order. Recognize a complete series of such pairs using ABS64 offsets.
// Anything else retains the ordinary symbol traversal.
__device__ inline bool retained_pairs(const Elf64_Sym_Dev* symbols, unsigned count,
                                       const uint16_t* next, const bool* significant,
                                       unsigned section, unsigned first, unsigned global,
                                       const Elf64_Rela_Dev* refs, unsigned pairs) {
    if (pairs<2 || pairs>count/2) return false;
    for (unsigned i=0; i<pairs; ++i) {
        if (!first || first>=count || !global || global>=count ||
            !significant[first] || !significant[global]) return false;
        const auto& s=symbols[first];
        const auto& t=symbols[global];
        const auto& r=refs[i];
        if (s.st_shndx!=section || s.st_info!=1 || s.st_size!=8 || s.st_value!=8*i ||
            t.st_shndx!=4 || t.st_info!=17 || !t.st_size ||
            r.r_offset!=s.st_value || r.r_addend || uint32_t(r.r_info)!=257 ||
            r.r_info>>32!=global) return false;
        first=next[first];
        global=next[global];
    }
    return !first && !global;
}
}
