#pragma once
#include "gpu_x86_enc.cuh"
#include "gpu_types.cuh"

// A single device thread owns one small, ordinary ARM64 COFF object. Consume
// the final code arena and TU records directly, before any ELF layout pass.
// Only a successful Result publishes bytes to the host's object sink.
namespace a64_coff {
constexpr unsigned capacity = 128 * 1024, section_limit = 32768;
constexpr unsigned max_symbols = 256, max_functions = 64, max_tokens = 8192;
constexpr uint64_t required = CF_AARCH64 | CF_A64_COFF | CF_SHORT_WCHAR;
constexpr uint64_t allowed = required | CF_A64_OPT | CF_A64_OPT3 | CF_FREESTANDING |
                             CF_NO_BUILTIN | CF_C17 | CF_STRICT_ANSI;

enum Error : unsigned { ok, limit, abi, frame, symbol, relocation };
struct Result { Error error; unsigned bytes=0, text=0; };

__device__ inline bool range(unsigned off, unsigned size, unsigned cap) {
    return off <= cap && size <= cap-off;
}

// The shared type pool coalesces long and long long. Check the expanded
// tokens as well as the final ABI, including types used only in sizeof.
__device__ inline bool supported_tokens(const TokenStreamSoA& ts) {
    for (unsigned i=0; i<ts.total_tokens; ++i) {
        unsigned k=ts.d_kind[i];
        if (k==TK_LONG || k==TK_STRUCT || k==TK_UNION || k==TK_ENUM || k==TK_COMPLEX ||
            k==TK_ELLIPSIS || k==TK_REGISTER || k==TK_INLINE || k==TK_HASH || k==TK_HASHHASH ||
            (k>=TK_ATTRIBUTE && k<TK_LPAREN) || (ts.d_flags[i] & (TF_LONG | TF_LDOUBLE | TF_WIDE)))
            return false;
        if (k==TK_IDENT) {
            unsigned off=ts.d_off[i], n=ts.d_len[i];
            if (!n || !range(off,n,ts.src_size)) return false;
            const char* p=ts.d_src+off;
            // Reject unclassified extension keywords such as __declspec,
            // __vectorcall and _Atomic, even if the parser ignored them.
            if (p[0]=='_') return false;
        }
    }
    return true;
}

__device__ inline bool scalar(const TuEnv& e, unsigned id) {
    if (id>=e.num_types) return false;
    const TypeRec& t=e.types[id];
    if (t.addr_space || t.is_vla || t.is_packed) return false;
    if (t.kind==TY_PTR) return t.size==8 && t.align==8 && t.base<e.num_types;
    unsigned size=t.kind>=TY_BOOL && t.kind<=TY_U8 ? 1 :
                  t.kind==TY_I16 || t.kind==TY_U16 ? 2 :
                  t.kind==TY_I32 || t.kind==TY_U32 || t.kind==TY_F32 ? 4 :
                  t.kind==TY_F64 ? 8 : 0;
    return size && t.size==size && t.align==size;
}

__device__ inline bool supported_type(const TuEnv& e, const SymRec& s) {
    if (s.type_id>=e.num_types) return false;
    const TypeRec& t=e.types[s.type_id];
    if (s.kind==SYM_VAR) return scalar(e,s.type_id);
    if (t.kind!=TY_FUNC || t.is_variadic || t.members_count>8 ||
        !range(t.members_start,t.members_count,e.num_params) ||
        (t.base!=TID_VOID && !scalar(e,t.base))) return false;
    for (unsigned i=0; i<t.members_count; ++i)
        if (!scalar(e,e.params[t.members_start+i].type_id)) return false;
    return true;
}

// COFF records are packed (18-byte symbols, 10-byte relocations).
__device__ inline void put(uint8_t* p, uint64_t v, unsigned n=4) {
    for (unsigned i=0; i<n; ++i) p[i]=uint8_t(v>>(8*i));
}
__device__ inline void copy(uint8_t* p, const void* src, unsigned n) {
    for (unsigned i=0; i<n; ++i) p[i]=((const uint8_t*)src)[i];
}
__device__ inline void fixup(uint8_t* p, unsigned off, unsigned index, unsigned type) {
    put(p,off);
    put(p+4,index);
    put(p+8,type,2);
}

struct Section {
    unsigned size, raw, count, rel, align;
};

__device__ inline Result write(const TuEnv& e, const TokenStreamSoA& ts,
                               const FuncJob* jobs, unsigned nf, const uint8_t* code, unsigned code_cap,
                               const RelocRec* relocs, unsigned reloc_cap, uint8_t* out, unsigned cap) {
    if (nf>max_functions || ts.total_tokens>max_tokens || e.num_syms>max_symbols ||
        e.num_syms>e.max_syms || e.num_types>e.max_types || e.num_params>e.max_params ||
        e.num_data_relocs>max_symbols || e.num_data_relocs>e.max_data_relocs ||
        e.rodata_size>e.rodata_cap || e.data_size>e.data_cap || e.data_size>section_limit ||
        e.rodata_size>section_limit || e.bss_size>section_limit || e.storage_exhausted ||
        e.symbols_exhausted || e.field_scratch_exhausted || e.param_scratch_exhausted) return {limit};
    if ((e.compile_flags & required)!=required || (e.compile_flags & ~allowed) ||
        e.num_custom_secs || e.num_cdata_items || e.num_top_asms || e.has_real_asm ||
        e.num_compound_literals || !supported_tokens(ts)) return {abi};

    // Keep the internal section numbers. Each section has a static COFF
    // symbol and an auxiliary definition ahead of the named symbols.
    Section sec[5]{};
    sec[SEC_TEXT].align=4;
    sec[SEC_RODATA].size=e.rodata_size;
    sec[SEC_DATA].count=e.num_data_relocs;
    sec[SEC_BSS].size=e.bss_size;
    unsigned index[max_symbols]{}, value[max_symbols];
    for (unsigned i=0; i<e.num_syms; ++i) value[i]=UINT32_MAX;
    for (unsigned i=0; i<nf; ++i) {
        const FuncJob& j=jobs[i];
        if (j.func_flags & 16u) continue; // dead, removed by post-IR reachability
        if (j.tu_id || j.sym_id>=e.num_syms || value[j.sym_id]!=UINT32_MAX ||
            e.syms[j.sym_id].kind!=SYM_FUNC || !e.syms[j.sym_id].is_defined ||
            e.syms[j.sym_id].section!=SEC_TEXT || j.type_id!=e.syms[j.sym_id].type_id) return {symbol};
        if (j.error_code || (j.func_flags & 64u) || j.jump_head || j.bug_head ||
            !j.frame.frameless || !j.code_len || (j.code_len & 3)) return {frame};
        Section& text=sec[SEC_TEXT];
        if (!range(j.code_off,j.code_len,code_cap) || !range(text.size,j.code_len,section_limit) ||
            !range(j.reloc_off,j.reloc_count,reloc_cap)) return {limit};
        // The only frameless relocation is the sibling selector's final B.
        if (j.reloc_count>1) return {relocation};
        const uint8_t* last=code+j.code_off+j.code_len-4;
        if (!j.reloc_count && (last[0]!=0xc0 || last[1]!=3 || last[2]!=0x5f || last[3]!=0xd6))
            return {frame}; // every non-sibling selector ends in ret x30
        value[j.sym_id]=text.size;
        text.size+=j.code_len;
        text.count+=j.reloc_count;
    }

    unsigned ns=8, strings=4;
    for (unsigned i=0; i<e.num_syms; ++i) {
        const SymRec& s=e.syms[i];
        if (s.kind==SYM_TYPEDEF || (s.linkage==LINK_LOCAL && !s.is_defined)) continue;
        if ((s.kind!=SYM_VAR && s.kind!=SYM_FUNC) || s.is_alias || s.is_weak || s.is_tls ||
            s.asm_name_len || s.elf_visibility || s.is_inline_asm==1 || s.section>=SEC_FIRST_CUSTOM ||
            !s.name_len || s.name_len>255 || !range(s.name_off,s.name_len,ts.src_size)) return {symbol};
        if (!s.is_defined) {
            if (s.section || s.linkage!=LINK_EXTERN) return {symbol};
            bool used=false;
            for (unsigned r=0; r<e.num_data_relocs; ++r)
                if (e.data_relocs[r].target_kind==REL_SYM && e.data_relocs[r].target_id==i) used=true;
            for (unsigned f=0; f<nf; ++f)
                if (!(jobs[f].func_flags & 16u) && jobs[f].reloc_count &&
                    relocs[jobs[f].reloc_off].target_id==i) used=true;
            if (!used) continue;
            value[i]=0;
        } else if (s.linkage!=LINK_STATIC && s.linkage!=LINK_GLOBAL) return {symbol};
        if (!supported_type(e,s)) return {abi};
        if (s.is_defined && s.kind==SYM_FUNC) {
            if (s.section!=SEC_TEXT || value[i]==UINT32_MAX) return {symbol};
        } else if (s.is_defined) {
            if (s.section<SEC_RODATA || s.val<0 || s.val>section_limit) return {symbol};
            Section& dest=sec[s.section];
            const TypeRec& t=e.types[s.type_id];
            unsigned align=s.object_align ? s.object_align : t.align;
            unsigned bound=s.section==SEC_DATA ? e.data_size : dest.size;
            if (!align || align>8 || (align & (align-1)) || align<t.align ||
                (s.val & (align-1)) || !t.size || !range(unsigned(s.val),t.size,bound)) return {symbol};
            if (align>dest.align) dest.align=align;
            value[i]=unsigned(s.val);
            if (s.section==SEC_DATA && value[i]+t.size>dest.size) dest.size=value[i]+t.size;
        }
        index[i]=ns++;
        if (s.name_len>8) strings+=s.name_len+1;
    }
    if (ns==8) return {symbol};

    // All terms are bounded above, including the string and relocation tables.
    unsigned end=20+4*40;
    for (unsigned i=1; i<=4; ++i) {
        Section& s=sec[i];
        if (s.size && i!=SEC_BSS) { s.raw=end; end+=s.size; }
        if (s.count) { s.rel=end; end+=10*s.count; }
    }
    unsigned symtab=end, strtab=end+18*ns;
    end=strtab+strings;
    if (end>cap) return {limit};
    for (unsigned i=0; i<end; ++i) out[i]=0;
    put(out,0xaa64,2);
    put(out+2,4,2);
    put(out+8,symtab);
    put(out+12,ns);
    put(out+strtab,strings);
    for (unsigned i=1; i<=4; ++i) {
        const Section& s=sec[i];
        const char* name=i==SEC_TEXT ? ".text" : i==SEC_RODATA ? ".rdata" : i==SEC_DATA ? ".data" : ".bss";
        unsigned flags=i==SEC_TEXT ? 0x60000020 : i==SEC_RODATA ? 0x40000040 :
                       i==SEC_DATA ? 0xc0000040 : 0xc0000080;
        unsigned al=s.align==8 ? 4 : s.align==4 ? 3 : s.align==2 ? 2 : 1;
        uint8_t* h=out+20+40*(i-1);
        for (unsigned j=0; name[j]; ++j) h[j]=name[j];
        put(h+16,s.size);
        put(h+20,s.raw);
        put(h+24,s.rel);
        put(h+32,s.count,2);
        put(h+36,flags | (al<<20));
        uint8_t* p=out+symtab+36*(i-1);
        copy(p,h,8);
        put(p+12,i,2);
        p[16]=3; p[17]=1;
        put(p+18,s.size);
        put(p+22,s.count,2);
        put(p+30,i,2);
    }
    copy(out+sec[SEC_RODATA].raw,e.rodata,e.rodata_size);
    unsigned name_off=4;
    for (unsigned i=0; i<e.num_syms; ++i) {
        if (!index[i]) continue;
        const SymRec& s=e.syms[i];
        uint8_t* p=out+symtab+18*index[i];
        const char* name=ts.d_src+s.name_off;
        if (s.name_len<=8) copy(p,name,s.name_len);
        else {
            put(p+4,name_off);
            copy(out+strtab+name_off,name,s.name_len);
            name_off+=s.name_len+1;
        }
        put(p+8,value[i]);
        put(p+12,s.section,2);
        if (s.kind==SYM_FUNC && s.is_defined) p[14]=0x20;
        p[16]=s.linkage==LINK_STATIC ? 3 : 2;
        // Exclude stale initializer storage moved to .rdata, and zero padding.
        if (s.section==SEC_DATA)
            copy(out+sec[SEC_DATA].raw+value[i],e.data+value[i],e.types[s.type_id].size);
    }
    unsigned next=sec[SEC_TEXT].rel;
    for (unsigned i=0; i<nf; ++i) {
        const FuncJob& j=jobs[i];
        if (j.func_flags & 16u) continue;
        unsigned base=value[j.sym_id];
        if (!index[j.sym_id]) return {symbol};
        copy(out+sec[SEC_TEXT].raw+base,code+j.code_off,j.code_len);
        if (!j.reloc_count) continue;
        const RelocRec& r=relocs[j.reloc_off];
        if (r.src_sec || r.addend || r.target_kind!=REL_SYM || r.target_id>=e.num_syms ||
            !index[r.target_id] || e.syms[r.target_id].kind!=SYM_FUNC ||
            (unsigned(r.type_hi)<<8 | r.type)!=282 || r.offset!=j.code_len-4) return {relocation};
        const uint8_t* op=code+j.code_off+r.offset;
        if (op[0] || op[1] || op[2] || op[3]!=0x14) return {relocation};
        fixup(out+next,base+r.offset,index[r.target_id],3); // IMAGE_REL_ARM64_BRANCH26
        next+=10;
    }
    for (unsigned i=0; i<e.num_data_relocs; ++i) {
        const RelocRec& r=e.data_relocs[i];
        if ((r.src_sec && r.src_sec!=SEC_DATA) || r.type_hi || r.type!=R_X86_64_64 ||
            r.addend || (r.offset & 7) || !range(r.offset,8,sec[SEC_DATA].size)) return {relocation};
        for (unsigned j=0; j<i; ++j) if (e.data_relocs[j].offset==r.offset) return {relocation};
        bool pointer=false;
        for (unsigned j=0; j<e.num_syms; ++j)
            if (index[j] && e.syms[j].section==SEC_DATA && value[j]==r.offset &&
                e.types[e.syms[j].type_id].kind==TY_PTR) pointer=true;
        if (!pointer) return {relocation};
        for (unsigned j=0; j<8; ++j) if (e.data[r.offset+j]) return {relocation};
        unsigned target;
        if (r.target_kind==REL_SYM && r.target_id<e.num_syms && index[r.target_id])
            target=index[r.target_id];
        else if (r.target_kind==REL_RODATA && r.target_id<e.rodata_size) {
            target=2*(SEC_RODATA-1);
            put(out+sec[SEC_DATA].raw+r.offset,r.target_id,8); // COFF inline addend
        } else return {relocation};
        fixup(out+sec[SEC_DATA].rel+10*i,r.offset,target,14); // IMAGE_REL_ARM64_ADDR64
    }
    return {ok,end,sec[SEC_TEXT].size};
}

static __global__ void emit(const TuEnv* envs, TokenStreamSoA ts, const FuncJob* jobs, unsigned nf,
                            const uint8_t* code, unsigned code_cap, const RelocRec* relocs,
                            unsigned reloc_cap, uint8_t* out, Result* result) {
    *result=write(*envs,ts,jobs,nf,code,code_cap,relocs,reloc_cap,out,capacity);
}
} // namespace a64_coff
