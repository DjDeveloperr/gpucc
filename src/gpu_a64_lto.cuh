#pragma once
#include <stdint.h>

// GCC LTO plugin tables for little-endian AArch64. These two uncompressed
// streams describe the same symbols in the same order. Neither is ELF .symtab.
// The declaration streamer must supply the actual .decls slots and the
// externally visible symbols in stream order before these can be emitted.
namespace a64_lto {
struct Text {
    const char* data;
    uint32_t length;
};

enum class Binding : uint8_t { Global, Weak, Common };
enum class Storage : uint8_t { Function, Variable, Bss };

struct Symbol {
    Text name;             // resolved assembler name
    Text comdat;           // empty for ordinary C declarations
    uint32_t decl_slot;    // GCC tree index, never a native ELF symbol index
    Binding binding;
    Storage storage;       // BSS classification also applies to imports
    bool defined;
    uint8_t visibility;    // resolved ELF STV_*, not ld_plugin_symbol_visibility
    uint64_t size;         // byte size, streamed only for common symbols
};

struct Sizes {
    uint32_t symtab, ext_symtab;
};

__device__ inline bool valid_text(Text text) {
    if (!text.data && text.length) return false;
    for (uint32_t i=0; i<text.length; ++i)
        if (!text.data[i]) return false;
    return true;
}

// Validate and size both sections before touching either output buffer.
__device__ inline bool measure(const Symbol* symbols, uint32_t count, Sizes& sizes) {
    if ((count && !symbols) || count>(UINT32_MAX-1)/2) return false;
    uint32_t bytes=0;
    for (uint32_t i=0; i<count; ++i) {
        const Symbol& s=symbols[i];
        // Two terminated strings followed by kind, visibility, size and slot.
        uint64_t length=16ULL+s.name.length+s.comdat.length;
        if (length>UINT32_MAX-bytes || !s.name.length ||
            !valid_text(s.name) || !valid_text(s.comdat) ||
            s.visibility>3 || s.binding>Binding::Common || s.storage>Storage::Bss ||
            (s.binding==Binding::Common && (!s.defined || s.storage==Storage::Function)))
            return false;
        bytes+=(uint32_t)length;
    }
    sizes={bytes,1+2*count};
    return true;
}

__device__ inline void write_text(uint8_t*& out, Text text) {
    for (uint32_t i=0; i<text.length; ++i) *out++=text.data[i];
    *out++=0;
}

// Output spans must be disjoint from each other and the inputs.
__device__ inline bool write(const Symbol* symbols, uint32_t count,
                             uint8_t* symtab, uint8_t* ext_symtab, Sizes capacity) {
    Sizes sizes;
    if (!measure(symbols,count,sizes) || capacity.symtab<sizes.symtab ||
        capacity.ext_symtab<sizes.ext_symtab || (!symtab && count) || !ext_symtab)
        return false;

    *ext_symtab++=1; // version, present even for an empty translation unit
    for (uint32_t i=0; i<count; ++i) {
        const Symbol& s=symbols[i];
        write_text(symtab,s.name);
        write_text(symtab,s.comdat);
        // plugin-api.h LDPK_DEF, WEAKDEF, UNDEF, WEAKUNDEF, COMMON.
        const bool common=s.binding==Binding::Common;
        *symtab++=common ? 4 : (s.defined ? 0 : 2)+(s.binding==Binding::Weak);
        // ELF default/internal/hidden/protected -> plugin default/protected/internal/hidden.
        const uint8_t visibility[]={0,2,3,1};
        *symtab++=visibility[s.visibility];
        uint64_t size=common ? s.size : 0;
        for (unsigned j=0; j<8; ++j) *symtab++=size>>(8*j);
        for (unsigned j=0; j<4; ++j) *symtab++=s.decl_slot>>(8*j);
        *ext_symtab++=s.storage==Storage::Function ? 1 : 2; // LDST_FUNCTION / VARIABLE
        *ext_symtab++=s.storage==Storage::Bss;              // LDSSK_BSS
    }
    return true;
}
} // namespace a64_lto
