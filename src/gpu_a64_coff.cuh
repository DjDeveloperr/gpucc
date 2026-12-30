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
constexpr uint64_t allowed = required | CF_A64_DWARF4 | CF_FUNC_SECTIONS | CF_A64_COFF_MINGW |
                             CF_A64_COFF_ASYNC | CF_A64_COFF_MAYTRAP | CF_A64_OPT | CF_A64_OPT3 | CF_FREESTANDING |
                             CF_NO_BUILTIN | CF_C17 | CF_STRICT_ANSI |
                             CF_ERR_VLA | CF_ERR_POINTER_ARITH;

enum Error : unsigned { ok, limit, abi, frame, symbol, relocation, async_frame, fp_sequence, split_frame, debug_source };
struct Result { Error error; unsigned bytes=0, text=0; };

__device__ inline bool range(unsigned off, unsigned size, unsigned cap) {
    return off <= cap && size <= cap-off;
}

// The one permitted underscore keyword must belong to a file-scope
// prototype or definition with an explicit scalar or pointer return type.
// Keep expressions, parameters and indirect declarators outside this subset.
__device__ inline bool cdecl_declaration(const TokenStreamSoA& ts, unsigned start, unsigned i) {
    if (!a64_cdecl_before_function(ts,i,ts.total_tokens)) return false;
    bool typed=false;
    for (unsigned j=start; j<i; ++j) {
        switch (ts.d_kind[j]) {
        case TK_EXTERN: case TK_STATIC: case TK_CONST: case TK_VOLATILE: break;
        case TK_VOID: case TK_BOOL: case TK_CHAR_KW: case TK_SHORT: case TK_INT_KW:
        case TK_SIGNED: case TK_UNSIGNED: case TK_FLOAT_KW: case TK_DOUBLE: typed=true; break;
        case TK_STAR: if (!typed) return false; break;
        default: return false;
        }
    }
    if (!typed) return false;
    for (unsigned j=i+3; j+1<ts.total_tokens; ++j) {
        unsigned k=ts.d_kind[j];
        if (k==TK_RPAREN) return ts.d_kind[j+1]==TK_SEMI || ts.d_kind[j+1]==TK_LBRACE;
        if (k==TK_LPAREN || k==TK_SEMI || k==TK_LBRACE || k==TK_RBRACE) return false;
    }
    return false;
}

// The shared type pool coalesces long and long long. Check the expanded
// tokens as well as the final ABI, including types used only in sizeof.
__device__ inline bool supported_tokens(const TokenStreamSoA& ts) {
    unsigned depth=0, start=0;
    for (unsigned i=0; i<ts.total_tokens; ++i) {
        unsigned k=ts.d_kind[i];
        if (k>=TK_COUNT || k==TK_LONG || k==TK_STRUCT || k==TK_UNION || k==TK_ENUM || k==TK_COMPLEX ||
            k==TK_ELLIPSIS || k==TK_REGISTER || k==TK_INLINE || k==TK_HASH || k==TK_HASHHASH ||
            (k>=TK_ATTRIBUTE && k<TK_LPAREN) || (ts.d_flags[i] & (TF_LONG | TF_LLONG | TF_LDOUBLE | TF_WIDE)))
            return false;
        if (k==TK_LBRACE) ++depth;
        if (k==TK_RBRACE && depth) --depth;
        if (!depth && (k==TK_SEMI || k==TK_RBRACE)) start=i+1;
        if (k==TK_IDENT) {
            if (!ts.d_src || !ts.d_off || !ts.d_len) return false;
            unsigned off=ts.d_off[i], n=ts.d_len[i];
            if (!n || !range(off,n,ts.src_size)) return false;
            const char* p=ts.d_src+off;
            // Reject unclassified extension keywords such as __declspec,
            // __vectorcall, _Atomic and SEH constructs (__try, __except,
            // __finally, __leave), even in unreachable code.
            if (p[0]=='_' && (depth || !cdecl_declaration(ts,start,i))) {
                // The frontend recognizes explicit scalar fabs even under
                // -fno-builtin. Allow only a direct return of this call,
                // never a declaration or another extension identifier.
                if (!i || i+4>=ts.total_tokens || ts.d_kind[i-1]!=TK_RETURN ||
                    ts.d_kind[i+1]!=TK_LPAREN || ts.d_kind[i+2]!=TK_IDENT ||
                    ts.d_kind[i+3]!=TK_RPAREN || ts.d_kind[i+4]!=TK_SEMI ||
                    (!dev_streq_cstr(p,n,"__builtin_fabs") && !dev_streq_cstr(p,n,"__builtin_fabsf")))
                    return false;
            }
        }
    }
    return true;
}

__device__ inline bool scalar(const TuEnv& e, unsigned id) {
    if (id>=e.num_types) return false;
    const TypeRec& t=e.types[id];
    if (t.addr_space || t.is_atomic || t.is_vla || t.is_packed) return false;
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
    unsigned size, raw, count, rel, align, owner;
};

__device__ inline unsigned instruction(const uint8_t* p) {
    return p[0] | (unsigned(p[1])<<8) | (unsigned(p[2])<<16) | (unsigned(p[3])<<24);
}

} // namespace a64_coff
#include "gpu_a64_coff_dwarf.cuh"
namespace a64_coff {

// Without a runtime function record Windows unwinds by returning through
// LR. Prove that SP, LR and all nonvolatile registers still hold their
// incoming values at every PC. Do not trust just the frameless marker or
// the last instruction. The relocation pass also checks the tail target.
__device__ inline bool async_leaf(const uint8_t* code, unsigned size, bool tail) {
    if (size!=4 && size!=8) return false;
    if (instruction(code+size-4)!=(tail ? 0x14000000u : 0xd65f03c0u)) return false;
    if (size==4) return true;
    unsigned op=instruction(code);
    if (tail) return op==0xd2800001 || (op & ~0x001fffe0u)==0x52800000; // zero x1 or movz w0
    if (op==0x2a1f03e0 || op==0xaa1f03e0) return true; // mov w0,wzr or x0,xzr
    // Scalar sign operations touch only volatile v0. This proves the
    // unwind property of lowered code, independent of frontend support.
    if (op==0x1e20c000 || op==0x1e60c000 || op==0x1e214000 || op==0x1e614000) return true;
    unsigned move=op & ~0x003fffe0u; // ignore only imm16 and the 32-bit shift selector
    return move==0x52800000 || move==0x12800000; // movz/movn w0
}

// A64Emitter's optimized int(void) -> int(void) direct call. Only the
// frameless bit is populated for COFF. Verify the entire instruction stream
// before describing it with a single FP-based unwind program.
constexpr unsigned call_offset=11*4;
__device__ inline bool call_frame(const uint8_t* code, unsigned size) {
    if (size!=21*4 && size!=23*4) return false;
    constexpr unsigned prefix[]={
        0xa9bf7bfd, 0x910003ef, 0xaa0f03fd, // stp fp,lr,[sp,#-16]!; x15=sp; fp=x15
        0xaa0f03eb, 0xf10041ef, 0x927cedff, // save x15 in x11, reserve 16 bytes
        0x928001e9, 0x8a0901ef, 0x927cedff, // align x15 and SP
        0xf80001eb, 0xd2e00008, 0x94000000, // save x11, zero x8, bl <symbol>
        0x910003ef, 0xaa0003e8, 0xf84001ef, // x15=sp; x8=x0; reload x15
        0x927cedff, 0x93407d08              // restore SP; sxtw x8,w8
    };
    for (unsigned op : prefix) {
        if (instruction(code)!=op) return false;
        code+=4;
    }
    if (size==23*4) {
        // Optional adds/subs w8,w8,#imm12 followed by sxtw x8,w8.
        unsigned op=instruction(code) & ~(0xfffu<<10);
        if ((op!=0x31000108 && op!=0x71000108) || instruction(code+4)!=0x93407d08)
            return false;
        code+=8;
    }
    return instruction(code)==0x910003bf && instruction(code+4)==0xa8c17bfd &&
           instruction(code+8)==0xaa0803e0 && instruction(code+12)==0xd65f03c0;
}

// A COMDAT key must identify one function unambiguously. Only accept
// ordinary C names, since GNU Windows also uses them in section headers.
__device__ inline bool valid_split_symbol(const TuEnv& e, const TokenStreamSoA& ts,
                                         const unsigned* index, unsigned i) {
    const SymRec& s=e.syms[i];
    if (s.explicit_section || s.explicit_align || s.no_return) return false;
    const char* name=ts.d_src+s.name_off;
    for (unsigned k=0; k<s.name_len; ++k) {
        char c=name[k];
        if (!(c>='a' && c<='z') && !(c>='A' && c<='Z') &&
            !(k && (c=='_' || (c>='0' && c<='9')))) return false;
    }
    for (unsigned k=0; k<i; ++k) {
        if (!index[k]) continue;
        const SymRec& prev=e.syms[k];
        if (s.kind==SYM_VAR && s.is_defined && prev.section==s.section &&
            s.val<prev.val+e.types[prev.type_id].size && prev.val<s.val+e.types[s.type_id].size)
            return false;
        if (prev.name_len!=s.name_len) continue;
        unsigned n=0;
        while (n<s.name_len && name[n]==ts.d_src[prev.name_off+n]) ++n;
        if (n==s.name_len) return false;
    }
    return true;
}

// The four ordinary section symbols and their auxiliaries precede the
// COMDATs. Each COMDAT has a static section symbol, an auxiliary section
// definition and then its key (the function), even for internal linkage.
__device__ inline unsigned comdat_symbol(unsigned section) {
    return 2*(SEC_FIRST_CUSTOM-1) + 3*(section-SEC_FIRST_CUSTOM);
}

// COFF's section checksum is reflected CRC-32 with zero initial state
// and no final complement, over the bytes before applying relocations.
__device__ inline unsigned checksum(const uint8_t* p, unsigned size) {
    unsigned crc=0;
    for (unsigned i=0; i<size; ++i) {
        crc^=p[i];
        for (unsigned bit=0; bit<8; ++bit)
            crc=(crc>>1) ^ ((crc & 1) ? 0xedb88320u : 0u);
    }
    return crc;
}

// Both signatures have already passed supported_type. Match the register
// forwarding and optional constant argument emitted by A64SiblingCall.
__device__ inline bool tail_signature(const TuEnv& e, const TypeRec& from, const TypeRec& to,
                                      const uint8_t* code, unsigned size) {
    if (from.base!=to.base || from.members_count!=1 || to.members_count!=size/4) return false;
    unsigned arg=e.types[e.params[from.members_start].type_id].kind;
    unsigned first=e.types[e.params[to.members_start].type_id].kind;
    unsigned second=size==8 ? e.types[e.params[to.members_start+1].type_id].kind : 0;
    if (arg==TY_PTR)
        return (from.base==TID_I32 || from.base==TID_U32) && first==TY_PTR &&
               (size==4 || (second==TY_PTR && instruction(code)==0xd2800001));
    if ((arg!=TY_F32 && arg!=TY_F64) || (from.base!=TID_F32 && from.base!=TID_F64)) return false;
    if (size==4) return first==arg;
    unsigned other=first==arg ? second : first;
    return (first==arg || second==arg) && other>=TY_BOOL && other<=TY_U32 &&
           (instruction(code) & ~0x001fffe0u)==0x52800000;
}

// Unsplit objects may instead need unwind sections after the four ordinary sections.
constexpr unsigned xdata=5, pdata=6;
__device__ inline void unwind(uint8_t* out, const Section* sec, unsigned n,
                              unsigned base, unsigned length) {
    // Full .xdata with one final epilogue starting at byte 4 of two code
    // words. set_fp recovers SP even during the temporary call allocation.
    // Account for both extra moves when unwinding a partial prologue/exit.
    uint8_t* x=out+sec[xdata].raw+12*n;
    put(x,(length/4) | (1u<<21) | (4u<<22) | (2u<<27));
    put(x+4,0xe481e3e1); // set_fp, nop (mov x15,sp), save_fplr_x 16, end
    put(x+8,0xe4e381e1); // set_fp, save_fplr_x 16, nop (mov x0,x8), end

    // IMAGE_REL_ARM64_ADDR32NB section references with inline addends.
    uint8_t* p=out+sec[pdata].raw+8*n;
    put(p,base);
    put(p+4,12*n);
    uint8_t* r=out+sec[pdata].rel+20*n;
    fixup(r,8*n,2*(SEC_TEXT-1),2);
    fixup(r+10,8*n+4,2*(xdata-1),2);
}

__device__ inline Result write(const TuEnv& e, const TokenStreamSoA& ts,
                               const FuncJob* jobs, unsigned nf, const uint8_t* code, unsigned code_cap,
                               const RelocRec* relocs, unsigned reloc_cap, uint8_t* out, unsigned cap,
                               DebugInput input={}) {
    if (nf>max_functions || ts.total_tokens>max_tokens || e.num_syms>max_symbols ||
        (ts.src_cap && ts.src_size>ts.src_cap) || (ts.cap_tokens && ts.total_tokens>ts.cap_tokens) ||
        e.expression_exhausted || e.num_fields>e.max_fields ||
        e.num_syms>e.max_syms || e.num_types>e.max_types || e.num_params>e.max_params ||
        e.num_data_relocs>max_symbols || e.num_data_relocs>e.max_data_relocs ||
        e.rodata_size>e.rodata_cap || e.data_size>e.data_cap || e.data_size>section_limit ||
        e.rodata_size>section_limit || e.bss_size>section_limit || e.storage_exhausted ||
        e.symbols_exhausted || e.field_scratch_exhausted || e.param_scratch_exhausted) return {limit};
    const bool debug=e.compile_flags & CF_A64_DWARF4;
    const bool split=e.compile_flags & CF_FUNC_SECTIONS;
    const bool mingw=e.compile_flags & CF_A64_COFF_MINGW;
    if (!out || (nf && !jobs) || (e.num_syms && (!e.syms || !ts.d_src)) ||
        (e.num_types && !e.types) || (e.num_params && !e.params) ||
        (e.data_size && !e.data) || (e.rodata_size && !e.rodata) ||
        (e.num_data_relocs && !e.data_relocs) ||
        (ts.total_tokens && (!ts.d_kind || !ts.d_flags))) return {limit};
    if ((e.compile_flags & required)!=required || (e.compile_flags & ~allowed) ||
        (mingw && (e.compile_flags & CF_A64_COFF_ASYNC)) ||
        e.num_custom_secs || e.num_cdata_items || e.num_top_asms || e.has_real_asm ||
        e.num_compound_literals || !supported_tokens(ts)) return {abi};

    // Preserve the fixed data section numbers. With function sections
    // .text stays empty and each live job gets its own section number.
    Section sec[SEC_FIRST_CUSTOM+max_functions+DebugPlan::max_sections]{};
    uint8_t function_section[max_symbols]{};
    unsigned sections=SEC_FIRST_CUSTOM-1, text_bytes=0;
    sec[SEC_TEXT].align=4;
    sec[SEC_RODATA].size=e.rodata_size;
    sec[SEC_DATA].count=e.num_data_relocs;
    sec[SEC_BSS].size=e.bss_size;
    unsigned frames=0;
    unsigned index[max_symbols]{}, value[max_symbols];
    for (unsigned i=0; i<e.num_syms; ++i) value[i]=UINT32_MAX;
    for (unsigned i=0; i<nf; ++i) {
        const FuncJob& j=jobs[i];
        if (j.func_flags & 16u) {
            // Reachability clears the definition and lowering clears both counts.
            if (split && (j.tu_id || j.sym_id>=e.num_syms || j.code_len || j.reloc_count ||
                e.syms[j.sym_id].kind!=SYM_FUNC || e.syms[j.sym_id].is_defined ||
                e.syms[j.sym_id].linkage!=LINK_LOCAL)) return {symbol};
            continue;
        }
        if (j.tu_id || j.sym_id>=e.num_syms || value[j.sym_id]!=UINT32_MAX ||
            e.syms[j.sym_id].kind!=SYM_FUNC || !e.syms[j.sym_id].is_defined ||
            e.syms[j.sym_id].section!=SEC_TEXT || j.type_id!=e.syms[j.sym_id].type_id) return {symbol};
        if (j.error_code || (j.func_flags & 64u) || j.jump_head || j.bug_head ||
            !j.code_len || (j.code_len & 3)) return {frame};
        if (!code || (j.reloc_count && !relocs) || !range(j.code_off,j.code_len,code_cap) ||
            !range(text_bytes,j.code_len,section_limit) || !range(j.reloc_off,j.reloc_count,reloc_cap))
            return {limit};
        if (j.reloc_count>1) return {relocation};
        const uint8_t* start=code+j.code_off;
        if (split) {
            // No associative .pdata/.xdata yet. Prove the complete leaf
            // sequence even when asynchronous exceptions were not requested.
            if (j.frame.frameless!=1 || j.frame.pac || j.frame.save_base || j.frame.leave_pc ||
                (j.code_off & 3) || !async_leaf(start,j.code_len,j.reloc_count!=0)) return {split_frame};
            for (unsigned pc : j.frame.save_pc) if (pc) return {split_frame};
            for (unsigned k=0; k<i; ++k) {
                const FuncJob& prev=jobs[k];
                if (prev.func_flags & 16u) continue;
                if (j.code_off<prev.code_off+prev.code_len && prev.code_off<j.code_off+j.code_len)
                    return {frame};
                if (j.reloc_count && prev.reloc_count && j.reloc_off==prev.reloc_off) return {relocation};
            }
        } else if (j.frame.frameless) {
            // These leaf forms perform no trapping FP arithmetic. FABS
            // and FNEG only change the sign bit. A tail transfer delegates
            // to the original callee without speculating any operation.
            if ((e.compile_flags & (CF_A64_COFF_ASYNC | CF_A64_COFF_MAYTRAP)) &&
                !async_leaf(start,j.code_len,j.reloc_count!=0))
                return {(e.compile_flags & CF_A64_COFF_ASYNC) ? async_frame : fp_sequence};
            // Only the sibling selector's final B can replace ret x30.
            if (instruction(start)==0xa9bf7bfd ||
                (!j.reloc_count && instruction(start+j.code_len-4)!=0xd65f03c0)) return {frame};
        } else {
            // call_frame verifies every PC covered by unwind(), including
            // partial prologues and epilogues, in either exception mode.
            if (!j.reloc_count || !call_frame(start,j.code_len)) return {frame};
            ++frames;
        }
        unsigned section=split ? ++sections : SEC_TEXT;
        function_section[j.sym_id]=section;
        Section& text=sec[section];
        text.owner=j.sym_id;
        text.align=4;
        text_bytes+=j.code_len;
        value[j.sym_id]=text.size;
        text.size+=j.code_len;
        text.count+=j.reloc_count;
    }

    // At most max_functions records, each 12 bytes of .xdata, 8 of .pdata.
    if (frames) {
        sections=pdata;
        sec[xdata].align=sec[pdata].align=4;
        sec[xdata].size=12*frames;
        sec[pdata].size=8*frames;
        sec[pdata].count=2*frames;
    }
    unsigned ns=split ? comdat_symbol(sections+1) : 2*sections, strings=4;
    if (debug && (nf!=1 || (jobs[0].func_flags & 16u))) return {debug_source};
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
        if ((split || debug) && !valid_split_symbol(e,ts,index,i)) return {symbol};
        if (split && function_section[i]) {
            index[i]=comdat_symbol(function_section[i])+2;
            if (mingw && 6+s.name_len>8) strings+=6+s.name_len+1;
        } else index[i]=ns++;
        if (s.name_len>8) strings+=s.name_len+1;
    }
    if (ns==2*sections) return {symbol};

    DebugPlan plan{};
    if (debug) {
        if (!plan.match(input,e,ts,jobs[0],code+jobs[0].code_off)) return {debug_source};
        // Append debug symbols after validating the function and determining
        // whether the parameter needs a separate location list.
        plan.first=sections+1;
        plan.symbol_base=ns;
        plan.text_symbol=split ? comdat_symbol(SEC_FIRST_CUSTOM) : 2*(SEC_TEXT-1);
        sections+=plan.section_count();
        ns+=2*plan.section_count();
        plan.emit(sec,nullptr);
        for (unsigned i=plan.first; i<=sections; ++i) {
            if (sec[i].size>section_limit) return {limit};
            const char* name=plan.section_name(i-plan.first);
            for (unsigned k=0; name[k]; ++k) ++strings;
            ++strings;
        }
    }

    // All terms are bounded above, including the string and relocation tables.
    unsigned end=20+sections*40;
    for (unsigned i=1; i<=sections; ++i) {
        Section& s=sec[i];
        if (s.size && i!=SEC_BSS) { s.raw=end; end+=s.size; }
        if (s.count) { s.rel=end; end+=10*s.count; }
    }
    unsigned symtab=end, strtab=end+18*ns;
    end=strtab+strings;
    if (end>cap) return {limit};
    for (unsigned i=0; i<end; ++i) out[i]=0;
    put(out,0xaa64,2);
    put(out+2,sections,2);
    put(out+8,symtab);
    put(out+12,ns);
    put(out+strtab,strings);
    unsigned name_off=4;
    for (unsigned i=1; i<=sections; ++i) {
        const Section& s=sec[i];
        bool dwarf=debug && i>=plan.first;
        bool comdat=split && !dwarf && i>=SEC_FIRST_CUSTOM;
        bool executable=comdat || i==SEC_TEXT;
        const char* name=dwarf ? plan.section_name(i-plan.first) : executable ? ".text" :
                         i==SEC_RODATA ? ".rdata" : i==SEC_DATA ? ".data" : i==SEC_BSS ? ".bss" :
                         i==xdata ? ".xdata" : ".pdata";
        unsigned flags=dwarf ? 0x42000040 : executable ? 0x60000020 : i==SEC_DATA ? 0xc0000040 :
                       i==SEC_BSS ? 0xc0000080 : 0x40000040;
        unsigned al=s.align==8 ? 4 : s.align==4 ? 3 : s.align==2 ? 2 : 1;
        uint8_t* h=out+20+40*(i-1);
        unsigned sym=dwarf ? plan.symbol_base+2*(i-plan.first) : comdat ? comdat_symbol(i) : 2*(i-1);
        uint8_t* p=out+symtab+18*sym;
        if (dwarf || (comdat && mingw)) {
            unsigned len=0;
            if (dwarf) {
                while (name[len]) { out[strtab+name_off+len]=name[len]; ++len; }
            } else {
                const SymRec& fn=e.syms[s.owner];
                len=6+fn.name_len;
                uint8_t* dest=len<=8 ? h : out+strtab+name_off;
                copy(dest,".text$",6);
                copy(dest+6,ts.d_src+fn.name_off,fn.name_len);
            }
            if (len>8) {
                // Long section headers use /decimal. The section symbol
                // uses a binary offset into the same COFF string table.
                put(p+4,name_off);
                h[0]='/';
                unsigned digits=1;
                for (unsigned n=name_off; n>=10; n/=10) ++digits;
                for (unsigned n=name_off; digits; n/=10) h[digits--]='0'+n%10;
                name_off+=len+1;
            } else copy(p,h,8);
        } else {
            for (unsigned j=0; name[j]; ++j) h[j]=name[j];
            copy(p,h,8);
        }
        put(h+16,s.size);
        put(h+20,s.raw);
        put(h+24,s.rel);
        put(h+32,s.count,2);
        put(h+36,flags | (al<<20) | (comdat ? 0x1000u : 0u)); // IMAGE_SCN_LNK_COMDAT
        if (comdat) p[32]=1; // IMAGE_COMDAT_SELECT_NODUPLICATES
        put(p+12,i,2);
        p[16]=3; p[17]=1;
        put(p+18,s.size);
        put(p+22,s.count,2);
        put(p+30,i,2);
    }
    copy(out+sec[SEC_RODATA].raw,e.rodata,e.rodata_size);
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
        put(p+12,function_section[i] ? function_section[i] : s.section,2);
        if (s.kind==SYM_FUNC && s.is_defined) p[14]=0x20;
        p[16]=s.linkage==LINK_STATIC ? 3 : 2;
        // Exclude stale initializer storage moved to .rdata, and zero padding.
        if (s.section==SEC_DATA)
            copy(out+sec[SEC_DATA].raw+value[i],e.data+value[i],e.types[s.type_id].size);
    }
    unsigned next=sec[SEC_TEXT].rel, record=0;
    for (unsigned i=0; i<nf; ++i) {
        const FuncJob& j=jobs[i];
        if (j.func_flags & 16u) continue;
        unsigned base=value[j.sym_id];
        if (!index[j.sym_id]) return {symbol};
        unsigned section=function_section[j.sym_id];
        const Section& text=sec[section];
        copy(out+text.raw+base,code+j.code_off,j.code_len);
        if (split) {
            put(out+symtab+18*comdat_symbol(section)+26,checksum(code+j.code_off,j.code_len));
            next=text.rel;
        }
        if (!j.reloc_count) continue;
        const RelocRec& r=relocs[j.reloc_off];
        if (r.src_sec || r.addend || r.target_kind!=REL_SYM || r.target_id>=e.num_syms ||
            !index[r.target_id] || e.syms[r.target_id].kind!=SYM_FUNC) return {relocation};
        unsigned type=(unsigned(r.type_hi)<<8) | r.type;
        if (j.frame.frameless) {
            if (type!=282 || r.offset!=j.code_len-4 ||
                instruction(code+j.code_off+r.offset)!=0x14000000) return {relocation};
            if (split && !tail_signature(e,e.types[j.type_id],e.types[e.syms[r.target_id].type_id],
                                         code+j.code_off,j.code_len)) return {abi};
        } else {
            if (type!=283 || r.offset!=call_offset) return {relocation};
            const TypeRec& from=e.types[j.type_id];
            const TypeRec& to=e.types[e.syms[r.target_id].type_id];
            if (from.members_count || to.members_count || from.base!=TID_I32 || to.base!=TID_I32)
                return {abi};
            unwind(out,sec,record++,base,j.code_len);
        }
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
    if (debug) plan.emit(sec,out);
    return {ok,end,text_bytes};
}

static __global__ void emit(const TuEnv* envs, TokenStreamSoA ts, const FuncJob* jobs, unsigned nf,
                            const uint8_t* code, unsigned code_cap, const RelocRec* relocs,
                            unsigned reloc_cap, uint8_t* out, Result* result, DebugInput input) {
    *result=write(*envs,ts,jobs,nf,code,code_cap,relocs,reloc_cap,out,capacity,input);
}
} // namespace a64_coff
