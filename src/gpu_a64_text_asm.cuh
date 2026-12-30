#pragma once
#include "gpu_a64_logical.cuh"
#include "gpu_elf_format.cuh"
#include "gpu_a64_system.cuh"

// Bounded AArch64 text and Linux function export assembler. All scratch storage
// lives in the zeroed device allocation, including the two-pass fixup table.
namespace a64_text_asm {
constexpr unsigned max_words=4096, max_symbols=640, max_fixups=512, max_macros=128;
constexpr unsigned max_exports=64, max_alternatives=160, max_exceptions=128;
constexpr unsigned max_literals=64, max_literal_loads=128;
constexpr unsigned capacity=256*1024;
constexpr unsigned max_section_symbols=2560, max_section_fixups=1536;
constexpr unsigned max_section_alternatives=384;
constexpr unsigned max_params=24, max_depth=8, max_expanded_statements=16384;

struct Token {
    const char* s;
    unsigned n;
    __device__ bool is(const char* v) const { return dev_streq_cstr(s,n,v); }
    __device__ bool local() const { return n>=2 && s[0]=='.' && s[1]=='L'; }
    __device__ bool numeric() const { return n && is_digit_ch(s[0]); }
};

struct Cursor {
    const char *p, *end;
    __device__ void spaces() {
        while (p<end && (*p==' ' || *p=='\t' || *p=='\r')) ++p;
    }
    __device__ bool done() { spaces(); return p==end; }
    __device__ bool take(char ch) {
        spaces();
        if (p==end || *p!=ch) return false;
        ++p;
        return true;
    }
    __device__ Token token() {
        spaces();
        const char* start=p;
        while (p<end && (is_ident_cont_ch(*p) || *p=='.')) ++p;
        return {start,unsigned(p-start)};
    }
    __device__ bool word(const char* v) {
        const char* save=p;
        if (token().is(v)) return true;
        p=save;
        return false;
    }
    __device__ bool literal(const char* v) {
        spaces();
        while (*v) if (p==end || *p++!=*v++) return false;
        return true;
    }
    __device__ Cursor next(unsigned& line) {
        const char* start=p;
        while (p<end && *p!='\n' && *p!=';') ++p;
        Cursor stmt{start,p};
        if (p<end && *p++=='\n') ++line;
        return stmt;
    }
    template<class T>
    __device__ bool integer(T& v) {
        spaces();
        if (p==end || !is_digit_ch(*p)) return false;
        unsigned base=10;
        if (*p=='0' && p+1<end) {
            if (is_digit_ch(p[1])) return false;
            if (p[1]=='x' || p[1]=='X') { p+=2; base=16; }
            else if (p[1]=='b' || p[1]=='B') { p+=2; base=2; }
        }
        const char* start=p;
        v=0;
        while (p<end && is_xdigit_ch(*p)) {
            unsigned d=is_digit_ch(*p) ? *p-'0' : (*p|32)-'a'+10;
            if (d>=base || v>(~T(0)-d)/base) return false;
            v=v*base+d;
            ++p;
        }
        return start!=p;
    }
};

struct Reg {
    unsigned id, bits;
    bool sp;
    __device__ bool zero() const { return id==31 && !sp; }
    __device__ uint64_t mask() const { return ~uint64_t(0)>>(64-bits); }
    __device__ unsigned sf() const { return bits==64 ? 0x80000000u : 0; }
};

struct Symbol {
    char name[128];
    unsigned value, size, index;
    unsigned alias_of, section;
    uint64_t absolute;
    bool global, declared, defined, function, constant, sized, weak, export_label;
    bool named_label, alias, secondary, rodata, metadata, object;
    uint16_t previous;
};
struct Export {
    unsigned label, target, offset, size;
    char data[128]; // License and namespace, including their terminators and padding.
};
// Both instruction alternatives and exception records begin with two
// PREL32 references to text. KVM omits the trailing typed data word.
struct RelativePair {
    unsigned start[2], data;
};
struct Fixup {
    unsigned pc, target, width, line, relocation;
    int addend;
    bool secondary;
    unsigned section;
};
struct Macro { Token name; Cursor params, body; };
// A callee may borrow its arguments from the caller's expanded statement.
// Keep each statement alive until all calls from it have returned.
struct Conditional {
    unsigned nesting, inactive, seen_else, matched;
};
struct Expansion : Conditional {
    Cursor body;
    Token names[max_params], values[max_params];
    unsigned count, required, variadic;
    // One bit per nested .ifb/.ifnb. A parent's inactive bit stays set
    // across both arms of each of its nested conditions.
    unsigned invocation;
    Cursor repeat_args;
    const char* repeat_start;
    unsigned iterations, remaining;
    // A condition can substitute the same CPP-padded expression twice.
    // Keep each expanded statement bounded in its own device-plan frame.
    char expanded[4096];

    __device__ unsigned find(Token name) const {
        for (unsigned i=0; i<count; ++i)
            if (dev_streq(name.s,name.n,names[i].s,names[i].n)) return i;
        return count;
    }
    // Both spaces and commas separate arguments. Keep parenthesized
    // expressions intact for the instruction parser.
    __device__ static bool argument(Cursor& args, Token& value) {
        if (args.done() || *args.p==',') {
            value={};
            return true;
        }
        if (args.take('"')) {
            const char* start=args.p;
            while (args.p<args.end && *args.p!='"') ++args.p;
            if (args.p==args.end) return false;
            value={start,unsigned(args.p-start)};
            ++args.p;
            return args.p==args.end || *args.p==',' || *args.p==' ' || *args.p=='\t' || *args.p=='\r';
        }
        const char* start=args.p;
        // CPP pads substituted tokens. Keep the immediate introducer with
        // its operand even when expansion inserts blanks after '#'.
        if (*start=='#') {
            ++args.p;
            if (args.done() || *args.p==',') return false;
        }
        const char* operand=args.p;
        unsigned depth=0;
        while (args.p<args.end) {
            char c=*args.p;
            if (!depth && c==',') break;
            if (!depth && (c==' ' || c=='\t' || c=='\r')) {
                Cursor probe=args;
                if (*operand!='(' || (args.p[-1]!='|' && !probe.take('|')) || probe.done()) break;
                args=probe;
                continue;
            }
            if (c=='(') ++depth;
            if (c==')') {
                if (!depth) return false;
                --depth;
            }
            ++args.p;
        }
        // Parenthesized differences are often scaled by a divisor,
        // with whitespace on either side of the division operator.
        if (*operand=='(' && !depth) {
            Cursor probe=args;
            if (probe.take('/')) {
                unsigned divisor;
                if (!probe.integer(divisor) || !divisor) return false;
                args=probe;
            }
        } else if (!depth) {
            // A whitespace-delimited +/- integer belongs to the symbol
            // preceding it, including when the operator touches the symbol.
            Cursor probe=args;
            unsigned offset;
            if ((args.p[-1]=='+' || args.p[-1]=='-' || probe.take('+') || probe.take('-')) &&
                probe.integer(offset)) {
                if (probe.p<probe.end && *probe.p!=',' && *probe.p!=' ' &&
                    *probe.p!='\t' && *probe.p!='\r') return false;
                args=probe;
            }
        }
        value={start,unsigned(args.p-start)};
        return !depth;
    }
    __device__ bool parameters(Cursor params) {
        count=required=0;
        variadic=max_params;
        if (params.take(',') && params.done()) return false;
        while (!params.done()) {
            Token name=params.token();
            if (!name.n || name.numeric() || count==max_params || find(name)!=count) return false;
            for (unsigned i=0; i<name.n; ++i) if (!is_ident_cont_ch(name.s[i])) return false;
            names[count]=name;
            values[count]={};
            if (params.take(':')) {
                if (params.word("vararg")) {
                    if (!params.done()) return false;
                    variadic=count;
                } else if (params.word("req")) required|=1u<<count;
                else return false;
            } else if (params.take('=') && !argument(params,values[count])) return false;
            ++count;
            if (params.take(',') && params.done()) return false;
        }
        return true;
    }
    __device__ bool bind(const Macro& macro, Cursor args, unsigned serial) {
        body=macro.body;
        invocation=serial;
        repeat_args={};
        nesting=inactive=seen_else=matched=remaining=0;
        if (!parameters(macro.params)) return false;
        unsigned next=0, assigned=0;
        bool named=false;
        if (args.done()) return !required;
        for (;;) {
            Cursor key=args;
            Token name=key.token();
            unsigned i;
            if (name.n && key.take('=')) {
                named=true;
                i=find(name);
                args=key;
            } else {
                if (named) return false;
                i=next++;
            }
            if (i>=count || (assigned&(1u<<i))) return false;
            assigned|=1u<<i;
            if (i==variadic) {
                // Capture the entire tail. An .irp inside the macro needs
                // its original argument separators when it expands.
                args.spaces();
                values[i]={args.p,unsigned(args.end-args.p)};
                break;
            }
            Token value;
            if (!argument(args,value)) return false;
            // An omitted argument selects its default. A quoted empty
            // string supplies a value even though its length is zero.
            if (value.s) {
                values[i]=value;
                required&=~(1u<<i);
            }
            if (args.done()) break;
            args.take(',');
        }
        return !required;
    }
    __device__ bool next_iteration() {
        if (++iterations>64 || (!repeat_args.take(',') && iterations==1)) return false;
        values[count-1]=repeat_args.token();
        body.p=repeat_start;
        return values[count-1].n!=0;
    }
    // The child borrows the parent's expanded .irp header. Keep its body
    // in the original source and reuse the surrounding macro bindings.
    __device__ bool repeat(Expansion& parent, Cursor header, unsigned times=0) {
        count=parent.count;
        repeat_args={};
        remaining=0;
        if (times) {
            if (times>64) return false;
            remaining=times-1;
        } else {
            Token name=header.token();
            if (!name.n || name.numeric() || *name.s=='.' || count==max_params ||
                parent.find(name)!=count) return false;
            names[count++]=name;
            repeat_args=header;
        }
        for (unsigned i=0; i<parent.count; ++i) {
            names[i]=parent.names[i];
            values[i]=parent.values[i];
        }
        invocation=parent.invocation;
        nesting=inactive=seen_else=matched=iterations=0;
        body.p=repeat_start=parent.body.p;
        unsigned ignored=0;
        while (parent.body.p<parent.body.end) {
            body.end=parent.body.p;
            Cursor item=parent.body.next(ignored);
            if (item.word(".endr")) return item.done() && (times || next_iteration());
            if (item.word(".irp") || item.word(".rept")) return false;
        }
        return false;
    }
    __device__ bool substitute(Cursor stmt, Cursor& out) {
        // Literal statements already reside in the immutable macro body.
        // They outlive every nested call and need no expansion buffer.
        const char* scan=stmt.p;
        while (scan<stmt.end && *scan!='\\') ++scan;
        if (scan==stmt.end) {
            out=stmt;
            return size_t(stmt.end-stmt.p)<=sizeof(expanded);
        }
        unsigned n=0;
        bool quoted=false;
        while (stmt.p<stmt.end) {
            if (*stmt.p=='"') quoted=!quoted;
            if (*stmt.p!='\\' || (quoted && stmt.p+1<stmt.end &&
                (stmt.p[1]=='0' || stmt.p[1]=='x'))) {
                if (n==sizeof(expanded)) return false;
                expanded[n++]=*stmt.p++;
                continue;
            }
            ++stmt.p;
            if (stmt.p<stmt.end && *stmt.p=='@') {
                ++stmt.p;
                unsigned v=invocation, begin=n;
                do {
                    if (n==sizeof(expanded)) return false;
                    expanded[n++]=char('0'+v%10);
                    v/=10;
                } while (v);
                for (unsigned i=begin,j=n-1; i<j; ++i,--j) {
                    char tmp=expanded[i];
                    expanded[i]=expanded[j];
                    expanded[j]=tmp;
                }
                continue;
            }
            if (stmt.end-stmt.p>=2 && stmt.p[0]=='(' && stmt.p[1]==')') {
                stmt.p+=2;
                continue;
            }
            const char* start=stmt.p;
            while (stmt.p<stmt.end && is_ident_cont_ch(*stmt.p)) ++stmt.p;
            unsigned i=find({start,unsigned(stmt.p-start)});
            if (i==count || values[i].n>sizeof(expanded)-n) return false;
            for (unsigned j=0; j<values[i].n; ++j) expanded[n++]=values[i].s[j];
        }
        out={expanded,expanded+n};
        return true;
    }
};

// A bounded operator stack keeps nested assembly constants off the
// device call stack. GAS gives shifts the same precedence as multiply,
// and groups the bitwise operators above addition.
struct Expression {
    static constexpr unsigned limit=64;
    uint64_t lhs[limit];
    char op[limit];
    unsigned depth;

    __device__ static unsigned priority(char c) {
        if (c=='~' || c=='_' || c=='N') return 7;
        if (c=='*' || c=='/' || c=='%' || c=='<' || c=='>') return 6;
        if (c=='&' || c=='|' || c=='^') return 5;
        if (c=='+' || c=='-') return 4;
        if (c=='=' || c=='!' || c=='L' || c=='G') return 3;
        if (c=='A') return 2;
        if (c=='O') return 1;
        return 0;
    }
    __device__ bool push(char c, uint64_t v) {
        if (depth==limit) return false;
        lhs[depth]=v;
        op[depth++]=c;
        return true;
    }
    __device__ bool reduce(uint64_t& v) {
        char c=op[--depth];
        uint64_t l=lhs[depth];
        switch (c) {
            case '_': v=0-v; break;
            case '~': v=~v; break;
            case 'N': v=!v; break;
            case '*': v=l*v; break;
            case '/': case '%':
                if (!v || (l==(uint64_t(1)<<63) && v==~uint64_t(0))) return false;
                v=c=='/' ? int64_t(l)/int64_t(v) : int64_t(l)%int64_t(v);
                break;
            case '<': if (v>=64) return false; v=l<<v; break;
            case '>': if (v>=64) return false; v=l>>v; break;
            case '&': v=l&v; break;
            case '|': v=l|v; break;
            case '^': v=l^v; break;
            case '+': v=l+v; break;
            case '-': v=l-v; break;
            case 'L': v=0-uint64_t(int64_t(l)<int64_t(v)); break;
            case 'G': v=0-uint64_t(int64_t(l)>int64_t(v)); break;
            case '=': v=0-uint64_t(l==v); break;
            case '!': v=0-uint64_t(l!=v); break;
            case 'A': v=l && v; break;
            case 'O': v=l || v; break;
            default: return false;
        }
        return true;
    }
};

#include "gpu_a64_asm_sections.cuh"

struct Plan {
    Sections sections;
    Expression expression;
    unsigned code[max_words], count, alignment, nsym, nfix, nrel, nmacro, nalias, line;
    // One-based indices let the zeroed device allocation supply empty chains.
    static constexpr unsigned buckets=2048;
    static_assert(max_section_symbols<=UINT16_MAX);
    uint16_t heads[buckets];
    Symbol symbols[max_section_symbols];
    Fixup fix[max_section_fixups];
    struct Literal { char name[128]; unsigned n; } literals[max_literals];
    struct LiteralLoad { unsigned pc, slot; } literal_loads[max_literal_loads];
    unsigned nliterals, nloads, pool_offset;
    Export exports[max_exports];
    unsigned nexport, export_size;
    Macro macros[max_macros];
    static constexpr unsigned macro_buckets=256;
    static_assert(max_macros<=UINT8_MAX);
    uint8_t macro_heads[macro_buckets], macro_previous[max_macros];
    struct Alias { char name[64]; Reg reg; char vector_class; } aliases[96];
    Expansion frames[max_depth];
    bool crc, mops, memtag, crypto, sha2, sha3, lse;
    // The main stream may be .text or a pushed section. A nested push
    // has its own instruction offsets. Popping a named main stream can
    // also resume the initially empty .text section.
    enum Stream { Main, Nested, Resumed };
    struct Fragment {
        unsigned words[max_words], count, alignment, first;
    } nested, resumed;
    unsigned stream, saved_count, saved_alignment, nested_flags, nested_rels;
    unsigned nested_pool, nested_end;
    bool nested_referenced;
    char nested_name[133];
    __device__ unsigned* buffer(unsigned which) {
        if (sections.count) return sections.buffer(which);
        return which==Nested ? nested.words : which==Resumed ? resumed.words : code;
    }
    __device__ void enter(unsigned which, Fragment& part) {
        saved_count=count;
        saved_alignment=alignment;
        count=part.count;
        alignment=part.alignment;
        stream=which;
    }
    __device__ void leave(Fragment& part) {
        part.count=count;
        part.alignment=alignment;
        count=saved_count;
        alignment=saved_alignment;
        stream=Main;
    }
    char rela_name[133];
    unsigned section_flags;
    bool pushed, popped;
    // A standalone allocatable data section reuses the code buffer.
    bool data_prefix, note;
    unsigned data_bytes, ndiff;
    struct Difference { unsigned offset, left, right; } differences[128];
    __device__ bool data_only() const { return data_prefix || note; }
    unsigned invocations;
    RelativePair alternatives[max_section_alternatives], exceptions[max_exceptions];
    unsigned alt_end[max_section_alternatives][2];
    unsigned nalt, nexcept, alt_field, except_field, nsecondary;
    unsigned alt_first, except_first;
    bool secondary, kvm_exceptions, bug_table;
    uint8_t rodata[16384];
    unsigned rosize, roalign, rofirst, ro_start, ro_mark;
    // LLVM inserts a mapping symbol on every code/data transition.
    // Keep insertion order for consecutive transitions with no labels.
    struct Mapping { unsigned mark, offset; bool data; } mappings[64];
    unsigned nmapping;
    __device__ bool map_text(bool data) {
        if (sections.count)
            return secondary ? !data : sections.map(stream,nsym,count*4,data);
        if (stream || secondary) return !data;
        if (nmapping && mappings[nmapping-1].data==data) return true;
        if (nmapping==sizeof(mappings)/sizeof(mappings[0])) return false;
        mappings[nmapping++]={nsym,4*count,data};
        return true;
    }
    bool romapped, roreferenced, roactive, ro_before_text;
    a64_layout::NameTable<max_section_symbols+32> names;

    __device__ bool emit(unsigned op) {
        if (sections.count) {
            if (sections.partial || count+nsecondary>=Sections::words) return false;
            unsigned i=secondary ? Sections::words-1-nsecondary++ : count++;
            buffer(stream)[i]=op;
            return true;
        }
        if (count+(stream ? 0 : nsecondary)>=max_words) return false;
        // Subsection 1 grows from the other end until .text is complete.
        if (secondary) code[max_words-1-nsecondary++]=op;
        else buffer(stream)[count++]=op;
        return true;
    }
    // Numeric labels may repeat. Forward references share the next definition.
    __device__ Symbol* symbol(Token name, bool create, bool backward=false) {
        if (!name.n || name.n>=sizeof(symbols[0].name) ||
            (name.s[0]=='.' && !name.local()) || name.s[0]=='$') return nullptr;
        auto& head=heads[fnv1a_hash(name.s,name.n)%buckets];
        for (unsigned i=head; i; i=symbols[i-1].previous) {
            Symbol& s=symbols[i-1];
            if (!name.is(s.name)) continue;
            // Only the latest numeric occurrence can be pending. A backward
            // reference skips it, while a forward one starts a new occurrence
            // as soon as it encounters the latest definition.
            if (name.numeric() && s.defined!=backward) {
                if (backward) continue;
                break;
            }
            // Export labels reserve their names but are never text operands.
            return s.export_label ? nullptr : &s;
        }
        if (!create || nsym==(sections.count ? max_section_symbols : max_symbols)) return nullptr;
        Symbol& s=symbols[nsym++];
        s.previous=head;
        head=nsym;
        for (unsigned i=0; i<name.n; ++i) s.name[i]=name.s[i];
        return &s;
    }
    // A single terminal literal pool belongs to subsection zero. Reserve
    // symbols at pool emission, so intervening global references keep order.
    __device__ bool pool() {
        if (!nliterals || pool_offset) return true;
        if (secondary || roalign || nexport || nexcept) return false;
        if (alignment<8) alignment=8;
        if ((count&1) && !emit(0)) return false;
        pool_offset=count*4;
        for (unsigned i=0; i<nloads; ++i) {
            auto& load=literal_loads[i];
            buffer(stream)[load.pc]|=(count+2*load.slot-load.pc)<<5;
        }
        for (unsigned i=0; i<nliterals; ++i) {
            auto& item=literals[i];
            auto* s=symbol({item.name,item.n},true);
            if (!s || (s->defined && !s->global) || s->constant || nfix==max_fixups) return false;
            s->global=true;
            fix[nfix++]={count,unsigned(s-symbols),0,line,257,0,false,stream}; // ABS64
            if (!emit(0) || !emit(0)) return false;
        }
        return true;
    }
    __device__ bool close_nested() {
        if (!count || !pool()) return false;
        nested_pool=pool_offset;
        nested_end=nsym;
        pool_offset=nliterals=nloads=0;
        leave(nested);
        return true;
    }
    __device__ bool full_fixups() const {
        return nfix==(sections.count ? max_section_fixups : max_fixups);
    }
    __device__ unsigned location() const {
        return 4*(secondary ? nsecondary : count)+sections.partial;
    }
    __device__ void switch_section(unsigned id) {
        auto& old=sections.items[stream];
        old.size=count;
        old.secondary=nsecondary;
        old.alignment=alignment;
        stream=id;
        count=sections.items[id].size;
        nsecondary=sections.items[id].secondary;
        alignment=sections.items[id].alignment;
    }
    __device__ bool finish_sections();
    __device__ bool resolve() {
        if (sections.count) return finish_sections();
        // LLVM finalizes the active section even without an explicit pop.
        if (stream==Nested && !close_nested()) return false;
        if (stream==Resumed) leave(resumed);
        if (data_only()) {
            if (!popped || !data_bytes || (data_bytes&3)) return false;
            count=data_bytes/4;
            for (unsigned i=0; i<ndiff; ++i) {
                auto& d=differences[i];
                auto& left=symbols[d.left];
                auto& right=symbols[d.right];
                if (!left.defined || !right.defined) return false;
                code[d.offset/4]=left.value-right.value;
            }
        }
        if (bug_table) {
            roalign=1;
            romapped=roreferenced=true;
        }
        if (!pool()) return false;
        if (alt_field || except_field || secondary || (roalign && !rosize)) return false;
        for (unsigned i=0; i<nsecondary/2; ++i) {
            unsigned lo=max_words-nsecondary+i, hi=max_words-1-i;
            unsigned tmp=code[lo];
            code[lo]=code[hi];
            code[hi]=tmp;
        }
        for (unsigned i=0; i<nsecondary; ++i) code[count+i]=code[max_words-nsecondary+i];
        // .set aliases inherit the final size of the defining function.
        for (unsigned i=0; i<nsym; ++i) {
            auto& s=symbols[i];
            if (s.secondary) s.value+=count*4;
            if (s.named_label && !s.defined) return false;
            if (s.weak && !s.alias) return false;
            if (s.alias) s.size=symbols[s.alias_of].size;
        }
        count+=nsecondary;
        for (unsigned i=0; i<nalt+nexcept; ++i) {
            auto& rec=i<nalt ? alternatives[i] : exceptions[i-nalt];
            for (unsigned j=0; j<2; ++j) {
                auto& start=symbols[rec.start[j]];
                if (i<nalt && j==1 && start.global) {
                    if (start.defined) return false;
                    continue;
                }
                bool str=bug_table && i>=nalt && j==1;
                if (start.section || !start.defined || start.global || start.constant ||
                    start.metadata || start.rodata!=str) return false;
                if (i>=nalt) continue;
                auto& end=symbols[alt_end[i][j]];
                if (end.section || !end.defined || start.secondary!=end.secondary ||
                    end.value<start.value || end.value-start.value>255) return false;
                rec.data|=(end.value-start.value)<<(16+8*j);
            }
        }
        for (unsigned i=0; i<nfix; ++i) {
            auto& f=fix[i];
            auto& s=symbols[f.target];
            line=f.line;
            if (s.constant || s.metadata) return false;
            if (f.secondary) f.pc+=count-nsecondary;
            if (s.global || s.rodata || f.section!=s.section) {
                if (!f.relocation || (s.rodata && f.width) || f.section==Resumed) return false;
                if (s.rodata) roreferenced=true;
                else if (!s.global) {
                    if (!s.defined || s.section!=Nested || f.section!=Main || !f.width) return false;
                    nested_referenced=true;
                }
                if (f.section==Nested) ++nested_rels;
                else ++nrel;
            } else {
                if (!f.width) return false;
                int delta=int(s.value/4)+f.addend/4-int(f.pc);
                int limit=1<<(f.width-1);
                if (!s.defined || delta < -limit || delta>=limit) return false;
                buffer(f.section)[f.pc]|=(unsigned(delta)&((1u<<f.width)-1))<<(f.width==26 ? 0 : 5);
            }
        }
        return count!=0;
    }
};

__device__ inline bool builtin_reg(Token t, Reg& r) {
    if (t.is("sp") || t.is("wsp")) { r={31,t.n==2 ? 64u : 32u,true}; return true; }
    if (t.is("lr")) { r={30,64,false}; return true; }
    if (t.n<2 || t.n>3 || (t.s[0]!='x' && t.s[0]!='w')) return false;
    r={31,t.s[0]=='x' ? 64u : 32u,false};
    if (t.is("xzr") || t.is("wzr")) return true;
    Cursor c{t.s+1,t.s+t.n};
    return c.integer(r.id) && c.done() && r.id<31;
}

__device__ inline int condition(Token t) {
    const char* names="eq ne cs cc mi pl vs vc hi ls ge lt gt le al nv";
    if (t.is("hs")) return 2;
    if (t.is("lo")) return 3;
    if (t.n==2)
        for (int i=0; i<16; ++i)
            if (t.s[0]==names[3*i] && t.s[1]==names[3*i+1]) return i;
    return -1;
}

struct Parser : Cursor {
    Plan& a;
    __device__ bool reg(Reg& r, unsigned width=0, bool sp=false) {
        Token t=token();
        bool ok=builtin_reg(t,r);
        for (unsigned i=0; !ok && i<a.nalias; ++i)
            if (!a.aliases[i].vector_class && t.is(a.aliases[i].name)) {
                r=a.aliases[i].reg;
                ok=true;
            }
        return ok && (sp || !r.sp) && (!width || r.bits==width);
    }
    __device__ char vector_class(Token name, unsigned& id) {
        if (name.n>=2 && is_digit_ch(name.s[1]) &&
            (*name.s=='v' || *name.s=='s' || *name.s=='d' || *name.s=='q')) {
            Cursor digits{name.s+1,name.s+name.n};
            if (digits.integer(id) && digits.done() && id<32) return *name.s;
        }
        for (unsigned i=0; i<a.nalias; ++i) {
            auto& alias=a.aliases[i];
            if (alias.vector_class && name.is(alias.name)) {
                id=alias.reg.id;
                return alias.vector_class;
            }
        }
        return 0;
    }
    __device__ bool starts_immediate() {
        spaces();
        return p<end && (is_digit_ch(*p) || *p=='#' || *p=='(' || *p=='.' || *p=='-' || *p=='~' || *p=='!');
    }
    __device__ __noinline__ bool expression(uint64_t& result) {
        auto& stack=a.expression;
        stack.depth=0;
        uint64_t v=0;
        bool operand=true;
        for (;;) {
            spaces();
            if (operand) {
                if (p==end) return false;
                if (take('+')) continue;
                if (*p=='(' || *p=='~' || *p=='-' || *p=='!') {
                    char c=*p++;
                    if (!stack.push(c=='-' ? '_' : c=='!' ? 'N' : c,0)) return false;
                    continue;
                }
                if (*p=='.' || is_ident_start_ch(*p)) {
                    Token name=token();
                    auto* s=a.symbol(name,false);
                    if (!s || (!name.local() && !s->constant)) return false;
                    if (s->constant) v=s->absolute;
                    else {
                        if (!s->defined || s->metadata || s->rodata || !take('-')) return false;
                        auto* first=a.symbol(token(),false);
                        if (!first || !first->defined || first->metadata || first->rodata ||
                            first->constant || first->section!=s->section || first->secondary!=s->secondary) return false;
                        v=uint64_t(s->value)-first->value;
                    }
                } else {
                    // A same-subsection difference is absolute even before
                    // subsection 1 has its final position in the stream.
                    Cursor probe=*this;
                    Token left=probe.token();
                    if (left.n>=2 && left.s[left.n-1]=='b' && probe.take('-') &&
                        !(left.n>2 && left.s[0]=='0' && (left.s[1]=='x' || left.s[1]=='X'))) {
                        auto* last=numeric_reference(left);
                        Token origin=probe.token();
                        auto* first=origin.numeric() ? numeric_reference(origin) : a.symbol(origin,false);
                        if (!last || !first || !last->defined || !first->defined ||
                            last->metadata || last->rodata || first->metadata || first->rodata ||
                            last->section!=first->section || last->secondary!=first->secondary) return false;
                        v=uint64_t(last->value)-first->value;
                        p=probe.p;
                    } else if (!integer(v)) return false;
                }
                operand=false;
                continue;
            }
            if (p==end || *p==',' || *p==']') break;
            char c=*p++;
            if (c==')') {
                while (stack.depth && stack.op[stack.depth-1]!='(')
                    if (!stack.reduce(v)) return false;
                if (!stack.depth) return false;
                --stack.depth;
                continue;
            }
            if (c=='<' || c=='>') {
                if (p<end && *p==c) ++p;
                else c=c=='<' ? 'L' : 'G';
            } else if (c=='=' || c=='!') {
                if (p==end || *p++!='=') return false;
            } else if ((c=='&' || c=='|') && p<end && *p==c) {
                ++p;
                c=c=='&' ? 'A' : 'O';
            } else if (c!='*' && c!='/' && c!='%' && c!='&' && c!='|' && c!='^' && c!='+' && c!='-') return false;
            while (stack.depth && stack.priority(stack.op[stack.depth-1])>=stack.priority(c))
                if (!stack.reduce(v)) return false;
            if (!stack.push(c,v)) return false;
            operand=true;
        }
        if (operand) return false;
        while (stack.depth) if (!stack.reduce(v)) return false;
        result=v;
        return true;
    }
    __device__ bool immediate(unsigned& v, bool optional_hash=false) {
        uint64_t full;
        if ((!take('#') && !optional_hash) || !expression(full) || full>UINT32_MAX) return false;
        v=unsigned(full);
        return true;
    }
    __device__ bool mask_value(uint64_t& v, unsigned width) {
        take('#');
        if (!expression(v)) return false;
        if (width==32) {
            if ((v>>32)!=0 && (v>>32)!=0xffffffffu) return false;
            v=uint32_t(v);
        }
        return true;
    }
    __device__ Symbol* numeric_reference(Token target) {
        if (!target.numeric()) return nullptr;
        char direction=target.s[--target.n];
        if (direction!='b' && direction!='f') return nullptr;
        if (!target.n || (target.n>1 && target.s[0]=='0')) return nullptr;
        for (unsigned i=0; i<target.n; ++i) if (!is_digit_ch(target.s[i])) return nullptr;
        return a.symbol(target,direction=='f',direction=='b');
    }
    __device__ bool branch(unsigned op, unsigned width) {
        Token target=token();
        uint64_t offset=0;
        if (take('+') && (!expression(offset) || offset>0x7fffffff || (offset&3))) return false;
        if (target.is("."))
            return (offset/4)<(1u<<(width-1)) && a.emit(op|(unsigned(offset/4)<<(width==26 ? 0 : 5)));
        auto* s=target.numeric() ? numeric_reference(target) : a.symbol(target,true);
        if (!s || a.full_fixups()) return false;
        if (!target.local() && !target.numeric() && !s->defined) s->global=true;
        // CALL26/JUMP26, CONDBR19, or TSTBR14 for global targets.
        unsigned type=width==26 ? (op>>31 ? 283 : 282) : width==19 ? 280 : 279;
        if ((op&0x3b000000)==0x18000000) type=273; // LD_PREL_LO19
        if ((op&~31u)==0x10000000) type=274; // ADR_PREL_LO21, word-aligned local targets
        a.fix[a.nfix++]={a.secondary ? a.nsecondary : a.count,unsigned(s-a.symbols),
                         width,a.line,type,int(offset),a.secondary,a.stream};
        return a.emit(op);
    }
    // ADRP and low-page operands retain relocations even for globals
    // defined in the current section. A local reference can instead
    // resolve to a read-only section and byte addend in the second pass.
    __device__ bool relocated(unsigned op, unsigned type) {
        Token name=token();
        if (name.numeric() || a.full_fixups()) return false;
        auto* s=a.symbol(name,true);
        if (!s || s->constant || (s->defined && !s->global && !s->rodata)) return false;
        if (!name.local() && !s->rodata) s->global=true;
        int addend=0;
        bool negative=take('-');
        if (negative || take('+')) {
            unsigned magnitude;
            if (!integer(magnitude) || magnitude>0x7fffffff) return false;
            addend=negative ? -int(magnitude) : int(magnitude);
        }
        a.fix[a.nfix++]={a.secondary ? a.nsecondary : a.count,unsigned(s-a.symbols),
                         0,a.line,type,addend,a.secondary,a.stream};
        return a.emit(op);
    }
    __device__ bool memory_offset(int& offset) {
        take('#');
        uint64_t v;
        if (!expression(v) || (v>32760 && 0-v>32760)) return false;
        offset=v>32760 ? -int(0-v) : int(v);
        return true;
    }
    __device__ bool memory_index(unsigned bits, unsigned size, Reg index) {
        unsigned option=3; // Unextended X register.
        bool scaled=false;
        if (take(',')) {
            Token extend=token();
            if (index.bits==32) {
                if (extend.is("uxtw")) option=2;
                else if (extend.is("sxtw")) option=6;
                else return false;
            } else if (extend.is("sxtx")) option=7;
            else if (!extend.is("lsl")) return false;
            spaces();
            if (p<end && *p!=']') {
                take('#');
                unsigned shift;
                if (!integer(shift) || (shift && shift!=size)) return false;
                // For byte accesses an explicit #0 still sets the scale bit.
                scaled=shift==size;
            } else if (option==3) return false;
        } else if (index.bits!=64) return false;
        return take(']') && a.emit(bits|0x00200800|(index.id<<16)|(option<<13)|
                                    (unsigned(scaled)<<12));
    }
    __device__ bool tag_memory(Token op) {
        bool multi=op.is("ldgm") || op.is("stgm");
        bool load=op.is("ldg");
        Reg t,base;
        // STG permits SP as the tag source. LDG and the multiple-tag
        // transfers instead interpret register 31 as XZR.
        if (!reg(t,64,!load && !multi) || (!load && !multi && t.zero()) ||
            !take(',') || !take('[') || !reg(base,64,true) || base.zero()) return false;
        unsigned bits=(base.id<<5)|t.id;
        if (multi)
            return take(']') && a.emit((op.is("ldgm") ? 0xd9e00000 : 0xd9a00000)|bits);
        int offset=0;
        unsigned mode=load ? 0 : 2;
        if (take(',')) {
            if (!memory_offset(offset) || !take(']')) return false;
            if (!load && take('!')) mode=3;
        } else {
            if (!take(']')) return false;
            if (!load && take(',')) {
                if (!memory_offset(offset)) return false;
                mode=1;
            }
        }
        if (offset%16 || offset < -4096 || offset>4080) return false;
        unsigned opc=load || op.is("stzg") ? 1 : op.is("st2g") ? 2 : op.is("stz2g") ? 3 : 0;
        return a.emit(0xd9200000|(opc<<22)|((unsigned(offset/16)&511)<<12)|(mode<<10)|bits);
    }
    __device__ bool memory(Token op) {
        if (a.memtag && (op.is("ldg") || op.is("ldgm") || op.is("stgm") ||
                         op.is("stg") || op.is("stzg") || op.is("st2g") || op.is("stz2g")))
            return tag_memory(op);
        bool load=op.s[0]=='l', non_temporal=op.is("ldnp") || op.is("stnp");
        bool pair_word=op.is("ldpsw");
        bool pair=pair_word || non_temporal || op.is("ldp") || op.is("stp");
        Reg t,u{},base;
        if (!reg(t,pair_word ? 64 : 0) || !take(',')) return false;
        if (op.is("ldr") && take('=')) {
            if (a.sections.count) {
                if (a.nliterals && a.sections.pool!=a.stream) return false;
                a.sections.pool=a.stream;
            }
            Token name=token();
            if (!name.n || name.n>=sizeof(a.literals[0].name) || name.numeric() ||
                *name.s=='.' || (!a.sections.count && a.stream==Plan::Resumed) || t.bits!=64 || a.secondary || a.nloads==max_literal_loads) return false;
            unsigned slot=0;
            while (slot<a.nliterals && !name.is(a.literals[slot].name)) ++slot;
            if (slot==a.nliterals) {
                if (slot==max_literals) return false;
                auto& item=a.literals[a.nliterals++];
                item.n=name.n;
                item.name[name.n]=0;
                for (unsigned i=0; i<name.n; ++i) item.name[i]=name.s[i];
            }
            a.literal_loads[a.nloads++]={a.count,slot};
            return a.emit(0x58000000|t.id);
        }
        if (op.is("ldr") && !done() && *p!='[')
            return branch((t.bits==64 ? 0x58000000 : 0x18000000)|t.id,19);
        if (pair && (!reg(u,t.bits) || !take(',') || (load && u.id==t.id))) return false;
        if (!take('[') || !reg(base,64,true) || base.zero()) return false;

        unsigned bits=(base.id<<5)|t.id, size=t.bits==32 ? 2 : 3;
        bool unscaled=false, unprivileged=false;
        if (!pair) {
            // Scalar forms share the same size and opc fields across addressing modes.
            Cursor form{op.s+2,op.s+op.n};
            unscaled=form.take('u');
            unprivileged=!unscaled && form.take('t');
            if (!form.take('r')) return false;
            bool sign=load && form.take('s');
            if (form.take('b')) size=0;
            else if (form.take('h')) size=1;
            else if (sign) {
                if (!form.take('w') || t.bits!=64) return false;
                size=2;
            }
            if (!form.done() || (!sign && size<2 && t.bits!=32)) return false;
            unsigned opc=sign ? (t.bits==64 ? 2 : 3) : unsigned(load);
            bits|=0x38000000|(size<<30)|(opc<<22);
        }
        bool imm9_only=unscaled || unprivileged, post=false, pre=false;
        int offset=0;
        if (take(',')) {
            if (take(':')) {
                // R_AARCH64_LDST{8,16,32,64}_ABS_LO12_NC, by access size.
                return !pair && !imm9_only && word("lo12") && take(':') &&
                       relocated(bits|0x01000000,size ? 283+size : 278) && take(']');
            }
            spaces();
            if (p<end && (is_ident_start_ch(*p) || *p=='.')) {
                Reg index;
                return !pair && !imm9_only && reg(index) && memory_index(bits,size,index);
            }
            if (!memory_offset(offset) || !take(']')) return false;
            pre=take('!');
        } else {
            if (!take(']')) return false;
            post=take(',');
            if (post && !memory_offset(offset)) return false;
        }
        if (pre || post) {
            if (non_temporal || imm9_only) return false;
            if (!base.sp && (base.id==t.id || (pair && base.id==u.id))) return false;
        }
        if (pair) {
            int scale=pair_word ? 4 : t.bits/8;
            if (offset%scale || offset/scale < -64 || offset/scale>63) return false;
            unsigned mode=non_temporal ? 0 : pre ? 3 : post ? 1 : 2;
            unsigned width=pair_word ? 0x40000000u : t.sf();
            return a.emit(0x28000000|width|bits|(unsigned(load)<<22)|(mode<<23)|
                          ((unsigned(offset/scale)&127)<<15)|(u.id<<10));
        }
        if (!imm9_only && !pre && !post && offset>=0 &&
            !(offset&((1<<size)-1)) && (offset>>size)<4096)
            return a.emit(bits|0x01000000|(unsigned(offset>>size)<<10));
        if (offset < -256 || offset>255) return false;
        unsigned mode=pre ? 3 : unprivileged ? 2 : post ? 1 : 0;
        return a.emit(bits|((unsigned(offset)&511)<<12)|(mode<<10));
    }
    __device__ bool arithmetic(Token op) {
        bool cmp=op.is("cmp"), sub=cmp || op.is("sub") || op.is("subs");
        bool flags=cmp || op.is("subs") || op.is("adds");
        Reg d{},n,m;
        if (!cmp && (!reg(d,0,true) || !take(','))) return false;
        if (!reg(n,d.bits,true) || !take(',')) return false;
        if (cmp) d={31,n.bits,false};
        unsigned bits=d.sf()|(unsigned(sub)<<30)|(unsigned(flags)<<29)|(n.id<<5)|d.id;
        Cursor modifier=*this;
        modifier.take('#');
        if (modifier.take(':')) {
            p=modifier.p;
            return op.is("add") && !d.zero() && !n.zero() && word("lo12") && take(':') &&
                   relocated(bits|0x11000000,277); // R_AARCH64_ADD_ABS_LO12_NC
        }
        spaces();
        if (starts_immediate()) {
            uint64_t value;
            take('#');
            if (n.zero() || (flags ? d.sp : d.zero()) || !expression(value)) return false;
            // Negative immediates reverse addition and subtraction (CMP to CMN).
            if (value>>63) {
                value=0-value;
                bits^=1u<<30;
            }
            if (value>0xfff000) return false;
            unsigned imm=unsigned(value);
            if (take(',')) {
                unsigned shift;
                if (!word("lsl") || !immediate(shift,true) || (shift && shift!=12)) return false;
                if (shift) bits|=1<<22;
            } else if (imm>=4096 && !(imm&4095)) {
                imm>>=12;
                bits|=1<<22;
            }
            return imm<4096 && a.emit(bits|0x11000000|(imm<<10));
        }
        if (!reg(m)) return false;
        if (take(',')) {
            Token shift=token();
            unsigned ext=shift.is("uxtb") ? 0 : shift.is("uxth") ? 1 :
                         shift.is("uxtw") ? 2 : shift.is("uxtx") ? 3 :
                         shift.is("sxtb") ? 4 : shift.is("sxth") ? 5 :
                         shift.is("sxtw") ? 6 : shift.is("sxtx") ? 7 : 8;
            unsigned amount=0;
            if (ext<8) {
                if (n.zero() || (flags ? d.sp : d.zero()) ||
                    ((ext&3)==3 ? d.bits!=64 || m.bits!=64 : m.bits!=32) ||
                    (!done() && (!immediate(amount,true) || amount>4))) return false;
                return a.emit(bits|0x0b200000|(m.id<<16)|(ext<<13)|(amount<<10));
            }
            if (!immediate(amount,true) || amount>=d.bits) return false;
            if (shift.is("lsr")) bits|=1<<22;
            else if (shift.is("asr")) bits|=2<<22;
            else if (!shift.is("lsl")) return false;
            bits|=amount<<10;
        }
        if (n.sp || d.sp) {
            // With SP, a bare register or LSL selects the extended form.
            unsigned amount=(bits>>10)&63;
            if (m.bits!=d.bits || n.zero() || (flags ? d.sp : d.zero()) ||
                (bits&(3u<<22)) || amount>4) return false;
            unsigned extend=d.bits==64 ? 3 : 2;
            return a.emit((bits&~(63u<<10))|0x0b200000|(m.id<<16)|(extend<<13)|(amount<<10));
        }
        return m.bits==d.bits && a.emit(bits|0x0b000000|(m.id<<16));
    }
    __device__ bool logical_mask(Reg d, unsigned opc, unsigned rn, uint64_t v) {
        unsigned bits=a64_logical::encode(v,d.bits==64,opc,rn,d.id);
        return bits && a.emit(bits);
    }
    __device__ bool mov_immediate(Reg d) {
        uint64_t v;
        if (!mask_value(v,d.bits)) return false;
        // Prefer MOVZ, then MOVN, to the ORR alias when encodings overlap.
        if (!d.sp) {
            for (unsigned inv=0; inv<2; ++inv) {
                uint64_t half=inv ? v^d.mask() : v;
                unsigned shift=0;
                while (half && !(half&65535)) { half>>=16; ++shift; }
                if (half<=65535)
                    return a.emit(d.sf()|(inv ? 0x12800000 : 0x52800000)|
                                  (shift<<21)|(unsigned(half)<<5)|d.id);
            }
        }
        return !d.zero() && logical_mask(d,1,31,v);
    }
    __device__ bool logical(Token op) {
        bool test=op.is("tst"), mvn=op.is("mvn");
        bool inv=op.is("bic") || op.is("bics") || op.is("orn") || op.is("eon") || mvn;
        unsigned opc=op.is("and") || op.is("bic") ? 0 : op.is("orr") || op.is("orn") || mvn ? 1 :
                     op.is("eor") || op.is("eon") ? 2 : 3;
        Reg d{},n,m;
        if (!test && (!reg(d,0,opc!=3) || !take(','))) return false;
        if (mvn) n={31,d.bits,false};
        else if (!reg(n,d.bits) || !take(',')) return false;
        if (test) d={31,n.bits,false};
        if (starts_immediate()) {
            uint64_t v;
            if (mvn || (opc!=3 && d.zero()) || !mask_value(v,d.bits)) return false;
            return logical_mask(d,opc,n.id,inv ? v^d.mask() : v);
        }
        if (d.sp || !reg(m,d.bits)) return false;
        unsigned bits=d.sf()|(opc<<29)|(n.id<<5)|d.id;
        if (take(',')) {
            Token shift=token();
            unsigned amount;
            if (!immediate(amount,true) || amount>=d.bits) return false;
            if (shift.is("lsr")) bits|=1<<22;
            else if (shift.is("asr")) bits|=2<<22;
            else if (shift.is("ror")) bits|=3<<22;
            else if (!shift.is("lsl")) return false;
            bits|=amount<<10;
        }
        return a.emit(bits|0x0a000000|(unsigned(inv)<<21)|(m.id<<16));
    }
    __device__ bool conditional_compare(Token op) {
        Reg n,m;
        if (!reg(n) || !take(',')) return false;
        unsigned bits=n.sf()|(op.is("ccmp") ? 0x7a400000 : 0x3a400000)|(n.id<<5);
        if (starts_immediate()) {
            unsigned imm;
            if (!immediate(imm,true) || imm>31) return false;
            bits|=(imm<<16)|(1<<11);
        } else {
            if (!reg(m,n.bits)) return false;
            bits|=m.id<<16;
        }
        unsigned nzcv;
        if (!take(',') || !immediate(nzcv,true) || nzcv>15 || !take(',')) return false;
        int cond=condition(token());
        return cond>=0 && a.emit(bits|(cond<<12)|nzcv);
    }
    __device__ bool conditional_select(Token op) {
        bool set=op.is("cset") || op.is("csetm");
        bool alias=set || op.is("cinc") || op.is("cinv") || op.is("cneg");
        bool inc=op.is("csinc") || op.is("cinc") || op.is("cset");
        bool inv=op.is("csinv") || op.is("cinv") || op.is("csetm");
        bool neg=op.is("csneg") || op.is("cneg");
        Reg d,n,m;
        if (!reg(d) || !take(',')) return false;
        if (set) n={31,d.bits,false};
        else if (!reg(n,d.bits) || !take(',')) return false;
        if (alias) m=n;
        else if (!reg(m,d.bits) || !take(',')) return false;
        int cond=condition(token());
        if (cond<0 || (alias && cond>=14)) return false;
        if (alias) cond^=1;
        unsigned bits=(unsigned(inv || neg)<<30)|(unsigned(inc || neg)<<10);
        return a.emit(d.sf()|0x1a800000|bits|(m.id<<16)|(cond<<12)|(n.id<<5)|d.id);
    }
    __device__ bool memory_operation(Token op, bool copy) {
        bool forward=copy && op.s[3]=='f';
        unsigned index=forward ? 4 : 3;
        if (op.n<=index) return false;
        char phase=op.s[index];
        unsigned stage=phase=='p' ? 0 : phase=='m' ? 1 : phase=='e' ? 2 : 3;
        if (stage==3) return false;
        Token mode{op.s+index+1,op.n-index-1};
        Reg dest,src,count;
        if (!take('[') || !reg(dest,64) || dest.zero() || !take(']') ||
            !take('!') || !take(',')) return false;
        unsigned bits;
        if (copy) {
            unsigned attr=!mode.n ? 0 : mode.is("wt") ? 1 : mode.is("rt") ? 2 :
                          mode.is("wn") ? 4 : 16;
            if (attr==16) return false;
            if (!take('[') || !reg(src,64) || src.zero() || !take(']') || !take('!') ||
                !take(',') || !reg(count,64) || !take('!')) return false;
            bits=(forward ? 0x19000400 : 0x1d000400)|(stage<<22)|(attr<<12);
        } else {
            if (mode.n && !mode.is("t")) return false;
            if (!reg(count,64) || !take('!') || !take(',') || !reg(src,64)) return false;
            bits=0x19c00400|(stage<<14)|(mode.n ? 0x1000 : 0);
        }
        return dest.id!=src.id && dest.id!=count.id && src.id!=count.id &&
               a.emit(bits|(src.id<<16)|(count.id<<5)|dest.id);
    }
    __device__ __noinline__ bool vector_instruction(Token op);
    __device__ static bool system_field(Token t, unsigned& field) {
        if (t.n<2 || t.n>3 || *t.s!='c') return false;
        field=0;
        for (unsigned i=1; i<t.n; ++i) {
            if (!is_digit_ch(t.s[i])) return false;
            field=field*10+(t.s[i]-'0');
        }
        return field<=15;
    }
    __device__ bool instruction(Token op) {
        spaces();
        if (op.is("ld1") || op.is("st1") || op.is("ld1r") || op.is("ld2r") ||
            op.is("ld3r") || op.is("ld4r") || op.is("umov") || op.is("smov") || op.is("sminv"))
            return vector_instruction(op);
        if (p<end && !(end-p>=2 && (*p=='x' || *p=='w') && is_digit_ch(p[1]))) {
            const char* suffix=p;
            while (suffix<end && is_ident_cont_ch(*suffix)) ++suffix;
            unsigned id;
            if (suffix!=p && vector_class({p,unsigned(suffix-p)},id)) return vector_instruction(op);
        }
        Reg d,n,m;
        unsigned imm;
        if (a.mops && op.n>=4) {
            if (dev_streq_cstr(op.s,3,"cpy")) return memory_operation(op,true);
            if (dev_streq_cstr(op.s,3,"set")) return memory_operation(op,false);
        }
        if (op.is("mrs") || op.is("msr")) {
            bool write=op.is("msr");
            if (!write && (!reg(d,64) || !take(','))) return false;
            Token name=token();
            char lower[16];
            if (!name.n || name.n>sizeof(lower)) return false;
            for (unsigned i=0; i<name.n; ++i) {
                char c=name.s[i];
                lower[i]=c>='A' && c<='Z' ? c+('a'-'A') : c;
            }
            Token sys{lower,name.n};
            if (write && sys.is("spsel"))
                return take(',') && immediate(imm) && imm<=1 && a.emit(0xd50040bf|(imm<<8));
            if (write && (sys.is("daifset") || sys.is("daifclr"))) {
                unsigned mask;
                if (!take(',') || !immediate(mask) || mask>15) return false;
                return a.emit((sys.is("daifset") ? 0xd50340df : 0xd50340ff)|(mask<<8));
            }
            unsigned field=A64SysReg{lower,name.n,0}.reg_field(write);
            if (!field || (write && (!take(',') || !reg(d,64)))) return false;
            return a.emit((write ? 0xd5000000 : 0xd5200000)|(field<<5)|d.id);
        }
        if (op.is("sys")) {
            unsigned op1,op2,crn,crm;
            if (!immediate(op1,true) || op1>7 ||
                !take(',') || !system_field(token(),crn) ||
                !take(',') || !system_field(token(),crm) ||
                !take(',') || !immediate(op2,true) || op2>7) return false;
            d.id=31;
            if (take(',') && !reg(d,64)) return false;
            return a.emit(0xd5080000|(op1<<16)|(crn<<12)|(crm<<8)|(op2<<5)|d.id);
        }
        if (op.is("dc")) {
            unsigned base=word("zva") ? 0xd50b7420 : word("civac") ? 0xd50b7e20 :
                          word("cvac") ? 0xd50b7a20 : word("cvau") ? 0xd50b7b20 :
                          word("ivac") ? 0xd5087620 : a.memtag && word("gzva") ? 0xd50b7480 : 0;
            return base && take(',') && reg(d,64) && a.emit(base|d.id);
        }
        if (op.is("ic")) {
            if (word("iallu")) return a.emit(0xd508751f);
            if (word("ialluis")) return a.emit(0xd508711f);
            return word("ivau") && take(',') && reg(d,64) && a.emit(0xd50b7520|d.id);
        }
        if (op.is("prfm")) {
            Token hint=token();
            if (hint.n!=9 || hint.s[3]!='l' || hint.s[4]<'1' || hint.s[4]>'3') return false;
            Token kind{hint.s,3},policy{hint.s+5,4};
            unsigned type=kind.is("pld") ? 0 : kind.is("pli") ? 1 : kind.is("pst") ? 2 : 3;
            if (type==3 || (!policy.is("keep") && !policy.is("strm")) ||
                !take(',') || !take('[') || !reg(n,64,true) || n.zero()) return false;
            int offset=0;
            if (take(',') && !memory_offset(offset)) return false;
            unsigned value=(type<<3)|(unsigned(hint.s[4]-'1')<<1)|unsigned(policy.is("strm"));
            return offset>=0 && offset%8==0 && take(']') &&
                   a.emit(0xf9800000|((unsigned(offset)/8)<<10)|(n.id<<5)|value);
        }
        if (op.is("ldxr") || op.is("ldaxr") || op.is("stxr") || op.is("stlxr")) {
            bool load=*op.s=='l';
            if (!load && (!reg(m,32) || !take(','))) return false;
            if (!reg(d) || !take(',') || !take('[') || !reg(n,64,true) || n.zero() || !take(']'))
                return false;
            if (!load && (m.id==d.id || (!n.sp && m.id==n.id))) return false;
            unsigned base=load ? 0x885f7c00 : 0x88007c00|(m.id<<16);
            return a.emit(base|(d.bits==64 ? 1u<<30 : 0)|(op.n==5 ? 1u<<15 : 0)|(n.id<<5)|d.id);
        }
        if (a.lse && op.n>=5 && op.n<=7 && op.s[0]=='s' && op.s[1]=='t') {
            bool release=op.s[op.n-1]=='l';
            Token kind{op.s+2,op.n-2-unsigned(release)};
            unsigned form=kind.is("add") ? 0 : kind.is("clr") ? 1 : kind.is("eor") ? 2 :
                          kind.is("set") ? 3 : kind.is("smax") ? 4 : kind.is("smin") ? 5 :
                          kind.is("umax") ? 6 : kind.is("umin") ? 7 : 8;
            if (form<8)
                return reg(d) && take(',') && take('[') && reg(n,64,true) && !n.zero() &&
                       take(']') && a.emit(0xb820001f|(d.bits==64 ? 1u<<30 : 0)|
                                          (unsigned(release)<<22)|(d.id<<16)|(form<<12)|(n.id<<5));
        }
        if (op.is("tlbi")) {
            if (word("vae1")) return take(',') && reg(n,64) && a.emit(0xd5088720|n.id);
            if (word("vale1")) return take(',') && reg(n,64) && a.emit(0xd50887a0|n.id);
            if (word("vaae1")) return take(',') && reg(n,64) && a.emit(0xd5088760|n.id);
            if (word("alle2")) return a.emit(0xd50c871f);
            if (word("alle1")) return a.emit(0xd50c879f);
            return word("vmalle1") && a.emit(0xd508871f);
        }
        if (op.is("dmb") || op.is("dsb")) {
            Token opt=token();
            unsigned code=a64_data_barrier_option(op.is("dmb") ? 0xd50330bf : 0xd503309f,opt.s,opt.n);
            return code && a.emit(code);
        }
        if (op.is("isb")) return (done() || word("sy")) && a.emit(0xd5033fdf);
        if (done()) {
            unsigned code=a64_barrier(op.s,op.n,false);
            if (code) return a.emit(code);
        }
        if (op.is("movz") || op.is("movn") || op.is("movk")) {
            if (!reg(d) || !take(',')) return false;
            Cursor relocation=*this;
            relocation.take('#');
            if (relocation.take(':')) {
                p=relocation.p;
                Token modifier=token();
                uint64_t v;
                if (!take(':')) return false;
                if (a.sections.count && d.bits==64 && !a.secondary) {
                    Cursor rhs=*this;
                    auto* value=a.symbol(rhs.token(),false);
                    if (value && rhs.done() && a.sections.deferred(unsigned(value-a.symbols))) {
                        unsigned type=op.is("movz") && modifier.is("abs_g2_s") ? 2 :
                            op.is("movk") && modifier.is("abs_g1_nc") ? 1 :
                            op.is("movk") && modifier.is("abs_g0_nc") ? 0 : 3;
                        p=end;
                        return type<3 && a.sections.mov(a.stream,a.count,unsigned(value-a.symbols),type) &&
                               a.emit(d.id|(type==2 ? 0xd2c00000u : 0xf2800000u|(type<<21)));
                    }
                }
                if (!expression(v)) return false;
                if (op.is("movz") && modifier.is("abs_g0_nc"))
                    return a.emit(d.sf()|0x52800000|((unsigned(v)&65535)<<5)|d.id);
                if (op.is("movk") && modifier.is("abs_g1"))
                    return v<=UINT32_MAX && a.emit(d.sf()|0x72a00000|(unsigned(v>>16)<<5)|d.id);
                if (d.bits!=64) return false;
                unsigned group, base;
                if (op.is("movz") && modifier.is("abs_g3")) {
                    group=3;
                    base=0xd2800000;
                } else if (op.is("movz") && (modifier.is("abs_g1_s") || modifier.is("abs_g2_s"))) {
                    group=modifier.is("abs_g1_s") ? 1 : 2;
                    bool negative=(v>>63)!=0;
                    if (negative) v=~v;
                    if (v>>(group*16+15)) return false;
                    base=negative ? 0x92800000 : 0xd2800000;
                } else if (op.is("movk")) {
                    group=modifier.is("abs_g0_nc") ? 0 : modifier.is("abs_g1_nc") ? 1 :
                          modifier.is("abs_g2_nc") ? 2 : 3;
                    if (group==3) return false;
                    base=0xf2800000;
                } else return false;
                return a.emit(base|(group<<21)|((unsigned(v>>(16*group))&65535)<<5)|d.id);
            }
            if (!immediate(imm,true) || imm>65535) return false;
            unsigned shift=0;
            if (take(',') && (!word("lsl") || !immediate(shift,true) ||
                              shift>=d.bits || shift%16)) return false;
            unsigned base=op.is("movz") ? 0x52800000 : op.is("movn") ? 0x12800000 : 0x72800000;
            return a.emit(d.sf()|base|((shift/16)<<21)|(imm<<5)|d.id);
        }
        if (op.is("brk"))
            return immediate(imm,true) && imm<65536 && a.emit(0xd4200000|(imm<<5));
        if (op.is("svc") || op.is("hvc") || op.is("smc"))
            return immediate(imm,true) && imm<65536 &&
                   a.emit(0xd4000000|(imm<<5)|(op.is("svc") ? 1 : op.is("hvc") ? 2 : 3));
        if (op.is("hint")) return immediate(imm) && imm<128 && a.emit(0xd503201f|(imm<<5));
        if (op.is("bti")) {
            if (done()) return a.emit(0xd503241f);
            if (word("c")) return a.emit(0xd503245f);
            if (word("j")) return a.emit(0xd503249f);
            return word("jc") && a.emit(0xd50324df);
        }
        if (op.is("eret")) return a.emit(0xd69f03e0);
        if (op.is("ret") && done()) return a.emit(0xd65f03c0);
        if (op.is("ret") || op.is("br") || op.is("blr")) {
            unsigned bits=op.is("ret") ? 0xd65f0000 : op.is("br") ? 0xd61f0000 : 0xd63f0000;
            return reg(n,64) && a.emit(bits|(n.id<<5));
        }
        if (op.is("adr"))
            return reg(d,64) && take(',') && branch(0x10000000|d.id,19);
        if (op.is("adrp"))
            return reg(d,64) && take(',') &&
                   relocated(0x90000000|d.id,275); // R_AARCH64_ADR_PREL_PG_HI21
        if (op.is("b") || op.is("bl")) return branch(op.n==1 ? 0x14000000 : 0x94000000,26);
        if (op.s[0]=='b' && (op.n==3 || (op.n==4 && op.s[1]=='.'))) {
            int cond=condition({op.s+op.n-2,2});
            if (cond>=0) return branch(0x54000000|cond,19);
        }
        if (op.is("cbz") || op.is("cbnz"))
            return reg(d) && take(',') && branch(d.sf()|0x34000000|(op.n==4 ? 1<<24 : 0)|d.id,19);
        if (op.is("tbz") || op.is("tbnz"))
            return reg(d) && take(',') && immediate(imm,true) && imm<d.bits && take(',') &&
                   branch(0x36000000|(op.n==4 ? 1<<24 : 0)|((imm&32)<<26)|((imm&31)<<19)|d.id,14);
        if (op.n>=3 && (dev_streq_cstr(op.s,2,"ld") || dev_streq_cstr(op.s,2,"st")))
            return memory(op);
        if (op.is("add") || op.is("sub") || op.is("adds") || op.is("subs") || op.is("cmp"))
            return arithmetic(op);
        if (op.is("and") || op.is("orr") || op.is("eor") || op.is("ands") || op.is("tst") ||
            op.is("bic") || op.is("orn") || op.is("eon") || op.is("bics") || op.is("mvn"))
            return logical(op);
        if (op.is("ccmp") || op.is("ccmn")) return conditional_compare(op);
        if (op.is("csel") || op.is("csinc") || op.is("csinv") || op.is("csneg") ||
            op.is("cset") || op.is("csetm") || op.is("cinc") || op.is("cinv") || op.is("cneg"))
            return conditional_select(op);
        if (op.is("mov")) {
            const char* args=p;
            if (!reg(d,0,true) || !take(',')) return false;
            if (starts_immediate()) return mov_immediate(d);
            if (!reg(n,d.bits,true)) {
                p=args;
                return vector_instruction(op);
            }
            if (d.sp || n.sp)
                return !n.zero() && !d.zero() && a.emit(d.sf()|0x11000000|(n.id<<5)|d.id);
            return a.emit(d.sf()|0x2a0003e0|(n.id<<16)|d.id);
        }
        if (a.crc && (op.n==6 || op.n==7) && dev_streq_cstr(op.s,5,"crc32")) {
            bool castagnoli=op.n==7;
            if (castagnoli && op.s[5]!='c') return false;
            char suffix=op.s[op.n-1];
            unsigned size=suffix=='b' ? 0 : suffix=='h' ? 1 : suffix=='w' ? 2 : 3;
            return (size!=3 || suffix=='x') && reg(d,32) && take(',') && reg(n,32) &&
                   take(',') && reg(m,size==3 ? 64 : 32) &&
                   a.emit(m.sf()|0x1ac04000|(unsigned(castagnoli)<<12)|(size<<10)|
                          (m.id<<16)|(n.id<<5)|d.id);
        }
        if (!reg(d) || !take(',') || !reg(n,d.bits)) return false;
        unsigned bits=d.sf()|(n.id<<5)|d.id;
        if (op.is("neg")) {
            unsigned word=d.sf()|0x4b0003e0|(n.id<<16)|d.id;
            if (take(',')) {
                Token shift=token();
                if (!immediate(imm,true) || imm>=d.bits) return false;
                if (shift.is("lsr")) word|=1<<22;
                else if (shift.is("asr")) word|=2<<22;
                else if (!shift.is("lsl")) return false;
                word|=imm<<10;
            }
            return a.emit(word);
        }
        if (op.is("rbit")) return a.emit(bits|0x5ac00000);
        if (op.is("rev")) return a.emit(bits|(d.bits==64 ? 0x5ac00c00 : 0x5ac00800));
        if (op.is("clz")) return a.emit(bits|0x5ac01000);
        if (!take(',')) return false;
        if (op.is("adc") || op.is("adcs") || op.is("sbc") || op.is("sbcs"))
            return reg(m,d.bits) && a.emit(bits|0x1a000000|(unsigned(*op.s=='s')<<30)|
                                           (unsigned(op.n==4)<<29)|(m.id<<16));
        if (op.is("ror"))
            return immediate(imm,true) && imm<d.bits &&
                   a.emit(bits|0x13800000|(d.bits==64 ? 1<<22 : 0)|(n.id<<16)|(imm<<10));
        if (op.is("ubfm") || op.is("sbfm") || op.is("bfm")) {
            unsigned high;
            if (!immediate(imm,true) || imm>=d.bits || !take(',') ||
                !immediate(high,true) || high>=d.bits) return false;
            unsigned base=op.is("ubfm") ? 0x53000000 : op.is("sbfm") ? 0x13000000 : 0x33000000;
            return a.emit(bits|base|(d.bits==64 ? 1<<22 : 0)|(imm<<16)|(high<<10));
        }
        if (op.is("bfi") || op.is("ubfx") || op.is("sbfx") || op.is("ubfiz")) {
            unsigned width;
            if (!immediate(imm,true) || imm>=d.bits || !take(',') || !immediate(width,true) ||
                !width || width>d.bits-imm) return false;
            bits|=d.bits==64 ? 1<<22 : 0;
            if (op.is("bfi") || op.is("ubfiz")) {
                unsigned base=op.is("bfi") ? 0x33000000 : 0x53000000;
                return a.emit(bits|base|(((d.bits-imm)%d.bits)<<16)|((width-1)<<10));
            }
            unsigned base=op.is("sbfx") ? 0x13000000 : 0x53000000;
            return a.emit(bits|base|(imm<<16)|((imm+width-1)<<10));
        }
        if (op.is("lsl") || op.is("lsr") || op.is("asr")) {
            spaces();
            if (starts_immediate()) {
                if (!immediate(imm,true) || imm>=d.bits) return false;
                bits|=(d.bits==64 ? 1<<22 : 0)|(op.is("asr") ? 0x13000000 : 0x53000000);
                unsigned r=op.is("lsl") ? (d.bits-imm)%d.bits : imm;
                unsigned hi=op.is("lsl") ? d.bits-1-imm : d.bits-1;
                return a.emit(bits|(r<<16)|(hi<<10));
            }
            unsigned type=op.is("lsl") ? 0 : op.is("lsr") ? 1 : 2;
            return reg(m,d.bits) && a.emit(bits|0x1ac02000|(type<<10)|(m.id<<16));
        }
        return op.is("mul") && reg(m,d.bits) && a.emit(bits|0x1b007c00|(m.id<<16));
    }

    __device__ bool label(Token name) {
        if (a.alt_field || (a.secondary && !name.numeric() && !name.local())) return false;
        if (a.except_field && (!a.bug_table || !name.numeric() ||
            (a.except_field!=2 && a.except_field!=4))) return false;
        if (a.data_only() && (a.popped || !name.numeric())) return false;
        if (name.numeric()) {
            if (name.n>1 && name.s[0]=='0') return false;
            for (unsigned i=0; i<name.n; ++i) if (!is_digit_ch(name.s[i])) return false;
        }
        auto* s=a.symbol(name,true);
        if (!s || s->weak || s->defined) return false;
        if (a.except_field) {
            s->defined=true;
            s->rodata=a.except_field==4;
            s->metadata=!s->rodata;
            s->value=s->rodata ? a.rosize : a.nexcept*12;
            return true;
        }
        if (a.roactive) {
            if (name.numeric() || s->declared || s->function || s->constant) return false;
            s->global=false;
            s->named_label=!name.local();
            s->rodata=s->defined=true;
            s->value=a.rosize;
            return true;
        }
        if (!name.local() && !name.numeric()) {
            if (!s->declared && a.nexport) return false;
            s->named_label=true;
            s->global=s->declared;
        }
        s->section=a.stream;
        s->secondary=a.secondary;
        s->value=a.data_only() ? a.data_bytes : a.location();
        s->defined=true;
        return true;
    }
    // One Linux alternative record: two PC-relative words, a capability
    // and two lengths expressed as differences of numeric labels.
    __device__ bool alternative_field(Token op) {
        auto& rec=a.alternatives[a.nalt];
        unsigned field=a.alt_field++;
        if (field<=2) {
            if (!op.is(".word")) return false;
            Token name=token();
            auto* start=name.numeric() ? numeric_reference(name) : a.symbol(name,field==2);
            if (!start || !take('-') || !word(".")) return false;
            if (!name.numeric()) {
                if (field!=2 || name.local() || start->defined || start->constant) return false;
                start->global=true;
            }
            rec.start[field-1]=unsigned(start-a.symbols);
            return true;
        }
        if (field==3) {
            return op.is(".hword") && immediate(rec.data,true) && rec.data<=65535;
        }
        if (field<=5) {
            if (!op.is(".byte")) return false;
            if (field==5 && a.symbols[rec.start[1]].global) return word("0");
            auto* last=numeric_reference(token());
            if (!last || !take('-') || numeric_reference(token())!=&a.symbols[rec.start[field-4]])
                return false;
            a.alt_end[a.nalt][field-4]=unsigned(last-a.symbols);
            return true;
        }
        if (!op.is(".popsection")) return false;
        ++a.nalt;
        a.alt_field=0;
        return true;
    }
    __device__ bool short_operand(unsigned& v) {
        spaces();
        if (p==end || *p!='.') return integer(v);
        auto* s=a.symbol(token(),false);
        if (!s || !s->constant) return false;
        if (s->absolute>65535) return false;
        v=s->value;
        return true;
    }
    __device__ bool shifted_short(unsigned& result) {
        unsigned operand,shift;
        if (!take('(') || !short_operand(operand) || !literal("<<") || !integer(shift) ||
            shift>=16 || operand>(65535u>>shift) || !take(')')) return false;
        result=operand<<shift;
        return true;
    }
    __device__ bool exception_field(Token op) {
        auto& rec=a.exceptions[a.nexcept];
        unsigned field=a.except_field++;
        if (field==1) return op.is(".align") && word(a.kvm_exceptions ? "3" : "2");
        if (a.bug_table) {
            // The second PREL32 field refers to an embedded string section.
            if (field==2 || field==6) {
                if (!op.is(".long")) return false;
                auto* target=numeric_reference(token());
                if (!target || !take('-') || !word(".")) return false;
                rec.start[field==6]=unsigned(target-a.symbols);
                return true;
            }
            if (field==3)
                return op.is(".pushsection") && word(".rodata.str") && take(',') &&
                       literal("\"aMS\"") && take(',') && take('@') && word("progbits") &&
                       take(',') && word("1");
            if (field==4) {
                if (!op.is(".string") || !take('"')) return false;
                while (p<end && *p!='"') {
                    if (*p=='\\' || a.rosize==sizeof(a.rodata)) return false;
                    a.rodata[a.rosize++]=uint8_t(*p++);
                }
                if (!take('"') || a.rosize==sizeof(a.rodata)) return false;
                ++a.rosize;
                return true;
            }
            if (field==5) return op.is(".popsection");
            if (field==7 || field==8) {
                unsigned value;
                if (!op.is(".short") || !integer(value) || value>65535) return false;
                rec.data|=value<<((field-7)*16);
                return true;
            }
            if (field==9) return op.is(".align") && word("2");
        } else if (a.kvm_exceptions) {
            if (field==2) {
                if (!op.is(".long")) return false;
                for (unsigned j=0; j<2; ++j) {
                    if ((j && !take(',')) || !take('(')) return false;
                    Token name=token();
                    auto* target=name.numeric() ? numeric_reference(name) : a.symbol(name,false);
                    if (!target || target->global || target->constant || !take('-') ||
                        !word(".") || !take(')')) return false;
                    rec.start[j]=unsigned(target-a.symbols);
                }
                return true;
            }
        } else if (field<=3) {
            if (!op.is(".long") || !take('(') || !take('(')) return false;
            Token name=token();
            auto* target=name.numeric() ? numeric_reference(name) : a.symbol(name,false);
            if (!target || !take(')') || !take('-') || !word(".") || !take(')')) return false;
            rec.start[field-2]=unsigned(target-a.symbols);
            return true;
        } else if (field<=5) {
            if (!op.is(".short") || !take('(')) return false;
            unsigned val;
            if (take('(')) {
                unsigned rhs;
                if (!shifted_short(val) || !take('|') || !shifted_short(rhs) || !take(')'))
                    return false;
                val|=rhs;
            } else if (!short_operand(val) || val>65535) return false;
            if (!take(')')) return false;
            rec.data|=val<<((field-4)*16);
            return true;
        }
        if (!op.is(".popsection")) return false;
        ++a.nexcept;
        a.except_field=0;
        return true;
    }
    __device__ Symbol* label_reference() {
        Token name=token();
        auto* s=name.numeric() ? numeric_reference(name) : a.symbol(name,false);
        return s && s->defined && !s->constant && !s->metadata && !s->rodata ? s : nullptr;
    }
    __device__ bool difference(unsigned& length) {
        if (!take('(')) return false;
        auto* last=label_reference();
        if (!last || !take('-')) return false;
        auto* first=label_reference();
        if (!first || last->section!=first->section || last->secondary!=first->secondary ||
            last->value<first->value || !take(')')) return false;
        length=last->value-first->value;
        return true;
    }
    // Only literal data and local labels are permitted in a
    // read-only section. A fill emits no LLVM mapping symbol by itself.
    __device__ bool read_only(Token op) {
        if (op.is(".align") || op.is(".p2align") || op.is(".balign")) {
            unsigned align;
            bool paren=take('(');
            if (!integer(align) || (paren && !take(')'))) return false;
            if (!op.is(".balign")) {
                if (align>12) return false;
                align=1u<<align;
            }
            if (!align || align>4096 || (align&(align-1))) return false;
            if (a.roalign<align) a.roalign=align;
            a.rosize=(a.rosize+align-1)&~(align-1);
            return a.rosize<=sizeof(a.rodata);
        }
        if (op.is(".fill")) {
            unsigned n,byte;
            if (!integer(n) || n>sizeof(a.rodata)-a.rosize || !take(',') || !word("1") ||
                !take(',') || !integer(byte) || byte>255) return false;
            for (unsigned i=0; i<n; ++i) a.rodata[a.rosize++]=uint8_t(byte);
            return true;
        }
        return constants(op,false);
    }
    __device__ bool constants(Token op, bool in_text) {
        unsigned width=op.is(".byte") ? 1 : op.is(".short") ? 2 :
                       (op.is(".word") || op.is(".long")) ? 4 : op.is(".quad") ? 8 :
                       op.is(".octa") ? 16 : 0;
        if (!width) return false;
        if (!in_text && !a.romapped) {
            a.romapped=true;
            a.rofirst=a.rosize;
            a.ro_mark=a.nsym;
        }
        do {
            uint8_t* dst;
            if (in_text) {
                dst=(uint8_t*)(a.code+a.count);
                for (unsigned i=0; i<width/4; ++i) if (!a.emit(0)) return false;
            } else {
                if (width>sizeof(a.rodata)-a.rosize) return false;
                dst=a.rodata+a.rosize;
                a.rosize+=width;
            }
            if (width==16) {
                if (!literal("0x")) return false;
                const char* begin=p;
                while (p<end && is_xdigit_ch(*p)) ++p;
                if (p==begin || p-begin>32) return false;
                for (unsigned i=0; i<unsigned(p-begin); ++i) {
                    char c=p[-1-int(i)];
                    unsigned nibble=is_digit_ch(c) ? c-'0' : (c|32)-'a'+10;
                    dst[i/2]|=nibble<<((i&1)*4);
                }
                continue;
            }
            uint64_t val;
            if (!expression(val) || (width<8 && val>>(8*width) &&
                0-val>(uint64_t(1)<<(8*width-1)))) return false;
            for (unsigned i=0; i<width; ++i) dst[i]=uint8_t(val>>(8*i));
        } while (take(','));
        return true;
    }
    __device__ bool data_record(Token op) {
        if (a.popped) {
            // Reopening a note appends to the original ELF section.
            if (!op.is(".pushsection") || !word(a.rela_name+5) || !take(',') ||
                !literal("\"a\"") || !take(',') || !take('@') || !word("note") || !a.note)
                return false;
            a.popped=false;
            return true;
        }
        if (op.is(".popsection")) {
            a.popped=true;
            return true;
        }
        if (op.is(".balign")) {
            unsigned boundary;
            if (!integer(boundary) || !boundary || boundary>4096 || (boundary&(boundary-1)))
                return false;
            if (boundary>a.alignment) a.alignment=boundary;
            a.data_bytes=(a.data_bytes+boundary-1)&~(boundary-1);
            return a.data_bytes<=sizeof(a.code);
        }
        if (op.is(".asciz")) {
            if (!take('"')) return false;
            while (p<end && *p!='"') {
                if (a.data_bytes==sizeof(a.code) || *p=='\\') return false;
                ((uint8_t*)a.code)[a.data_bytes++]=uint8_t(*p++);
            }
            if (!take('"') || a.data_bytes==sizeof(a.code)) return false;
            ++a.data_bytes;
            return true;
        }
        if (op.is(".word") || op.is(".long")) {
            if ((a.data_bytes&3) || a.data_bytes>sizeof(a.code)-4) return false;
            Cursor probe=*this;
            Token ref=probe.token();
            if (ref.numeric() && ref.n>1 && (ref.s[ref.n-1]=='f' || ref.s[ref.n-1]=='b') &&
                probe.take('-')) {
                auto* left=numeric_reference(ref);
                auto* right=numeric_reference(probe.token());
                if (!left || !right || a.ndiff==128) return false;
                a.differences[a.ndiff++]={a.data_bytes,unsigned(left-a.symbols),unsigned(right-a.symbols)};
                p=probe.p;
            } else if (!integer(a.code[a.data_bytes/4])) return false;
            a.data_bytes+=4;
            return true;
        }
        if (op.is(".global") || op.is(".globl")) {
            Token name=token();
            auto* s=a.symbol(name,true);
            if (!s || name.numeric() || name.local() || s->constant) return false;
            s->declared=s->global=true;
            return true;
        }
        if (op.is(".reloc")) {
            unsigned offset, addend=0;
            if (!integer(offset) || (offset&3) || offset>=a.data_bytes || a.full_fixups() ||
                !take(',') || !word("R_AARCH64_PREL32") || !take(',')) return false;
            auto* s=a.symbol(token(),false);
            if (!s || !s->global || (take('+') && (!integer(addend) || addend>0x7fffffff)))
                return false;
            if (a.nfix && a.fix[a.nfix-1].pc>=offset/4) return false;
            a.fix[a.nfix++]={offset/4,unsigned(s-a.symbols),0,a.line,261,int(addend),false,a.stream};
            return true;
        }
        return false;
    }
    __device__ bool section_directive(Token op, bool& handled);
    __device__ bool section_data(Token op);
    __device__ bool assignment(Token name, bool& handled);
    __device__ bool directive(Token op) {
        if (a.sections.count || ((!a.count && !a.section_flags) &&
            (op.is(".section") || op.is(".pushsection")))) {
            bool handled;
            if (!section_directive(op,handled)) return false;
            if (handled) return true;
        }
        if (!a.sections.count && a.stream && (op.is(".data") || op.is(".section") || op.is(".pushsection") ||
                         op.is(".text") || op.is(".subsection"))) return false;
        if (op.is(".data")) {
            if (a.count || a.section_flags || a.nested_flags || a.data_prefix || a.alignment!=4 || a.nexport)
                return false;
            a.data_prefix=true;
            return true;
        }
        if (op.is(".section")) {
            Cursor section=*this;
            if (section.word(".rodata") || section.literal("\".rodata\"")) {
                if (a.section_flags || a.nested_flags || a.secondary || a.nexport || a.nalt || a.nexcept ||
                    !section.take(',') || !section.literal("\"a\"")) return false;
                if (section.take(',') && (!section.take('%') || !section.word("progbits"))) return false;
                if (!section.done()) return false;
                p=end;
                if (!a.roalign) {
                    a.roalign=1;
                    a.ro_start=a.nsym;
                    a.ro_before_text=!a.count;
                }
                a.roactive=true;
                return true;
            }
        }
        if (op.is(".inst")) {
            if (!a.map_text(false)) return false;
            unsigned inst;
            return immediate(inst,true) && a.emit(inst);
        }
        if (op.is(".quad") || op.is(".word") || op.is(".long") ||
            op.is(".octa") || op.is(".asciz")) {
            if (a.section_flags || a.nested_flags || a.nalt || a.nexcept || a.nexport ||
                a.nliterals || !a.map_text(true)) return false;
            if (op.is(".asciz")) {
                if (!take('"')) return false;
                const char* start=p;
                while (p<end && *p!='"') {
                    if (*p<32 || *p>126 || *p=='\\') return false;
                    ++p;
                }
                if (p==end || ((p-start+1)&3)) return false;
                for (const char* q=start; q<p; q+=4) {
                    unsigned v=0;
                    for (unsigned i=0; i<4 && q+i<p; ++i) v|=unsigned(q[i])<<(8*i);
                    if (!a.emit(v)) return false;
                }
                ++p;
                return true;
            }
            return constants(op,true);
        }
        if (op.is(".subsection")) {
            if (!a.count || a.secondary || !word("1")) return false;
            a.secondary=true;
            return true;
        }
        if (op.is(".previous")) {
            if (!a.secondary) return false;
            a.secondary=false;
            return true;
        }
        if (op.is(".ltorg")) return done() && a.pool();
        if (op.is(".org")) {
            Cursor probe=*this;
            if (!probe.word(".")) {
                auto* start=label_reference();
                uint64_t extra=0;
                if (!start || start->section!=a.stream || start->secondary!=a.secondary ||
                    (take('+') && !expression(extra)) || extra>max_words*4 || (extra&3)) return false;
                unsigned target=start->value/4+unsigned(extra)/4;
                unsigned current=a.secondary ? a.nsecondary : a.count;
                if (target<current || target>max_words) return false;
                while (current++<target) if (!a.emit(0)) return false;
                return true;
            }
            // Equal-size checks only. Never ignore a real change of location.
            unsigned left,right;
            if (!word(".") || !take('-') || !difference(left) || !take('+')) return false;
            spaces();
            return (p<end && *p=='(' ? difference(right) : integer(right)) && left==right;
        }
        if (a.secondary && !op.is(".equ"))
            return (op.is(".align") || op.is(".p2align")) && word("2");
        if (op.is(".pushsection")) {
            bool kvm=word("__kvm_ex_table");
            bool bug=!kvm && word("__bug_table");
            if (kvm || bug || word("__ex_table")) {
                if (!a.count || a.roalign || a.nested_flags || a.nexcept==max_exceptions || a.nexport ||
                    (a.nexcept && (kvm!=a.kvm_exceptions || bug!=a.bug_table)) ||
                    !take(',') || !literal(bug ? "\"aw\"" : "\"a\"")) return false;
                if (a.sections.count && !a.nexcept &&
                    !a.sections.exception(a.nsym,bug,kvm)) return false;
                a.bug_table=bug;
                if (!a.nexcept) a.except_first=a.nsym;
                a.kvm_exceptions=kvm;
                a.except_field=1;
                return true;
            }
            if (word(".altinstructions")) {
                if (!a.count || a.roalign || a.alignment<4 || a.nalt==(a.sections.count ? max_section_alternatives : max_alternatives) ||
                    (!a.nalt && (a.nexcept || a.nested_flags)) || a.nexport ||
                    !take(',') || !literal("\"a\"")) return false;
                if (!a.nalt && a.sections.count && !a.sections.alternative(a.nsym)) return false;
                if (!a.nalt) a.alt_first=a.nsym;
                a.alt_field=1;
                return true;
            }
        }
        if (op.is(".pushsection") || (op.is(".section") && !done() && *p=='"')) {
            bool nested=a.count!=0;
            if (nested) {
                if (!op.is(".pushsection") || a.nexport || a.nexcept || a.roalign ||
                    a.nliterals || a.data_only() || a.nested_pool) return false;
            } else {
                if (a.section_flags || a.alignment!=4 || a.nexport) return false;
                a.pushed=op.is(".pushsection");
            }
            for (unsigned i=0; !nested && i<a.nsym; ++i)
                if (a.symbols[i].defined && !a.symbols[i].constant) return false;
            bool quoted=take('"');
            const char* start=p;
            Token name=token();
            if (name.n<2 || name.n>=sizeof(a.rela_name)-5 || *name.s!='.' ||
                name.is(".text") || name.is(".symtab") || name.is(".strtab") ||
                name.is(".bss") || name.is(".export_symbol") ||
                (quoted && (name.s!=start || p==end || *p++!='"')) ||
                !take(',') || !take('"')) return false;
            start=p;
            Token flags=token();
            if (nested) {
                unsigned attr=flags.is("ax") ? 6 : flags.is("a") ? 2 : 0;
                if (!attr || flags.s!=start || p==end || *p++!='"' ||
                    (take(',') && (!take('%') || !word("progbits"))) ||
                    name.is(a.rela_name+5) || name.is(".altinstructions")) return false;
                if (a.nested_flags) {
                    if (a.nested_flags!=attr || !name.is(a.nested_name+5)) return false;
                } else {
                    a.nested_flags=attr;
                    a.nested.first=a.nsym;
                    a.nested.alignment=attr==6 ? 4 : 1;
                    for (unsigned i=0; i<5; ++i) a.nested_name[i]=".rela"[i];
                    for (unsigned i=0; i<name.n; ++i) a.nested_name[5+i]=name.s[i];
                }
                a.enter(Plan::Nested,a.nested);
                return true;
            }
            a.section_flags=flags.is("ax") ? 6 : flags.is("aw") ? 3 : flags.is("a") ? 2 : 0;
            if (!a.section_flags || (!a.pushed && a.section_flags!=6) ||
                flags.s!=start || p==end || *p++!='"') return false;
            if (take(',')) {
                if (take('@')) {
                    if (!word("note") || a.section_flags!=2 || !a.pushed) return false;
                    a.note=true;
                } else if (!take('%') || !word("progbits")) return false;
            }
            if (a.data_prefix && (!a.pushed || a.section_flags!=2 || name.is(".data"))) return false;
            for (unsigned i=0; i<5; ++i) a.rela_name[i]=".rela"[i];
            for (unsigned i=0; i<name.n; ++i) a.rela_name[5+i]=name.s[i];
            a.alignment=a.section_flags==6 ? 4 : 1;
            return true;
        }
        if (op.is(".popsection")) {
            if (a.stream==Plan::Nested) return a.close_nested();
            if (!a.pushed || a.popped || !a.count) return false;
            if (a.nested_flags) {
                if (a.nliterals) return false;
                a.resumed.first=a.nsym;
                a.resumed.alignment=4;
                a.enter(Plan::Resumed,a.resumed);
            }
            a.popped=true;
            return true;
        }
        if (op.is(".text")) return !a.section_flags;
        if (op.is(".section")) {
            if (a.section_flags || !word(".text")) return false;
            if (!take(',')) return true;
            spaces();
            if (end-p<4 || !dev_streq_cstr(p,4,"\"ax\"")) return false;
            p+=4;
            return !take(',') || (take('%') && word("progbits"));
        }
        if (op.is(".arch_extension")) {
            if (word("crypto")) a.crypto=a.sha2=true;
            else if (word("nocrypto")) a.crypto=a.sha2=false;
            else if (word("aes")) a.crypto=true;
            else if (word("noaes")) a.crypto=false;
            else if (word("sha2")) a.sha2=true;
            else if (word("nosha2")) a.sha2=a.sha3=false;
            else if (word("sha3")) a.sha2=a.sha3=true;
            else if (word("nosha3")) a.sha3=false;
            else if (word("lse")) a.lse=true;
            else if (word("nolse")) a.lse=false;
            else if (word("mops")) a.mops=true;
            else if (word("nomops")) a.mops=false;
            else if (word("memtag")) a.memtag=true;
            else if (word("nomemtag")) a.memtag=false;
            else return false;
            return true;
        }
        if (op.is(".arch") || op.is(".cpu")) {
            bool v85=false;
            if (op.is(".arch")) {
                v85=word("armv8.5");
                if ((!v85 && !word("armv8")) || !take('-') || !word("a")) return false;
            } else if (!word("generic")) return false;
            a.crc=a.lse=v85;
            a.mops=a.memtag=a.crypto=a.sha2=a.sha3=false;
            while (take('+')) {
                if (word("crc")) a.crc=true;
                else if (word("lse")) a.lse=true;
                else if (word("memtag")) a.memtag=true;
                else if (word("crypto")) a.crypto=a.sha2=true;
                else if (word("aes")) a.crypto=true;
                else if (word("sha2")) a.sha2=true;
                else if (word("sha3")) a.sha2=a.sha3=true;
                else return false;
            }
            return true;
        }
        if (op.is(".balign") || op.is(".p2align") || op.is(".align")) {
            unsigned align;
            bool paren=take('(');
            if (!integer(align) || (paren && !take(')'))) return false;
            if (!op.is(".balign")) {
                if (align>(a.sections.count ? 16u : 12u)) return false;
                align=1u<<align;
            }
            if (!align || align>(a.sections.count ? 65536u : 4096u) || (align&(align-1))) return false;
            if (align>a.alignment) a.alignment=align;
            // Align a partial data word with zeroes before emitting whole
            // words of section-specific padding. Storage is zero-initialized.
            if (a.sections.partial) {
                unsigned tail=(a.sections.partial+align-1)&~(align-1);
                if (tail<4) { a.sections.partial=tail; return true; }
                a.sections.partial=0;
                ++a.count;
            }
            unsigned flags=a.stream==Plan::Nested ? a.nested_flags :
                           a.stream==Plan::Resumed ? 6 : a.section_flags;
            if (a.sections.count) flags=a.sections.items[a.stream].flags;
            unsigned fill=!flags || flags==6 ? 0xd503201f : 0;
            while ((4*a.count)&(align-1)) if (!a.emit(fill)) return false;
            return true;
        }
        Token name=token();
        if (name.numeric()) return false;
        // An unused external declaration creates no ELF symbol. References
        // create their own undefined symbols in order of first use.
        if (op.is(".extern")) return name.n && *name.s!='.';
        if (op.is(".unreq")) {
            for (unsigned i=0; i<a.nalias; ++i) if (name.is(a.aliases[i].name)) {
                --a.nalias;
                if (i!=a.nalias) a.aliases[i]=a.aliases[a.nalias];
                return true;
            }
            return false;
        }
        if (op.is(".global") || op.is(".globl") || op.is(".weak")) {
            auto* s=a.symbol(name,true);
            if (!s || name.local() || s->constant || s->weak) return false;
            if (op.is(".weak")) {
                if (s->declared || s->function) return false;
                s->weak=true;
            }
            s->declared=s->global=true;
            return true;
        }
        if (op.is(".set") || op.is(".equ")) {
            if (a.sections.count && name.local()) {
                bool handled;
                if (!assignment(name,handled)) return false;
                if (handled) return true;
            }
            auto* s=a.symbol(name,true);
            if (!s || !take(',')) return false;
            if (!name.local() && s->declared) {
                if (!op.is(".set") || s->defined) return false;
                auto* target=a.symbol(token(),false);
                if (!target || !target->global || !target->defined || !target->function || target->weak)
                    return false;
                s->section=target->section;
                s->alias=true;
                s->alias_of=target->alias ? target->alias_of : unsigned(target-a.symbols);
                s->value=target->value;
                s->defined=s->function=true;
                return true;
            }
            uint64_t value;
            if (!name.local()) {
                if (s->global || s->function || s->object || s->weak ||
                    !expression(value)) return false;
                s->named_label=true;
            } else if (word(".")) {
                if (a.secondary || s->defined || !take('-')) return false;
                auto* start=a.symbol(token(),false);
                if (!start || !start->defined || start->constant || start->section!=a.stream) return false;
                value=4*a.count-start->value;
            } else {
                Cursor probe=*this;
                Token rhs=probe.token();
                if (op.is(".set") && rhs.local() && probe.done()) {
                    auto* target=a.symbol(rhs,false);
                    if (!target || !target->defined || target==s || target->metadata || target->rodata)
                        return false;
                    if (!target->constant) {
                        if (s->defined) return false;
                        s->section=target->section;
                        s->secondary=target->secondary;
                        s->value=target->value;
                        s->defined=true;
                        p=end;
                        return true;
                    }
                }
                if (!expression(value)) return false;
            }
            if (s->defined && (!s->constant || (!op.is(".set") && value!=s->absolute))) return false;
            s->absolute=value;
            s->value=unsigned(value);
            s->constant=s->defined=true;
            return true;
        }
        auto* s=a.symbol(name,op.is(".type"));
        if (!s || s->weak || s->alias || s->constant) return false;
        if (op.is(".type")) {
            if (!s->global && !name.local()) s->named_label=true;
            take(',');
            if (word("STT_NOTYPE")) return !s->function;
            bool elf=take('%');
            if (elf ? word("function") : word("STT_FUNC")) {
                if (s->object) return false;
                s->function=true;
                return true;
            }
            if (!elf || !name.local() || s->function || !word("object")) return false;
            s->object=true;
            return true;
        }
        if (!op.is(".size") || (!s->global && !s->named_label && !s->object) ||
            !s->defined || s->sized || s->section!=a.stream || !take(',')) return false;
        s->sized=true;
        if (word(".")) {
            if (!take('-') || !token().is(s->name)) return false;
            s->size=4*a.count-s->value;
        } else {
            auto* size=a.symbol(token(),false);
            if (!size || !size->constant || size->absolute>UINT32_MAX) return false;
            s->size=size->value;
        }
        return true;
    }
    // Consume a complete export at top level. No instruction, arbitrary data
    // directive or nested section switch can occur inside the record.
    __device__ bool export_next(Cursor& src, unsigned& line) {
        while (src.p<src.end) {
            a.line=line;
            static_cast<Cursor&>(*this)=src.next(line);
            if (!done()) return true;
        }
        return false;
    }
    __device__ bool export_string(Export& rec) {
        if (!take('"')) return false;
        while (p<end && *p!='"') {
            if (*p<32 || *p>126 || *p=='\\' || rec.size>=sizeof(rec.data)-1) return false;
            rec.data[rec.size++]=*p++;
        }
        if (p==end || rec.size==sizeof(rec.data)) return false;
        ++p;
        rec.data[rec.size++]=0;
        return true;
    }
    __device__ bool export_record(Cursor& src, unsigned& line) {
        if (a.nexport==max_exports || !literal("\".export_symbol\"") || !take(',') ||
            !literal("\"a\"") || !done() || !export_next(src,line)) return false;
        Token label=token();
        constexpr unsigned prefix=sizeof("__export_symbol_")-1;
        if (label.n<=prefix || !dev_streq_cstr(label.s,prefix,"__export_symbol_") ||
            !take(':') || a.symbol(label,false)) return false;
        auto* target=a.symbol({label.s+prefix,label.n-prefix},false);
        if (!target || !target->global || !target->defined || !target->function) return false;
        auto* local=a.symbol(label,true);
        if (!local) return false;
        local->export_label=true;
        auto& rec=a.exports[a.nexport];
        rec.label=unsigned(local-a.symbols);
        rec.target=unsigned(target-a.symbols);
        rec.offset=a.export_size;
        if (done() && !export_next(src,line)) return false;
        if (!word(".asciz") || !export_string(rec) || !done() || !export_next(src,line)) return false;
        bool ascii=word(".ascii");
        if ((!ascii && !word(".asciz")) || !export_string(rec) ||
            (ascii && !literal("\"\\0\"")) || !done()) return false;
        if (!export_next(src,line) || !word(".balign") || !word("8") || !done() ||
            !export_next(src,line) || !word(".quad") || !word(target->name) || !done() ||
            !export_next(src,line) || !word(".previous") || !done()) return false;
        rec.size=(rec.size+7)&~7u;
        a.export_size+=rec.size+8;
        ++a.nexport;
        return true;
    }
    __device__ unsigned macro_bucket(Token name) const {
        return fnv1a_hash(name.s,name.n)%Plan::macro_buckets;
    }
    __device__ Macro* lookup(Token name) {
        if (!a.nmacro || !name.n || name.numeric() || *name.s=='.') return nullptr;
        for (unsigned i=a.macro_heads[macro_bucket(name)]; i; i=a.macro_previous[i-1]) {
            auto& m=a.macros[i-1];
            if (dev_streq(name.s,name.n,m.name.s,m.name.n)) return &m;
        }
        return nullptr;
    }
    __device__ bool simple(Token op) {
        if (!op.n) return false;
        if (a.data_only()) {
            if (!a.section_flags) return op.is(".pushsection") && directive(op);
            return data_record(op);
        }
        if (a.roactive) {
            if (op.is(".previous") || op.is(".text")) {
                if (!a.rosize) return false;
                a.roactive=false;
                return true;
            }
            if (op.is(".set") || op.is(".equ")) {
                Cursor args=*this;
                if (!args.token().local() || !args.take(',') || args.word(".")) return false;
                return directive(op);
            }
            return read_only(op);
        }
        if (a.alt_field) return alternative_field(op);
        if (a.except_field) return exception_field(op);
        if (*op.s=='.') return directive(op);
        if (word(".req")) {
            Reg r{},old;
            if (op.n>=sizeof(a.aliases[0].name) || op.numeric() ||
                a.nalias==sizeof(a.aliases)/sizeof(a.aliases[0])) return false;
            Cursor probe=*this;
            char kind=vector_class(probe.token(),r.id);
            if (kind) p=probe.p;
            else if (!reg(r)) return false;
            if (builtin_reg(op,old))
                return !kind && old.id==r.id && old.bits==r.bits && old.sp==r.sp;
            if (vector_class(op,old.id)) return false;
            for (unsigned i=0; i<a.nalias; ++i) if (op.is(a.aliases[i].name)) return false;
            auto& alias=a.aliases[a.nalias++];
            for (unsigned i=0; i<op.n; ++i) alias.name[i]=op.s[i];
            alias.name[op.n]=0;
            alias.reg=r;
            alias.vector_class=kind;
            return true;
        }
        return a.map_text(false) && instruction(op);
    }
    __device__ bool statement(Token& op) {
        if (done()) return true;
        if (a.popped && !a.data_only() && a.stream!=Plan::Resumed) return false;
        op=token();
        if (!op.n || (a.pool_offset && !op.is(".popsection"))) return false;
        if (take(':')) {
            if (!label(op)) return false;
            op=token();
            if (!op.n && !done()) return false;
        }
        return true;
    }
    // A false outer condition suppresses evaluation of inner expressions.
    // Still track the structure, including .elseif after a matched branch.
    __device__ bool conditional(Conditional& c, bool& skip) {
        Cursor probe=*this;
        Token op=probe.token();
        // LLVM only parses a label before a conditional in an active arm.
        if (!c.inactive && op.n && probe.take(':')) {
            Token control=probe.token();
            if (control.n<3 || !dev_streq_cstr(control.s,3,".if")) {
                skip=c.inactive!=0;
                return true;
            }
            if (!label(op)) return false;
            op=control;
        }
        skip=true;
        bool more=op.is(".elseif");
        if (op.is(".else") || op.is(".endif") || more) {
            if (!c.nesting) return false;
            unsigned bit=1u<<(c.nesting-1);
            if (!more && !probe.done()) return false;
            if (op.is(".endif")) {
                --c.nesting;
                c.matched&=~bit;
                c.seen_else&=~bit;
                c.inactive&=~bit;
                return true;
            }
            if (c.seen_else&bit) return false;
            if (!more) c.seen_else|=bit;
            c.inactive&=~bit;
            if (c.inactive || (c.matched&bit)) {
                c.inactive|=bit;
                return true;
            }
            if (!more) return true;
        } else if (op.is(".if") || op.is(".ifeq") || op.is(".ifne") || op.is(".ifb") || op.is(".ifnb") ||
                   op.is(".ifc") || op.is(".ifnc") || op.is(".ifdef") || op.is(".ifndef")) {
            if (c.nesting==32) return false;
            ++c.nesting;
            if (c.inactive) return true;
        } else {
            if (op.n>=3 && dev_streq_cstr(op.s,3,".if")) return false;
            skip=c.inactive!=0;
            return true;
        }
        unsigned bit=1u<<(c.nesting-1);
        bool selected;
        if (op.is(".ifc") || op.is(".ifnc")) {
            Token left=probe.token();
            if (!probe.take(',')) return false;
            Token right=probe.token();
            if (!probe.done()) return false;
            selected=dev_streq(left.s,left.n,right.s,right.n)==op.is(".ifc");
        } else if (op.is(".ifdef") || op.is(".ifndef")) {
            Token name=probe.token();
            if (!name.n || name.numeric() || !probe.done()) return false;
            auto* symbol=a.symbol(name,false);
            selected=bool(symbol && symbol->defined)==op.is(".ifdef");
        } else if (op.is(".if") || op.is(".ifeq") || op.is(".ifne") || more) {
            static_cast<Cursor&>(*this)=probe;
            uint64_t v;
            if (!expression(v) || !done()) return false;
            selected=(v==0)==op.is(".ifeq");
        } else selected=probe.done()==op.is(".ifb");
        if (selected) c.matched|=bit;
        else c.inactive|=bit;
        return true;
    }
    // Iterative expansion keeps the device stack bounded. Only original
    // source may define macros, so the table never points into scratch.
    __device__ bool expand() {
        unsigned depth=1, ignored=0, steps=0;
        while (depth) {
            auto& frame=a.frames[depth-1];
            if (frame.body.p==frame.body.end) {
                if (frame.nesting) return false;
                if (frame.remaining) {
                    --frame.remaining;
                    frame.body.p=frame.repeat_start;
                    continue;
                }
                if (frame.repeat_args.p && !frame.repeat_args.done()) {
                    if (!frame.next_iteration()) return false;
                    continue;
                }
                --depth;
                continue;
            }
            if (++steps>max_expanded_statements) return false;
            Cursor stmt=frame.body.next(ignored), probe=stmt;
            // An inactive .irp body has no bindings for its loop variable.
            // Keep tracking conditional nesting until an arm can be taken.
            if (frame.inactive && !probe.word(".elseif")) static_cast<Cursor&>(*this)=stmt;
            else if (!frame.substitute(stmt,*this)) return false;
            bool skip;
            if (!conditional(frame,skip)) return false;
            if (skip) continue;
            Token op{};
            if (!statement(op)) return false;
            if (!op.n) continue;
            if (op.is(".irp")) {
                if (depth==max_depth || !a.frames[depth].repeat(frame,*this)) return false;
                ++depth;
                continue;
            }
            if (op.is(".rept")) {
                if (!done() && is_digit_ch(*p)) {
                    unsigned times;
                    if (depth==max_depth || !integer(times) || !times || !done() ||
                        !a.frames[depth].repeat(frame,*this,times)) return false;
                    ++depth;
                    continue;
                }
                // A one-instruction NOP body, sized by an earlier label range.
                unsigned length, divisor;
                if (a.data_only() || a.roalign || a.alt_field || a.except_field || !difference(length) || !take('/') || !integer(divisor) ||
                    !divisor || length%divisor || !done()) return false;
                Cursor body=frame.body.next(ignored), close=frame.body.next(ignored);
                Token item=body.token();
                if (!item.is("nop") || lookup(item) || !body.done() ||
                    !close.word(".endr") || !close.done()) return false;
                for (unsigned i=0; i<length/divisor; ++i) if (!a.emit(0xd503201f)) return false;
                continue;
            }
            if (auto* macro=lookup(op)) {
                if (depth==max_depth || !a.frames[depth].bind(*macro,*this,a.invocations++)) return false;
                ++depth;
            } else if (!simple(op) || !done()) return false;
        }
        return true;
    }
    __device__ bool block(Token op, Cursor& src, unsigned& line) {
        bool repeat=op.is(".irp");
        Token name=token();
        if (!name.n || name.numeric() || *name.s=='.') return false;
        Cursor args{p,end}, body{src.p,src.p};
        for (;;) {
            if (src.p==src.end) return false;
            body.end=src.p;
            Cursor stmt=src.next(line);
            if (stmt.word(repeat ? ".endr" : ".endm")) {
                if (!stmt.done()) return false;
                break;
            }
            if (stmt.word(".macro") || (repeat && stmt.word(".irp"))) return false;
        }
        if (!repeat) {
            if (a.nmacro==max_macros || lookup(name) || !a.frames[0].parameters(args)) return false;
            auto& head=a.macro_heads[macro_bucket(name)];
            a.macro_previous[a.nmacro]=head;
            a.macros[a.nmacro++]={name,args,body};
            head=a.nmacro;
            return true;
        }
        // All .irp substitutions see the serial at the start of the
        // block, even when an earlier iteration invokes another macro.
        unsigned count=0, serial=a.invocations;
        do {
            if (!args.take(',') || ++count>64) return false;
            auto& frame=a.frames[0];
            frame.body=body;
            frame.invocation=serial;
            frame.repeat_args={};
            frame.nesting=frame.inactive=frame.seen_else=frame.matched=0;
            frame.count=1;
            frame.names[0]=name;
            frame.values[0]=args.token();
            if (!frame.values[0].n || !expand()) return false;
        } while (!args.done());
        return true;
    }
    __device__ bool parse(Cursor src, unsigned line=1) {
        Conditional top{};
        if (!a.alignment) a.alignment=4;
        const char* start=src.p;
        while (src.p<src.end) {
            a.line=line;
            bool newline=src.p==start || src.p[-1]=='\n';
            static_cast<Cursor&>(*this)=src.next(line);
            // GAS accepts a full-line '#' comment in preprocessed assembly.
            spaces();
            if (newline && end-p>=2 && *p=='#' && (p[1]==' ' || p[1]=='\t')) {
                if (line==a.line) {
                    while (src.p<src.end && *src.p!='\n') ++src.p;
                    if (src.p<src.end) { ++src.p; ++line; }
                }
                continue;
            }
            bool skip;
            if (!conditional(top,skip)) return false;
            if (skip) continue;
            Token op{};
            if (!statement(op)) return false;
            if (!op.n) continue;
            Cursor section=*this;
            if (op.is(".section") && section.literal("\".export_symbol\"")) {
                if (a.data_only() || a.roalign || a.alt_field || a.except_field || a.secondary ||
                    a.nested_flags || a.section_flags || !export_record(src,line)) return false;
                continue;
            }
            if (a.roactive && op.is(".rept")) {
                // Reuse the bounded expansion loop so each iteration reads
                // the updated local constants from the preceding iteration.
                unsigned times;
                if (!integer(times) || !times || times>sizeof(a.rodata) || !done()) return false;
                auto& frame=a.frames[0];
                frame.count=frame.nesting=frame.inactive=frame.seen_else=frame.matched=0;
                frame.repeat_args={};
                frame.body.p=frame.repeat_start=src.p;
                frame.remaining=times-1;
                frame.invocation=a.invocations;
                for (;;) {
                    if (src.p==src.end) return false;
                    frame.body.end=src.p;
                    Cursor stmt=src.next(line);
                    if (stmt.word(".endr")) {
                        if (!stmt.done()) return false;
                        break;
                    }
                    if (stmt.word(".rept") || stmt.word(".irp") || stmt.word(".macro")) return false;
                }
                if (!expand() || !a.roactive) return false;
            } else if (op.is(".macro") || op.is(".irp")) {
                if (!block(op,src,line)) return false;
            } else if (auto* macro=lookup(op)) {
                if (!a.frames[0].bind(*macro,*this,a.invocations++) || !expand()) return false;
            } else if (!simple(op) || !done()) return false;
        }
        return !top.nesting && (!a.pushed || a.popped) && a.resolve();
    }
};

#include "gpu_a64_asm_multisection.cuh"

// LLVM's AArch64 ET_REL layout. .L and numeric labels have already been
// resolved. Global B/BL targets retain JUMP26/CALL26 relocations.
__device__ inline unsigned layout(Plan& a, uint8_t* dst, unsigned cap) {
    if (a.sections.count) return layout_sections(a,dst,cap);
    auto& names=a.names;
    unsigned str=names.add(".strtab"), text=names.add(".text"), sym=names.add(".symtab");
    unsigned data=a.data_prefix ? names.add(".data") : 0;
    uint16_t codeidx=a.data_prefix ? 4 : a.section_flags ? 3 : 2;
    unsigned code_name=a.section_flags ? names.add(a.rela_name+5) : text;
    bool just_data=a.data_only() || (a.nmapping==1 && a.mappings[0].data);
    unsigned mapping=names.add(just_data ? "$d" : "$x");
    unsigned rela=a.nrel ? names.add(a.section_flags ? a.rela_name : ".rela.text") : 0;
    unsigned altidx=codeidx+(a.nrel ? 2 : 1);
    unsigned exceptidx=altidx+(a.nalt ? 2 : 0);
    unsigned expidx=exceptidx+(a.nexcept ? 2 : 0);
    unsigned roidx=expidx+(a.nexport ? 2 : 0);
    uint16_t nestedidx=uint16_t(roidx+unsigned(a.rosize!=0));
    unsigned symidx=nestedidx+unsigned(a.nested_flags!=0)+unsigned(a.nested_rels!=0);
    unsigned nestedname=a.nested_flags ? names.add(a.nested_name+5) : 0;
    unsigned nestedrela=a.nested_rels ? names.add(a.nested_name) : 0;
    auto section_index=[&](const Symbol& s) -> uint16_t {
        if (s.constant) return 0xfff1; // SHN_ABS
        return s.rodata ? roidx : s.section==Plan::Nested ? nestedidx : s.section==Plan::Resumed ? 2 : codeidx;
    };
    unsigned roname=a.rosize ? names.add(a.bug_table ? ".rodata.str" : ".rodata") : 0;
    unsigned alt=0, altrela=0;
    if (a.nalt) {
        alt=names.add(".altinstructions");
        altrela=names.add(".rela.altinstructions");
    }
    unsigned except=0, exceptrela=0;
    if (a.nexcept) {
        except=names.add(a.bug_table ? "__bug_table" : a.kvm_exceptions ? "__kvm_ex_table" : "__ex_table");
        exceptrela=names.add(a.bug_table ? ".rela__bug_table" :
                             a.kvm_exceptions ? ".rela__kvm_ex_table" : ".rela__ex_table");
    }
    unsigned pairs=a.nalt+a.nexcept;
    bool need_data=a.nmapping>1 || pairs || a.nexport || a.romapped || a.pool_offset || a.nested_pool;
    unsigned data_mapping=just_data ? mapping : need_data ? names.add("$d") : 0;
    unsigned exp=0, exprela=0;
    if (a.nexport) {
        exp=names.add(".export_symbol");
        exprela=names.add(".rela.export_symbol");
    }
    unsigned first_local=names.count;
    for (unsigned i=0; i<a.nsym; ++i)
        if (a.symbols[i].named_label && !a.symbols[i].global) names.add(a.symbols[i].name);
    unsigned first_export=names.count;
    for (unsigned i=0; i<a.nexport; ++i) names.add(a.symbols[a.exports[i].label].name);
    unsigned nlocal=(a.nexport ? 3+a.nexport : 2)+(first_export-first_local)
                    +unsigned(pairs!=0)+unsigned(a.nalt!=0)+unsigned(a.nexcept!=0)
                    +unsigned(a.roreferenced)+unsigned(a.romapped)+unsigned(a.pool_offset!=0)
                    +unsigned(a.nested_flags!=0)+unsigned(a.nested_referenced)
                    +unsigned(a.resumed.count!=0)+unsigned(a.nested_pool!=0);
    if (a.nmapping) nlocal+=a.nmapping-1;
    unsigned first_global=names.count, nsyms=nlocal;
    for (unsigned i=0; i<a.nsym; ++i) {
        auto& s=a.symbols[i];
        if (!s.global) continue;
        s.index=nsyms++;
        names.add(s.name);
    }
    unsigned textalign=a.resumed.count ? a.resumed.alignment : 4;
    unsigned textbase=(64+textalign-1)&~(textalign-1);
    unsigned base=(textbase+a.resumed.count*4+a.alignment-1)&~(a.alignment-1);
    unsigned altoff=base+a.count*4, altsize=a.nalt*12;
    unsigned exceptalign=a.kvm_exceptions ? 8 : 4, stride=a.kvm_exceptions ? 8 : 12;
    unsigned exceptoff=(altoff+altsize+exceptalign-1)&~(exceptalign-1);
    unsigned exceptsize=a.nexcept*stride;
    unsigned expoff=(exceptoff+exceptsize+7)&~7u;
    unsigned rooff=a.bug_table ? exceptoff+exceptsize :
                   a.rosize ? (altoff+a.roalign-1)&~(a.roalign-1) : expoff+a.export_size;
    unsigned nestedoff=a.nested_flags ? (exceptoff+exceptsize+a.nested.alignment-1)&~(a.nested.alignment-1) :
                                        rooff+a.rosize;
    unsigned symoff=(nestedoff+4*a.nested.count+7)&~7u, symsize=nsyms*sizeof(Elf64_Sym_Dev);
    unsigned reloff=symoff+symsize, relsize=a.nrel*sizeof(Elf64_Rela_Dev);
    unsigned altreloff=reloff+relsize, altrelsize=a.nalt*2*sizeof(Elf64_Rela_Dev);
    unsigned exceptreloff=altreloff+altrelsize, exceptrelsize=a.nexcept*2*sizeof(Elf64_Rela_Dev);
    unsigned expreloff=exceptreloff+exceptrelsize, exprelsize=a.nexport*sizeof(Elf64_Rela_Dev);
    unsigned nestedreloff=expreloff+exprelsize, nestedrelsize=a.nested_rels*sizeof(Elf64_Rela_Dev);
    unsigned stroff=nestedreloff+nestedrelsize;
    if (stroff>=cap) return 0;
    unsigned len=names.write((char*)dst+stroff,cap-stroff,0,names.count,true);
    unsigned shoff=(stroff+len+7)&~7u, length=shoff+(symidx+1)*sizeof(Elf64_Shdr_Dev);
    if (!len || length>cap) return 0;
    auto* hdr=(Elf64_Ehdr_Dev*)dst;
    *hdr={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,uint16_t(symidx+1),1};
    auto* sec=(Elf64_Shdr_Dev*)(dst+shoff);
    sec[1]={names.offset[str],3,0,0,stroff,len,0,0,1,0};
    if (a.section_flags) sec[2]={names.offset[text],1,6,0,textbase,a.resumed.count*4,0,0,textalign,0};
    if (a.nested_flags) {
        sec[nestedidx]={names.offset[nestedname],1,a.nested_flags,0,nestedoff,
                        a.nested.count*4,0,0,a.nested.alignment,0};
        if (a.nested_rels)
            sec[nestedidx+1]={names.offset[nestedrela],4,0x40,0,nestedreloff,nestedrelsize,
                              symidx,nestedidx,8,sizeof(Elf64_Rela_Dev)};
        for (unsigned i=0; i<a.nested.count; ++i)
            ((uint32_t*)(dst+nestedoff))[i]=a.nested.words[i];
        for (unsigned i=0; i<a.resumed.count; ++i)
            ((uint32_t*)(dst+textbase))[i]=a.resumed.words[i];
    }
    if (a.data_prefix) sec[3]={names.offset[data],1,3,0,64,0,0,0,1,0};
    sec[codeidx]={names.offset[code_name],a.note ? 7u : 1u,a.section_flags ? a.section_flags : 6,0,
                  base,4*a.count,0,0,a.alignment,0};
    if (a.nrel) sec[codeidx+1]={names.offset[rela],4,0x40,0,reloff,relsize,symidx,codeidx,
                                8,sizeof(Elf64_Rela_Dev)};
    if (a.nalt) {
        sec[altidx]={names.offset[alt],1,2,0,altoff,altsize,0,0,1,0};
        sec[altidx+1]={names.offset[altrela],4,0x40,0,altreloff,altrelsize,
                       symidx,altidx,8,sizeof(Elf64_Rela_Dev)};
    }
    if (a.nexcept) {
        sec[exceptidx]={names.offset[except],1,a.bug_table ? 3u : 2u,0,exceptoff,exceptsize,0,0,exceptalign,0};
        sec[exceptidx+1]={names.offset[exceptrela],4,0x40,0,exceptreloff,exceptrelsize,
                          symidx,exceptidx,8,sizeof(Elf64_Rela_Dev)};
    }
    if (a.nexport) {
        sec[expidx]={names.offset[exp],1,2,0,expoff,a.export_size,0,0,8,0};
        sec[expidx+1]={names.offset[exprela],4,0x40,0,expreloff,exprelsize,
                       symidx,expidx,8,sizeof(Elf64_Rela_Dev)};
    }
    if (a.rosize) {
        sec[roidx]={names.offset[roname],1,a.bug_table ? 0x32u : 2u,0,rooff,
                    a.rosize,0,0,a.roalign,a.bug_table ? 1u : 0u};
        for (unsigned i=0; i<a.rosize; ++i) dst[rooff+i]=a.rodata[i];
    }
    sec[symidx]={names.offset[sym],2,0,0,symoff,symsize,1,nlocal,8,sizeof(Elf64_Sym_Dev)};
    auto* tab=(Elf64_Sym_Dev*)(dst+symoff);
    // LLVM inserts $x when the first instruction is encountered.
    unsigned local=1;
    if (pairs) tab[local++]={0,3,0,codeidx,0,0}; // STT_SECTION
    unsigned rosym=0, nestedsym=0, next_mapping=0;
    auto insert_mappings=[&](unsigned i) {
        if (!a.nmapping && !i) tab[local++]={names.offset[mapping],0,0,codeidx,0,0};
        while (next_mapping<a.nmapping && a.mappings[next_mapping].mark==i) {
            auto& m=a.mappings[next_mapping++];
            tab[local++]={names.offset[m.data ? data_mapping : mapping],0,0,codeidx,m.offset,0};
        }
    };
    for (unsigned i=0; i<=a.nsym; ++i) {
        // The metadata sections may appear between named text labels.
        bool alt_here=a.nalt && i==a.alt_first, except_here=a.nexcept && i==a.except_first;
        bool nested_here=a.nested_flags && i==a.nested.first;
        bool named=i<a.nsym && a.symbols[i].named_label && !a.symbols[i].global;
        bool ro_here=!a.bug_table && a.rosize && i==a.ro_start;
        if (!a.ro_before_text) insert_mappings(i);
        if (ro_here && a.roreferenced) {
            rosym=local;
            tab[local++]={0,3,0,uint16_t(roidx),0,0};
        }
        if (!a.bug_table && a.romapped && i==a.ro_mark)
            tab[local++]={names.offset[data_mapping],0,0,uint16_t(roidx),a.rofirst,0};
        if (a.ro_before_text) insert_mappings(i);
        if (alt_here) tab[local++]={names.offset[data_mapping],0,0,uint16_t(altidx),0,0};
        if (except_here) tab[local++]={names.offset[data_mapping],0,0,uint16_t(exceptidx),0,0};
        if (except_here && a.bug_table) {
            rosym=local;
            tab[local++]={0,3,0,uint16_t(roidx),0,0};
            tab[local++]={names.offset[data_mapping],0,0,uint16_t(roidx),0,0};
        }
        if (nested_here) {
            if (a.nested_referenced) {
                nestedsym=local;
                tab[local++]={0,3,0,nestedidx,0,0};
            }
            tab[local++]={names.offset[mapping],0,0,nestedidx,0,0};
        }
        if (a.nested_pool && i==a.nested_end)
            tab[local++]={names.offset[data_mapping],0,0,nestedidx,a.nested_pool,0};
        if (a.resumed.count && i==a.resumed.first)
            tab[local++]={names.offset[mapping],0,0,2,0,0};
        if (!named) continue;
        auto& s=a.symbols[i];
        tab[local++]={names.offset[first_local++],uint8_t(s.function ? 2 : 0),0,section_index(s),
                      s.constant ? s.absolute : s.value,s.size};
    }
    if (a.pool_offset) tab[local++]={names.offset[data_mapping],0,0,codeidx,a.pool_offset,0};
    // Relocation offsets are relative to the beginning of each table.
    auto* pairrel=(Elf64_Rela_Dev*)(dst+altreloff);
    for (unsigned i=0; i<pairs; ++i) {
        auto& rec=i<a.nalt ? a.alternatives[i] : a.exceptions[i-a.nalt];
        unsigned offset=i<a.nalt ? 12*i : stride*(i-a.nalt);
        if (i<a.nalt || !a.kvm_exceptions) {
            uint8_t* out=dst+(i<a.nalt ? altoff : exceptoff)+offset;
            for (unsigned j=0; j<4; ++j) out[8+j]=uint8_t(rec.data>>(8*j));
        }
        for (unsigned j=0; j<2; ++j) {
            auto& start=a.symbols[rec.start[j]];
            // PREL32 targets .text plus an offset or an external callback.
            unsigned index=start.global ? start.index : start.rodata ? rosym : 1;
            pairrel[2*i+j]={offset+4*j,(uint64_t(index)<<32)|261,start.value};
        }
    }
    // The first export label precedes the section's single $d mapping symbol.
    auto* exprel=(Elf64_Rela_Dev*)(dst+expreloff);
    for (unsigned i=0; i<a.nexport; ++i) {
        auto& rec=a.exports[i];
        tab[local++]={names.offset[first_export+i],0,0,uint16_t(expidx),rec.offset,0};
        if (!i) tab[local++]={names.offset[data_mapping],0,0,uint16_t(expidx),0,0};
        for (unsigned j=0; j<rec.size; ++j) dst[expoff+rec.offset+j]=rec.data[j];
        // R_AARCH64_ABS64 refers to the named export, including weak aliases.
        exprel[i]={rec.offset+rec.size,(uint64_t(a.symbols[rec.target].index)<<32)|257,0};
    }
    for (unsigned i=0; i<a.nsym; ++i) {
        auto& s=a.symbols[i];
        if (s.global) tab[s.index]={names.offset[first_global+s.index-nlocal],
            uint8_t(s.weak ? 34 : s.function ? 18 : 16),0,uint16_t(s.defined ? section_index(s) : 0),s.value,s.size};
    }
    auto* rel=(Elf64_Rela_Dev*)(dst+reloff);
    auto* nestedrel=(Elf64_Rela_Dev*)(dst+nestedreloff);
    // LLVM emits relocations in subsection order, independent of source order.
    for (unsigned pass=0; pass<(a.nsecondary ? 2u : 1u); ++pass) for (unsigned i=0; i<a.nfix; ++i) {
        auto& f=a.fix[i];
        if (f.secondary!=bool(pass)) continue;
        auto& s=a.symbols[f.target];
        if (!s.global && !s.rodata && f.section==s.section) continue;
        unsigned index=s.global ? s.index : s.rodata ? rosym : nestedsym;
        auto*& current=f.section==Plan::Nested ? nestedrel : rel;
        *current++={f.pc*4,(uint64_t(index)<<32)|f.relocation,
                    int64_t(s.global ? 0 : s.value)+f.addend};
    }
    for (unsigned i=0; i<a.count; ++i) ((uint32_t*)(dst+base))[i]=a.code[i];
    return length;
}
} // namespace a64_text_asm

#include "gpu_a64_vector_asm.cuh"
