#pragma once
#include "gpu_a64_dwarf_bytes.cuh"

// Included by the COFF writer after its record and bounds helpers.
namespace a64_coff {
struct DebugInput {
    const TuDesc* tu;
    const VfsFileEntry* files;
    const char* paths;
    const char* data;
    unsigned num_files, paths_size, data_size;
};

struct DebugPlan {
    static constexpr unsigned count=3;
    const char* path;
    const char* name;
    unsigned path_len, name_len, decl_line, stmt_line, column;
    unsigned first, symbol_base, text_symbol;

    __device__ static const char* section_name(unsigned n) {
        return n==0 ? ".debug_abbrev" : n==1 ? ".debug_info" : ".debug_line";
    }

    // The ordinary symbol and frame checks have already passed. Require
    // one complete leaf, so a single statement describes its whole range.
    // Recover locations from the VFS bytes: the opening brace recorded by
    // lowering is neither the declaration nor the executable statement.
    __device__ bool match(const DebugInput& in, const TuEnv& e, const TokenStreamSoA& ts,
                          const FuncJob& j, const uint8_t* code) {
        if (!in.tu || !in.files || !in.paths || !in.data || in.tu->vfs_file_id<0 ||
            unsigned(in.tu->vfs_file_id)>=in.num_files || in.tu->tu_id || in.tu->tok_start ||
            in.tu->tok_count!=11 || ts.total_tokens!=11 || !ts.d_off || !ts.d_len ||
            in.tu->func_start || in.tu->func_count!=1 || e.num_syms!=1 ||
            e.data_size || e.rodata_size || e.bss_size || e.num_data_relocs ||
            j.body_start!=5 || j.body_end!=9 || (j.func_flags & (16u|256u)) ||
            j.reloc_count || j.code_len!=8 || j.frame.frameless!=1 || (j.code_off & 3) ||
            j.frame.pac || j.frame.save_base || j.frame.leave_pc ||
            j.debug_file!=unsigned(in.tu->vfs_file_id) || !j.debug_line) return false;
        for (unsigned pc : j.frame.save_pc) if (pc) return false;
        const SymRec& s=e.syms[j.sym_id];
        const TypeRec& ft=e.types[j.type_id];
        if (s.linkage!=LINK_GLOBAL ||
            s.name_off!=ts.d_off[1] || s.name_len!=ts.d_len[1] ||
            ft.base!=TID_I32 || ft.members_count || e.types[TID_I32].kind!=TY_I32 ||
            e.types[TID_I32].is_unsigned) return false;
        const VfsFileEntry& f=in.files[in.tu->vfs_file_id];
        if (!f.path_len || f.path_len>4096 || !range(f.path_off,f.path_len,in.paths_size) ||
            !f.data_len || f.data_len>section_limit || !range(f.data_off,f.data_len,in.data_size))
            return false;
        path=in.paths+f.path_off;
        path_len=f.path_len;
        if (path[0]!='/') return false;
        for (unsigned i=0; i<path_len; ++i) if (!path[i]) return false;
        name=ts.d_src+s.name_off;
        name_len=s.name_len;

        // Match all ten expanded tokens to unexpanded spelling in order.
        // No directives, comments, line splices or macro-generated tokens.
        const uint8_t kinds[]={TK_INT_KW,TK_IDENT,TK_LPAREN,TK_VOID,TK_RPAREN,TK_LBRACE,
                               TK_RETURN,TK_INT,TK_SEMI,TK_RBRACE,TK_EOF};
        const char* src=in.data+f.data_off;
        unsigned at=0, line=1, start=0, value=0;
        for (unsigned t=0; t<sizeof(kinds); ++t) {
            if (ts.d_kind[t]!=kinds[t] || ts.d_flags[t]) return false;
            while (at<f.data_len) {
                char c=src[at];
                if (c=='\n') { ++line; start=at+1; }
                else if (c!=' ' && c!='\t') break;
                ++at;
            }
            if (kinds[t]==TK_EOF) return at==f.data_len &&
                instruction(code)==(value ? 0x52800000u | (value<<5) : 0x2a1f03e0u) &&
                instruction(code+4)==0xd65f03c0;
            unsigned off=ts.d_off[t], len=ts.d_len[t];
            if (!len || !range(off,len,ts.src_size) || !range(at,len,f.data_len) ||
                (t && off<ts.d_off[t-1]+ts.d_len[t-1])) return false;
            if (t==1) decl_line=line;
            if (t==6) { stmt_line=line; column=at-start+1; }
            if (t==7 && (len>5 || (len>1 && src[at]=='0'))) return false;
            for (unsigned k=0; k<len; ++k) {
                char c=src[at++];
                if (ts.d_src[off+k]!=c) return false;
                if (t==7) {
                    if (c<'0' || c>'9') return false;
                    value=value*10+unsigned(c-'0');
                    if (value>65535) return false;
                }
            }
        }
        return false;
    }

    // Size and then write the same DWARF32 records. Use inline strings and
    // CU-relative type references. Every section offset needs ARM64_SECREL
    // (8) and every address needs ARM64_ADDR64 (14), including in COMDATs.
    __device__ void emit(Section* sec, uint8_t* out) const {
        Section& abbrev=sec[first];
        Section& info=sec[first+1];
        Section& line=sec[first+2];
        const uint8_t forms[]={
            1,0x11,1, 0x25,8, 0x13,5, 3,8, 0x10,0x17, 0x11,1, 0x12,6, 0,0, // CU
            2,0x2e,0, 0x11,1, 0x12,6, 0x40,0x18, 3,8, 0x3a,0x0b, 0x3b,0x0f,
            0x27,0x19, 0x49,0x13, 0x3f,0x19, 0,0, // prototyped external subprogram
            3,0x24,0, 3,8, 0x3e,0x0b, 0x0b,0x0b, 0,0, // base type
            0
        };
        abbrev.size=sizeof(forms);
        if (out) copy(out+abbrev.raw,forms,sizeof(forms));
        A64DwarfBytes d{out ? out+info.raw : nullptr,0};
        info.count=0;
        auto ref=[&](unsigned sym, unsigned type) {
            if (out) fixup(out+info.rel+10*info.count,d.pos,sym,type);
            ++info.count;
            d.word(0);
            if (type==14) d.word(0);
        };
        d.word(0); d.byte(4); d.byte(0); ref(symbol_base,8); d.byte(8);
        d.byte(1); d.string("gpucc",5); d.byte(0x1d); d.byte(0); // C11
        d.string(path,path_len);
        ref(symbol_base+4,8); // stmt_list
        ref(text_symbol,14); d.word(8);
        d.byte(2); ref(text_symbol,14); d.word(8);
        d.byte(1); d.byte(0x6f); // DW_OP_reg31, unchanged SP
        d.string(name,name_len); d.byte(1); d.leb(decl_line);
        d.word(d.pos+4); // DW_FORM_ref4 to the following DIE
        d.byte(3); d.string("int",3); d.byte(5); d.byte(4);
        d.byte(0); d.length(0);
        info.size=d.pos;

        A64DwarfBytes l{out ? out+line.raw : nullptr,0};
        l.word(0); l.byte(4); l.byte(0); l.word(0);
        const uint8_t header[]={1,1,1,251,14,13, 0,1,1,1,1,0,0,0,1,0,0,1, 0};
        for (uint8_t b : header) l.byte(b);
        l.string(path,path_len); l.word(0); // directory, mtime, size, end of file table
        l.length(6);
        l.byte(5); l.leb(column);
        l.byte(10); // DW_LNS_set_prologue_end
        l.byte(0); l.byte(9); l.byte(2); // DW_LNE_set_address
        line.count=1;
        if (out) fixup(out+line.rel,l.pos,text_symbol,14);
        l.word(0); l.word(0);
        l.byte(3); l.sleb(stmt_line-1); l.byte(1); // advance_line, copy
        l.byte(2); l.byte(8); // advance_pc
        l.byte(0); l.byte(1); l.byte(1); // end_sequence
        l.length(0);
        line.size=l.pos;
    }
};
} // namespace a64_coff
