#pragma once
#include "common.cuh"

struct __attribute__((packed)) Elf64_Ehdr_Dev {
    uint8_t  e_ident[16];
    uint16_t e_type;
    uint16_t e_machine;
    uint32_t e_version;
    uint64_t e_entry;
    uint64_t e_phoff;
    uint64_t e_shoff;
    uint32_t e_flags;
    uint16_t e_ehsize;
    uint16_t e_phentsize;
    uint16_t e_phnum;
    uint16_t e_shentsize;
    uint16_t e_shnum;
    uint16_t e_shstrndx;
};

struct __attribute__((packed)) Elf64_Shdr_Dev {
    uint32_t sh_name;
    uint32_t sh_type;
    uint64_t sh_flags;
    uint64_t sh_addr;
    uint64_t sh_offset;
    uint64_t sh_size;
    uint32_t sh_link;
    uint32_t sh_info;
    uint64_t sh_addralign;
    uint64_t sh_entsize;
};

struct __attribute__((packed)) Elf64_Sym_Dev {
    uint32_t st_name;
    uint8_t  st_info;
    uint8_t  st_other;
    uint16_t st_shndx;
    uint64_t st_value;
    uint64_t st_size;
};

struct __attribute__((packed)) Elf64_Rela_Dev {
    uint64_t r_offset;
    uint64_t r_info;
    int64_t  r_addend;
};

namespace a64_layout {
template<unsigned max_names>
struct NameTable {
    const char* text[max_names];
    unsigned len[max_names], offset[max_names], order[max_names], temp[max_names], count;

    __device__ unsigned add(const char* name) {
        unsigned id = count++;
        text[id] = name;
        len[id] = dev_strlen(name);
        order[id] = id;
        return id;
    }

    __device__ unsigned common_suffix(unsigned a, unsigned b) const {
        unsigned n = 0;
        while (n < len[a] && n < len[b] && text[a][len[a] - 1 - n] == text[b][len[b] - 1 - n])
            ++n;
        return n;
    }

    __device__ bool before(unsigned a, unsigned b) const {
        unsigned n = common_suffix(a, b);
        if (n == len[a] || n == len[b]) return len[a] > len[b];
        return (uint8_t)text[a][len[a] - 1 - n] > (uint8_t)text[b][len[b] - 1 - n];
    }

    // LLVM orders strings by reversed byte sequence, longest suffix first.
    // BFD keeps insertion order, omitting suffixes of subsequent names.
    __device__ unsigned write(char* dst, unsigned cap, unsigned begin, unsigned end, bool llvm) {
        if (!cap) return 0;
        dst[0] = 0;
        unsigned pos = 1;
        // Stable bottom-up merge sort by reversed name. Equal names
        // preserve their original indices for GNU string interning.
        for (unsigned width=1; width<end-begin; width*=2) {
            for (unsigned lo=begin; lo<end; lo+=width*2) {
                unsigned mid = lo+width < end ? lo+width : end;
                unsigned hi = mid+width < end ? mid+width : end;
                unsigned a=lo, b=mid;
                for (unsigned k=lo; k<hi; ++k)
                    temp[k] = b==hi || (a<mid && !before(order[b],order[a])) ? order[a++] : order[b++];
            }
            for (unsigned k=begin; k<end; ++k) order[k]=temp[k];
        }

        // The preceding entry is either a longer owner, a duplicate,
        // or unrelated. LLVM uses the immediately preceding owner. For
        // BFD prefer the earliest owner in insertion order, including
        // an already resolved suffix of a longer string.
        for (unsigned i=begin; i<end; ++i) {
            unsigned id = order[i], owner = id, earliest = id;
            if (i>begin && common_suffix(id,order[i-1])==len[id]) {
                owner = temp[order[i-1]];
                if (!llvm && len[id]==len[order[i-1]]) earliest=order[i-1];
                if (!llvm && len[id]!=len[order[i-1]]) {
                    for (unsigned j=i; j>begin && common_suffix(id,order[j-1])==len[id]; --j) {
                        unsigned k = order[j-1];
                        if (k < earliest) earliest = k;
                        if (temp[k] < owner) owner = temp[k];
                    }
                }
            }
            temp[id] = owner;
            if (earliest<id && (earliest<owner || len[earliest]==len[id])) offset[id]=earliest+1;
            else offset[id]=0;
        }
        for (unsigned i=begin; i<end; ++i) {
            unsigned id = llvm ? order[i] : i;
            if (temp[id] != id) continue;
            if (len[id] >= cap-pos) return 0;
            offset[id] = pos;
            for (unsigned k=0; k<=len[id]; ++k) dst[pos++] = text[id][k];
        }
        for (unsigned id=begin; id<end; ++id) {
            unsigned owner = temp[id];
            if (owner==id) continue;
            if (offset[id]) owner=offset[id]-1;
            offset[id] = offset[owner] + len[owner] - len[id];
        }
        return pos;
    }
};
} // namespace a64_layout
