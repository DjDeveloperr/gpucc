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
    static constexpr unsigned max_sections=4;
    const char* path;
    const char* name;
    const char* param;
    unsigned param_len, param_line, code_len, clobber_pc;
    unsigned path_len, name_len, decl_line, stmt_line, column;
    unsigned first, symbol_base, text_symbol;
    unsigned type_id, op_line, op_column;

    __device__ unsigned section_count() const { return clobber_pc ? 4 : 3; }

    __device__ static const char* section_name(unsigned n) {
        return n==0 ? ".debug_abbrev" : n==1 ? ".debug_info" : n==2 ? ".debug_line" : ".debug_loc";
    }

    // The ordinary symbol and frame checks have already passed. Require
    // one complete leaf, so a single statement describes its whole range.
    // Recover locations from the VFS bytes: the opening brace recorded by
    // lowering is neither the declaration nor the executable statement.
    __device__ bool match(const DebugInput& in, const TuEnv& e, const TokenStreamSoA& ts,
                          const FuncJob& j, const uint8_t* code) {
        const TypeRec& ft=e.types[j.type_id];
        const unsigned args=ft.members_count;
        type_id=ft.base;
        const bool fp=type_id==TID_F32 || type_id==TID_F64;
        if (type_id>=e.num_types) return false;
        const TypeRec& result=e.types[type_id];
        if (fp) {
            if (args!=1 || result.kind!=(type_id==TID_F32 ? TY_F32 : TY_F64)) return false;
        } else if (args>1 || type_id!=TID_I32 || result.kind!=TY_I32 || result.is_unsigned) return false;
        if (!in.tu || in.tu->error_code || !in.files || !in.paths || !in.data || in.tu->vfs_file_id<0 ||
            unsigned(in.tu->vfs_file_id)>=in.num_files || in.tu->tu_id || in.tu->tok_start ||
            in.tu->tok_count<11+args || in.tu->tok_count>(fp ? 15u : 11+args) ||
            ts.total_tokens!=in.tu->tok_count || !ts.d_off || !ts.d_len ||
            in.tu->func_start || in.tu->func_count!=1 || e.num_syms!=1 ||
            e.data_size || e.rodata_size || e.bss_size || e.num_data_relocs ||
            j.body_start!=5+args || j.body_end!=ts.total_tokens-2 || (j.func_flags & (16u|256u)) ||
            j.reloc_count || (j.code_len!=4 && j.code_len!=8) || j.frame.frameless!=1 || (j.code_off & 3) ||
            j.frame.pac || j.frame.save_base || j.frame.leave_pc ||
            j.debug_file!=unsigned(in.tu->vfs_file_id) || !j.debug_line) return false;
        for (unsigned pc : j.frame.save_pc) if (pc) return false;
        const SymRec& s=e.syms[j.sym_id];
        if (s.linkage!=LINK_GLOBAL || s.name_off!=ts.d_off[1] || s.name_len!=ts.d_len[1])
            return false;
        code_len=j.code_len;
        clobber_pc=op_line=op_column=0;
        if (instruction(code+code_len-4)!=0xd65f03c0) return false; // ret x30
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

        // Match each expanded token against the original bytes. Require
        // whitespace between adjacent words so a merged spelling cannot
        // supply a plausible declaration or statement location.
        const char* src=in.data+f.data_off;
        unsigned at=0, line=1, start=0, t=0;
        auto take=[&](unsigned kind, const char* spelling, bool separated=false) {
            if (t>=ts.total_tokens || ts.d_kind[t]!=kind || ts.d_flags[t]) return false;
            unsigned before=at;
            while (at<f.data_len) {
                char c=src[at];
                if (c=='\n') { ++line; start=at+1; }
                else if (c!=' ' && c!='\t') break;
                ++at;
            }
            if (separated && at==before) return false;
            if (kind==TK_EOF) return at==f.data_len && t+1==ts.total_tokens;
            unsigned off=ts.d_off[t], len=ts.d_len[t];
            if (!len || !range(off,len,ts.src_size) || !range(at,len,f.data_len) ||
                (t && off<ts.d_off[t-1]+ts.d_len[t-1]) ||
                !dev_streq(ts.d_src+off,len,src+at,len) ||
                (spelling && !dev_streq_cstr(src+at,len,spelling))) return false;
            if (kind==TK_RETURN) { stmt_line=line; column=at-start+1; }
            if (fp && t==j.body_start+2 && code_len==8) { op_line=line; op_column=at-start+1; }
            at+=len;
            ++t;
            return true;
        };
        auto take_type=[&] {
            if (type_id==TID_F32) return take(TK_FLOAT_KW,"float");
            if (type_id==TID_F64) return take(TK_DOUBLE,"double");
            return take(TK_INT_KW,"int");
        };
        if (!take_type() || !take(TK_IDENT,nullptr,true)) return false;
        decl_line=line;
        if (!take(TK_LPAREN,"(")) return false;
        if (args) {
            if (!take_type() || !take(TK_IDENT,nullptr,true)) return false;
            const FuncParamRec& p=e.params[ft.members_start];
            if (p.type_id!=type_id || p.name_off!=ts.d_off[t-1] || p.name_len!=ts.d_len[t-1] ||
                p.name_len>255 || !ts.d_val || p.name_hash!=ts.d_val[t-1]) return false;
            param=ts.d_src+p.name_off;
            param_len=p.name_len;
            param_line=line;
            if (p.name_hash!=fnv1a_hash(param,param_len)) return false;
            for (unsigned i=0; i<param_len; ++i) {
                char c=param[i];
                if (!(c>='a' && c<='z') && !(c>='A' && c<='Z') &&
                    !(i && (c=='_' || (c>='0' && c<='9')))) return false;
            }
        } else if (!take(TK_VOID,"void")) return false;
        if (!take(TK_RPAREN,")") || !take(TK_LBRACE,"{") || !take(TK_RETURN,"return"))
            return false;
        auto use_param=[&](bool separated) {
            return take(TK_IDENT,nullptr,separated) && ts.d_val[t-1]==e.params[ft.members_start].name_hash &&
                   dev_streq(param,param_len,ts.d_src+ts.d_off[t-1],ts.d_len[t-1]);
        };
        if (args && code_len==4) {
            // RET alone preserves the incoming parameter for the whole function.
            if (!use_param(true)) return false;
        } else if (fp) {
            const bool single=type_id==TID_F32;
            unsigned op=instruction(code);
            if (op==(single ? 0x1e214000u : 0x1e614000u)) {
                if (!take(TK_MINUS,"-") || !use_param(false)) return false;
            } else if (op==(single ? 0x1e20c000u : 0x1e60c000u)) {
                if (!take(TK_IDENT,single ? "__builtin_fabsf" : "__builtin_fabs",true) ||
                    ts.d_val[t-1]!=fnv1a_hash(ts.d_src+ts.d_off[t-1],ts.d_len[t-1]) ||
                    !take(TK_LPAREN,"(") || !use_param(false) || !take(TK_RPAREN,")")) return false;
            } else return false;
            clobber_pc=4;
        } else {
            if (code_len!=8 || !take(TK_INT,nullptr,true)) return false;
            unsigned len=ts.d_len[t-1], value=0;
            const char* digits=src+at-len;
            if (len>5 || (len>1 && digits[0]=='0')) return false;
            for (unsigned i=0; i<len; ++i) {
                if (digits[i]<'0' || digits[i]>'9') return false;
                value=value*10+unsigned(digits[i]-'0');
            }
            if (value>65535 || !ts.d_val || ts.d_val[t-1]!=value ||
                instruction(code)!=(value ? 0x52800000u | (value<<5) : 0x2a1f03e0u)) return false;
            if (args) clobber_pc=4; // W0 holds the result starting at RET.
        }
        return take(TK_SEMI,";") && take(TK_RBRACE,"}") && take(TK_EOF,nullptr);
    }

    // Size and then write the same DWARF32 records. Use inline strings and
    // CU-relative type references. Every section offset needs ARM64_SECREL
    // (8) and every address needs ARM64_ADDR64 (14), including in COMDATs.
    __device__ void emit(Section* sec, uint8_t* out) const {
        Section& abbrev=sec[first];
        Section& info=sec[first+1];
        Section& line=sec[first+2];
        // DW_AT_location is a section offset for a list, otherwise an expression.
        const uint8_t location_form=clobber_pc ? 0x17 : 0x18;
        const uint8_t forms[]={
            1,0x11,1, 0x25,8, 0x13,5, 3,8, 0x10,0x17, 0x11,1, 0x12,6, 0,0, // CU
            2,0x2e,uint8_t(param_len!=0), 0x11,1, 0x12,6, 0x40,0x18, 3,8, 0x3a,0x0b, 0x3b,0x0f,
            0x27,0x19, 0x49,0x13, 0x3f,0x19, 0,0, // prototyped external subprogram
            3,0x24,0, 3,8, 0x3e,0x0b, 0x0b,0x0b, 0,0, // base type
            4,0x05,0, 2,location_form, 3,8, 0x3a,0x0b, 0x3b,0x0f, 0x49,0x13, 0,0, // parameter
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
        // W0 is DWARF register 0. Both S0 and D0 occupy the low bits
        // of V0 (DWARF register 64, displayed by LLVM as B0).
        const bool fp=type_id!=TID_I32;
        const unsigned reg_size=fp ? 2 : 1;
        auto reg=[&](A64DwarfBytes& bytes) {
            if (fp) { bytes.byte(0x90); bytes.leb(64); } // DW_OP_regx
            else bytes.byte(0x50); // DW_OP_reg0
        };
        d.word(0); d.byte(4); d.byte(0); ref(symbol_base,8); d.byte(8);
        d.byte(1); d.string("gpucc",5); d.byte(0x1d); d.byte(0); // C11
        d.string(path,path_len);
        ref(symbol_base+4,8); // stmt_list
        ref(text_symbol,14); d.word(code_len);
        d.byte(2); ref(text_symbol,14); d.word(code_len);
        d.byte(1); d.byte(0x6f); // DW_OP_reg31, unchanged SP
        d.string(name,name_len); d.byte(1); d.leb(decl_line);
        // Both DW_FORM_ref4 offsets are CU-relative, even after linking.
        unsigned result_type=d.pos, param_type=0;
        d.word(0);
        if (param_len) {
            d.byte(4);
            if (clobber_pc) ref(symbol_base+6,8); // DW_FORM_sec_offset into .debug_loc
            else { d.byte(reg_size); reg(d); } // DW_FORM_exprloc
            d.string(param,param_len); d.byte(1); d.leb(param_line);
            param_type=d.pos;
            d.word(0);
            d.byte(0); // end subprogram children
        }
        if (out) {
            put(d.out+result_type,d.pos);
            if (param_type) put(d.out+param_type,d.pos);
        }
        d.byte(3);
        if (type_id==TID_F64) d.string("double",6);
        else if (type_id==TID_F32) d.string("float",5);
        else d.string("int",3);
        d.byte(fp ? 4 : 5); // DW_ATE_float or DW_ATE_signed
        d.byte(type_id==TID_F64 ? 8 : 4);
        d.byte(0); d.length(0);
        info.size=d.pos;

        A64DwarfBytes l{out ? out+line.raw : nullptr,0};
        l.word(0); l.byte(4); l.byte(0); l.word(0);
        const uint8_t header[]={1,1,1,251,14,13, 0,1,1,1,1,0,0,0,1,0,0,1, 0};
        for (uint8_t b : header) l.byte(b);
        l.string(path,path_len); l.word(0); // directory, mtime, size, end of file table
        l.length(6);
        l.byte(5); l.leb(op_line ? op_column : column);
        l.byte(10); // DW_LNS_set_prologue_end
        l.byte(0); l.byte(9); l.byte(2); // DW_LNE_set_address
        line.count=1;
        if (out) fixup(out+line.rel,l.pos,text_symbol,14);
        l.word(0); l.word(0);
        l.byte(3); l.sleb((op_line ? op_line : stmt_line)-1); l.byte(1);
        if (op_line) {
            // The sign operation belongs to the expression. RET points
            // back to 'return', possibly on an earlier source line.
            l.byte(2); l.leb(clobber_pc);
            l.byte(5); l.leb(column);
            if (stmt_line==op_line) l.byte(6); // DW_LNS_negate_stmt
            else { l.byte(3); l.sleb(int64_t(stmt_line)-op_line); }
            l.byte(1);
        }
        l.byte(2); l.leb(op_line ? code_len-clobber_pc : code_len);
        l.byte(0); l.byte(1); l.byte(1); // end_sequence
        l.length(0);
        line.size=l.pos;

        if (clobber_pc) {
            // DWARF 4 ranges are relative to the CU low_pc. Only the DIE's
            // section offset is relocated. At RET the live register is the
            // result, so recover the original argument from its entry value.
            Section& loc=sec[first+3];
            A64DwarfBytes v{out ? out+loc.raw : nullptr,0};
            auto offset=[&](unsigned pc) { v.word(pc); v.word(0); };
            offset(0); offset(clobber_pc);
            v.byte(reg_size); v.byte(0); // two-byte expression length
            reg(v);
            offset(clobber_pc); offset(code_len);
            v.byte(reg_size+3); v.byte(0);
            v.byte(0xf3); v.byte(reg_size); reg(v); // DW_OP_GNU_entry_value
            v.byte(0x9f); // DW_OP_stack_value
            offset(0); offset(0); // end of list
            loc.size=v.pos;
        }
    }
};
} // namespace a64_coff
