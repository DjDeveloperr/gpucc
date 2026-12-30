#pragma once
#include "gpu_elf_format.cuh"

namespace a64_layout {
// Initializers for custom sections also occupy the native .data arena.
// Once they have been copied out, retain only the sole named writable
// object if all remaining uses are relative to that symbol. Direct section
// references could address anonymous storage, so leave the arena intact.
struct DataWindow {
    unsigned object;
    uint64_t begin, size;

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
