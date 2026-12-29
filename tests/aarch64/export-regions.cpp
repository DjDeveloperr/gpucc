// Standalone CPU tests of the device guards. No CUDA runtime or ELF writer.
// c++ -std=c++17 -Isrc tests/aarch64/export-regions.cpp -o /tmp/export-regions
#include <cassert>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>
#define __device__

enum { TK_EOF, TK_IDENT, TK_INT, TK_CHAR, TK_FLOAT, TK_STR, TK_ASM, TK_ATTRIBUTE, TK_TYPEDEF, TK_STATIC,
       TK_STATIC_ASSERT, TK_SIZEOF, TK_CONST, TK_EXTERN, TK_REGISTER, TK_UNSIGNED, TK_LONG,
       TK_VOLATILE, TK_GOTO, TK_INLINE, TK_ENUM, TK_UNION, TK_STRUCT, TK_SEMI, TK_ASSIGN,
       TK_COMMA, TK_LBRACE, TK_RBRACE, TK_LBRACK, TK_RBRACK, TK_LPAREN, TK_RPAREN,
       TK_HASH, TK_HASHHASH, TK_OTHER };
enum { SYM_VAR, SYM_FUNC, SYM_TYPEDEF, LINK_LOCAL, SEC_REGVAR };
struct TuDesc { unsigned tok_count, error_code, tu_id, tok_start; };
struct TokenStreamSoA {
    const char* d_src;
    unsigned src_size, total_tokens;
    uint8_t* d_kind;
    unsigned *d_off, *d_len, *d_match;
    int* d_depth;
    uint16_t* d_flags;
    uint64_t* d_val;
};
struct SymRec {
    unsigned kind, linkage, section, is_alias, is_defined, is_weak, used_object,
             asm_name_len, is_referenced;
};
struct TuEnv {
    SymRec* syms;
    unsigned num_syms, overflow, invalid_top_asm, has_real_asm, num_top_asms,
             asm_text_used, num_custom_secs, num_cdata_items, num_data_relocs,
             data_size, bss_size, rodata_size, num_compound_literals;
};
struct FuncJob { unsigned func_flags, code_len, reloc_count, bug_head, jump_head, error_code; };
bool a64_decl_overflow(const TuEnv& e) { return e.overflow; }
bool dev_streq_cstr(const char* p,unsigned n,const char* s) {
    return std::string_view(p,n)==s;
}
#include "gpu_a64_export_regions.cuh"
using namespace a64_export;

struct Stream {
    std::string source;
    std::vector<uint8_t> kinds;
    std::vector<unsigned> offsets, lengths, matches;
    std::vector<int> depths;
    std::vector<uint16_t> flags;
    std::vector<uint64_t> values;

    explicit Stream(unsigned n) {
        kinds.resize(n); offsets.resize(n); lengths.resize(n); matches.resize(n);
        depths.resize(n); flags.resize(n); values.resize(n);
    }
    explicit Stream(std::string s) : source(std::move(s)) {
        static const struct { const char* text; int token; } words[]={
            {"asm",TK_ASM},{"__asm__",TK_ASM},{"__attribute__",TK_ATTRIBUTE},
            {"typedef",TK_TYPEDEF},{"static",TK_STATIC},{"_Static_assert",TK_STATIC_ASSERT},
            {"sizeof",TK_SIZEOF},{"const",TK_CONST},{"extern",TK_EXTERN},{"register",TK_REGISTER},
            {"unsigned",TK_UNSIGNED},{"long",TK_LONG},{"volatile",TK_VOLATILE},
            {"__volatile__",TK_VOLATILE},{"goto",TK_GOTO},{"inline",TK_INLINE},
            {"enum",TK_ENUM},{"union",TK_UNION},{"struct",TK_STRUCT},
            {";",TK_SEMI},{"=",TK_ASSIGN},{",",TK_COMMA},{"{",TK_LBRACE},{"}",TK_RBRACE},
            {"[",TK_LBRACK},{"]",TK_RBRACK},{"(",TK_LPAREN},{")",TK_RPAREN},{"#",TK_HASH},
            {"int",TK_OTHER},{"void",TK_OTHER},{"char",TK_OTHER}
        };
        std::vector<unsigned> stack;
        for (unsigned p=0;;) {
            unsigned start=p;
            unsigned char c=source[p++];
            if (std::isspace(c)) continue;
            int k=c ? TK_OTHER : TK_EOF;
            if (std::isalnum(c) || c=='_') {
                k=std::isdigit(c) ? TK_INT : TK_IDENT;
                while (std::isalnum((unsigned char)source[p]) || source[p]=='_') ++p;
            } else if (c=='"' || c=='\'') {
                k=TK_STR;
                while (p<source.size() && source[p]!=c) { if (source[p]=='\\') ++p; ++p; }
                assert(p<source.size());
                ++p;
            }
            for (auto word:words) if (std::string_view(source.data()+start,p-start)==word.text) {
                k=word.token;
                break;
            }
            unsigned at=kinds.size();
            kinds.push_back(k); offsets.push_back(start); lengths.push_back(p-start);
            matches.push_back(UINT32_MAX); depths.push_back(stack.size());
            if (k==TK_LBRACE) stack.push_back(at);
            if (k==TK_RBRACE && !stack.empty()) {
                matches[at]=stack.back(); matches[stack.back()]=at; stack.pop_back();
            }
            if (!c) break;
        }
        flags.resize(kinds.size()); values.resize(kinds.size());
    }
    TokenStreamSoA view() {
        return {source.data(),unsigned(source.size()),unsigned(kinds.size()),kinds.data(),
                offsets.data(),lengths.data(),matches.data(),depths.data(),flags.data(),values.data()};
    }
};

static bool check(const std::string& s, Regions& r) {
    Stream input(s);
    auto src=input.view();
    if (!headers::locate(src,{src.total_tokens,0,0,0},r)) return false;
    Stream output(r.tokens);
    for (unsigned j=0; j<r.tokens; ++j)
        if (!headers::copy_token(src,output.view(),r,j)) return false;
    assert(output.kinds.back()==TK_EOF);
    for (unsigned j=0; j<r.tokens; ++j) {
        unsigned m=output.matches[j];
        if (m!=UINT32_MAX) assert(m<r.tokens && output.matches[m]==j);
    }
    return true;
}

int main() {
    // The metadata parser independently validates these two placeholders.
    const std::string exports=R"(asm("first" "part"); asm("second");)";
    const std::string info=R"(_Static_assert(sizeof("tag"),"check");)";
    const std::string prefix="typedef unsigned word; struct A { word x; };";
    const std::string gap=R"(
        register unsigned long stack asm("sp");
        extern struct A *p;
        extern int __attribute__((__aligned__((1 << (4))), __section__(".cold"))) y;
        _Static_assert(sizeof(word), "nonempty");
        static __attribute__((unused)) const word mask = 5;
        static inline __attribute__((__always_inline__)) word read(void) {
            if (p) { asm volatile("nop"); } return p->x;
        }
    )";
    Regions r{};
    assert(check(exports+info,r) && !r.first && !r.gap_first && !r.gap_end && r.tokens==1);
    assert(check(prefix+exports+gap+info,r));
    assert(r.first==Stream(prefix).kinds.size()-1 && r.bodies==1);
    assert(r.gap_first==Stream(prefix+exports).kinds.size()-1);
    assert(r.gap_end==Stream(prefix+exports+gap).kinds.size()-1);
    assert(r.tokens==Stream(prefix+gap).kinds.size());
    assert(check(prefix+exports,r) && !r.gap_end);
    assert(!check(prefix+exports+gap,r));
    assert(!check("asm(1);"+info,r));
    assert(!check("extern int broken("+exports+");"+info,r));
    for (std::string bad : {
            "struct A { asm(\"nop\"); };", "extern int f(void) __attribute__((aligned(4),retain));",
            "int live;", "extern int init = 1;", "static int global;", "struct A {} instance;",
            "int live(void) { return 0; }", "int prototype(void), global;",
            "extern int var asm(\"label\");", "register unsigned long x asm(\"x1\");",
            "static int f(void) __attribute__((constructor)) {}", "static inline int f(void) {",
            "extern int f(void) __attribute__((unknown));", "extern int f(void) [[gnu::used]];",
            "static __attribute__((unused,used)) const int keep = 3;",
            "static inline void f(void) { static int x __attribute__((__used__)); }",
            "static inline void f(void) { asm(3); }", "extern int x ", "extern int x[4);"
        }) {
        assert(!check(bad+exports+info,r));
        assert(!check(exports+bad+info,r));
    }
    assert(!check(exports+prefix+"asm(\"nop\");"+info,r));
    SymRec symbols[2]{};
    symbols[0].kind=SYM_TYPEDEF; symbols[0].is_defined=1;
    symbols[1].kind=SYM_FUNC;
    TuEnv e{};
    e.syms=symbols; e.num_syms=2;
    FuncJob job{16,0,0,0,0,0};
    assert(headers::empty(e,&job,1));
    for (unsigned* field : {&e.overflow,&e.invalid_top_asm,&e.num_top_asms,&e.num_custom_secs,
            &e.num_cdata_items,&e.num_data_relocs,&e.data_size,&e.bss_size,&e.rodata_size,
            &job.code_len,&job.error_code,&job.reloc_count,&symbols[1].is_defined,&symbols[1].is_alias,
            &symbols[1].is_referenced,&symbols[1].is_weak}) {
        *field=1;
        assert(!headers::empty(e,&job,1));
        *field=0;
    }
    job.func_flags=0;
    assert(!headers::empty(e,&job,1));
}
