#pragma once

// Keep the original token indices for the metadata parser. Only the ordinary
// C backend sees the concatenated prefix and gap, sharing one symbol table.
namespace a64_export {

struct Regions {
    unsigned first, gap_first, gap_end;
    unsigned bodies, tokens;
};

namespace headers {

__device__ inline bool spelling(const TokenStreamSoA& ts, unsigned i, const char* s) {
    unsigned off=ts.d_off[i], n=ts.d_len[i];
    return off<=ts.src_size && n<=ts.src_size-off && dev_streq_cstr(ts.d_src+off,n,s);
}

// The declaration parser ignores unknown attributes. Do not let that turn an
// unsupported retention, alias, constructor or linkage request into dead code.
// Check every element of the list, including ones following nested arguments.
__device__ inline bool attribute(const TokenStreamSoA& ts, unsigned i, unsigned end) {
    const auto* k=ts.d_kind;
    if (end-i<6 || k[i+1]!=TK_LPAREN || k[i+2]!=TK_LPAREN) return false;
    i+=3;
    for (;;) {
        if (end-i<3) return false;
        unsigned off=ts.d_off[i], n=ts.d_len[i];
        if (off>ts.src_size || n>ts.src_size-off) return false;
        const char* p=ts.d_src+off;
        if (n>4 && p[0]=='_' && p[1]=='_' && p[n-2]=='_' && p[n-1]=='_') {
            p+=2;
            n-=4;
        }
        auto is=[&](const char* name) { return dev_streq_cstr(p,n,name); };
        bool plain=is("unused") || is("gnu_inline") || is("always_inline") || is("noinline") ||
                   is("noreturn") || is("warn_unused_result") || is("const") || is("pure") ||
                   is("cold") || is("malloc") || is("packed") || is("fallthrough");
        bool args=is("aligned") || is("section") || is("patchable_function_entry") ||
                  is("format") || is("nonnull") || is("alloc_size") || is("assume_aligned") ||
                  is("cleanup") || is("counted_by") || is("error") || is("warning");
        if (!plain && !args) return false;
        ++i;
        if (k[i]==TK_LPAREN) {
            if (!args || k[i+1]==TK_RPAREN) return false;
            unsigned depth=1;
            while (++i<end) {
                if (k[i]==TK_LPAREN) ++depth;
                if (k[i]==TK_RPAREN && !--depth) break;
                if (k[i]==TK_SEMI || k[i]==TK_LBRACE || k[i]==TK_RBRACE ||
                    k[i]==TK_ATTRIBUTE || k[i]==TK_ASM) return false;
            }
            if (i==end) return false;
            ++i;
        } else if (!plain && !is("nonnull") && !is("aligned")) return false;
        if (i==end || k[i]!=TK_COMMA) break;
        ++i;
    }
    return end-i>=2 && k[i]==TK_RPAREN && k[i+1]==TK_RPAREN;
}

// Require whole external declarations on *each* side of the splice. Use the
// structural index to skip complete aggregates and dead function bodies. The
// backend checks declarators, storage, references and actual section contents.
__device__ inline bool declarations(const TokenStreamSoA& ts, unsigned& i, unsigned end,
                                    bool prefix, unsigned& bodies) {
    const auto* k=ts.d_kind;
    while (i<end) {
        if (prefix && k[i]==TK_ASM) return true;
        if (!prefix && end-i>=5 && k[i]==TK_STATIC_ASSERT && k[i+1]==TK_LPAREN &&
            k[i+2]==TK_SIZEOF && k[i+3]==TK_LPAREN && k[i+4]==TK_STR) return true;
        if (k[i]==TK_SEMI) { ++i; continue; }
        // A global register variable binds SP without defining an object.
        if (k[i]==TK_REGISTER) {
            if (end-i<9 || k[i+1]!=TK_UNSIGNED || k[i+2]!=TK_LONG || k[i+3]!=TK_IDENT ||
                k[i+4]!=TK_ASM || k[i+5]!=TK_LPAREN || k[i+6]!=TK_STR ||
                !spelling(ts,i+6,"\"sp\"") || k[i+7]!=TK_RPAREN || k[i+8]!=TK_SEMI) return false;
            i+=9;
            continue;
        }
        unsigned start=i;
        bool local=false, ext=false, type=false, cnst=false, function=false;
        bool assertion=k[i]==TK_STATIC_ASSERT;
        unsigned tag_end=0;
        // One bit per nested delimiter, with a leading sentinel.
        uint64_t stack=1;
        for (;; ++i) {
            if (i==end || k[i]==TK_ASM || k[i]==TK_EOF) return false;
            unsigned t=k[i];
            if (t==TK_LPAREN || t==TK_LBRACK) {
                if (stack>>63) return false;
                if (stack==1 && t==TK_LPAREN && i>start && k[i-1]==TK_IDENT) function=true;
                stack=stack*2+(t==TK_LBRACK);
                continue;
            }
            if (t==TK_RPAREN || t==TK_RBRACK) {
                if (stack==1 || (stack&1)!=(t==TK_RBRACK)) return false;
                stack>>=1;
                continue;
            }
            if (t==TK_LBRACE) {
                unsigned close=ts.d_match[i];
                if (close<=i || close>=end || k[close]!=TK_RBRACE || ts.d_match[close]!=i) return false;
                if (stack==1 && function) {
                    if (!local || ext || type || assertion || k[i-1]!=TK_RPAREN) return false;
                    ++bodies;
                    i=close+1;
                    break;
                }
                if (stack==1 && !tag_end) return false;
                // Only an unused function body can contain inline assembly.
                for (unsigned j=i+1; j<close; ++j)
                    if (k[j]==TK_ASM) return false;
                i=close;
                if (stack==1) tag_end=i+1;
                continue;
            }
            if (t==TK_RBRACE || (t==TK_SEMI && stack!=1)) return false;
            if (stack!=1) continue;
            if (t==TK_SEMI) {
                if (!type && !ext && !function && !assertion && tag_end!=i) return false;
                ++i;
                break;
            }
            if (t==TK_STATIC) local=true;
            if (t==TK_EXTERN) ext=true;
            if (t==TK_TYPEDEF) type=true;
            if (t==TK_CONST) cnst=true;
            if (t==TK_STRUCT || t==TK_UNION || t==TK_ENUM)
                tag_end=i+1+(i+1<end && k[i+1]==TK_IDENT);
            if (t==TK_ATTRIBUTE && tag_end==i) {
                // An alignment or packing attribute may follow a tag definition.
                unsigned j=i+1, depth=0;
                for (; j<end; ++j) {
                    if (k[j]==TK_LPAREN) ++depth;
                    else if (k[j]==TK_RPAREN && depth && !--depth) { tag_end=j+1; break; }
                }
            }
            if (t==TK_COMMA && !type && !ext) return false;
            if (t==TK_ASSIGN) {
                // Only scalar header constants are candidates for pruning.
                if (!local || ext || type || !cnst || function || end-i<3 ||
                    (k[i+1]!=TK_IDENT && k[i+1]!=TK_INT) || k[i+2]!=TK_SEMI) return false;
                i+=3;
                break;
            }
        }
    }
    return !prefix;
}

// Locate the contiguous asm run. Its full grammar, including complete pairs
// and every token from the first metadata assertion to EOF, belongs to parse().
__device__ inline bool locate(const TokenStreamSoA& ts, const TuDesc& tu, Regions& r) {
    r={};
    if (tu.error_code || tu.tu_id || tu.tok_start || !tu.tok_count ||
        tu.tok_count!=ts.total_tokens) return false;
    unsigned end=ts.total_tokens-1, i=0;
    const auto* k=ts.d_kind;
    if (k[end]!=TK_EOF || ts.d_depth[end] ||
        !declarations(ts,i,end,true,r.bodies)) return false;
    r.first=i;
    do {
        if (end-i<5 || k[i+1]!=TK_LPAREN || k[i+2]!=TK_STR) return false;
        i+=3;
        while (i<end && k[i]==TK_STR) ++i;
        if (end-i<2 || k[i]!=TK_RPAREN || k[i+1]!=TK_SEMI) return false;
        i+=2;
    } while (i<end && k[i]==TK_ASM);
    unsigned gap=i;
    if (!declarations(ts,i,end,false,r.bodies)) return false;
    if (i!=gap) {
        if (i==end) return false; // no metadata assertion to anchor the gap
        r.gap_first=gap;
        r.gap_end=i;
    }
    r.tokens=r.first+(i-gap)+1;
    return true;
}

__device__ inline bool copy_token(const TokenStreamSoA& src, TokenStreamSoA dst,
                                  const Regions& r, unsigned j) {
    bool eof=j==r.tokens-1;
    unsigned i=eof ? src.total_tokens-1 : j<r.first ? j : r.gap_first+(j-r.first);
    unsigned end=j<r.first ? r.first : r.gap_end;
    unsigned k=src.d_kind[i], match=UINT32_MAX;
    if (!eof) {
        if (src.d_off[i]>src.src_size || src.d_len[i]>src.src_size-src.d_off[i] ||
            k==TK_EOF || k==TK_HASH || k==TK_HASHHASH || src.d_depth[i]<0 ||
            (k==TK_LBRACK && i+1<end && src.d_kind[i+1]==TK_LBRACK) ||
            (k==TK_ATTRIBUTE && !attribute(src,i,end))) return false;
        if (k==TK_LBRACE || k==TK_RBRACE) {
            unsigned m=src.d_match[i];
            if (m>=end || (j>=r.first && m<r.gap_first) || src.d_match[m]!=i ||
                src.d_kind[m]!=(k==TK_LBRACE ? TK_RBRACE : TK_LBRACE)) return false;
            match=m-(i-j);
        }
        if (k==TK_ASM && src.d_depth[i]) {
            unsigned a=i+1;
            while (a<end && (src.d_kind[a]==TK_VOLATILE || src.d_kind[a]==TK_INLINE ||
                             src.d_kind[a]==TK_GOTO)) ++a;
            if (end-a<2 || src.d_kind[a]!=TK_LPAREN || src.d_kind[a+1]!=TK_STR) return false;
        }
    }
    dst.d_kind[j]=k;
    dst.d_off[j]=src.d_off[i];
    dst.d_len[j]=src.d_len[i];
    dst.d_flags[j]=src.d_flags[i];
    dst.d_val[j]=(k==TK_IDENT || k==TK_INT || k==TK_CHAR || k==TK_FLOAT) ? src.d_val[i] : 0;
    dst.d_depth[j]=src.d_depth[i];
    dst.d_match[j]=match;
    return true;
}

// Check the actual post-pruning records. Empty .text alone would miss aliases,
// tentative definitions, data-only output and assembler-created symbols.
__device__ inline bool empty(const TuEnv& e, const FuncJob* jobs, unsigned count) {
    if (a64_decl_overflow(e) || e.invalid_top_asm || e.has_real_asm || e.num_top_asms ||
        e.asm_text_used || e.num_custom_secs || e.num_cdata_items || e.num_data_relocs ||
        e.data_size || e.bss_size || e.rodata_size || e.num_compound_literals) return false;
    for (unsigned i=0; i<count; ++i) {
        const FuncJob& job=jobs[i];
        if (!(job.func_flags&16u) || job.error_code || job.code_len || job.reloc_count ||
            job.bug_head || job.jump_head) return false;
    }
    for (unsigned i=0; i<e.num_syms; ++i) {
        const SymRec& s=e.syms[i];
        if (s.kind!=SYM_VAR && s.kind!=SYM_FUNC) continue;
        if (s.is_alias || s.is_defined || s.is_weak || s.used_object ||
            (s.asm_name_len && s.section!=SEC_REGVAR) ||
            (s.linkage!=LINK_LOCAL && s.is_referenced)) return false;
    }
    return true;
}

} // namespace headers
} // namespace a64_export
