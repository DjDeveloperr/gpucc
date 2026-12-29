// Exercise the device code using the test-only CUDA declarations in coff/.
#include "gpu_a64_exports.cuh"
#include <cassert>
#include <cctype>
#include <string>
#include <vector>
using namespace a64_exports;
using std::string;

// Tokenize just the subset needed by these synthetic fixtures.
struct Input {
    string source;
    std::vector<unsigned> offsets,lengths;
    std::vector<uint8_t> kinds;

    void append(const string& str) {
        unsigned i=source.size();
        source+=str;
        while (i<source.size()) {
            if (isspace((unsigned char)source[i])) { ++i; continue; }
            unsigned start=i;
            char c=source[i++];
            unsigned kind=TK_HASH;
            if (c=='"') {
                while (i<source.size()) {
                    char d=source[i++];
                    if (d=='"') break;
                    if (d=='\\' && i<source.size()) ++i;
                }
                kind=TK_STR;
            } else {
                if (is_ident_cont_ch(c)) {
                    kind=TK_IDENT;
                    while (i<source.size() && is_ident_cont_ch(source[i])) ++i;
                } else if (c=='=' && i<source.size() && source[i]=='=') ++i;
                static const struct { const char* word; unsigned kind; } tokens[]={
                    {"asm",TK_ASM},{"_Static_assert",TK_STATIC_ASSERT},{"sizeof",TK_SIZEOF},
                    {"__builtin_strlen",TK_BUILTIN_STRLEN},{"static",TK_STATIC},{"const",TK_CONST},
                    {"char",TK_CHAR_KW},{"__attribute__",TK_ATTRIBUTE},{"1",TK_INT},
                    {"(",TK_LPAREN},{")",TK_RPAREN},{"[",TK_LBRACK},{"]",TK_RBRACK},
                    {"-",TK_MINUS},{";",TK_SEMI},{",",TK_COMMA},{"=",TK_ASSIGN},{"==",TK_EQ}
                };
                for (auto tok:tokens)
                    if (source.compare(start,i-start,tok.word)==0) kind=tok.kind;
            }
            offsets.push_back(start);
            lengths.push_back(i-start);
            kinds.push_back(kind);
        }
    }
    TokenStreamSoA finish() {
        kinds.push_back(TK_EOF);
        offsets.push_back(source.size());
        lengths.push_back(1);
        source.push_back(0);
        TokenStreamSoA ts{};
        ts.d_kind=kinds.data();
        ts.d_src=source.data();
        ts.src_size=source.size();
        ts.d_off=offsets.data();
        ts.d_len=lengths.data();
        ts.total_tokens=kinds.size();
        return ts;
    }
};

static ParseScratch scratch;
static Table table;

static bool run(const TokenStreamSoA& ts, unsigned first=0, unsigned a=0, unsigned b=0) {
    scratch.gap_first=a; scratch.gap_end=b;
    scratch.nentry=scratch.ninfo=scratch.used=0;
    memset(scratch.slots,0,sizeof scratch.slots);
    bool ok=parse(ts,first,table,scratch);
    if (!ok) assert(!table.strings && !table.nentry && !table.ninfo);
    return ok;
}
static bool accepts(const string& text) {
    Input in;
    in.append(text);
    return run(in.finish());
}
static string read_span(Span s) {
    assert(s.off+s.len<scratch.used && !table.strings[s.off+s.len]);
    return string(table.strings+s.off,s.len);
}
static string changed(string text, const string& from, const string& to) {
    size_t pos=text.find(from);
    assert(pos!=string::npos);
    return text.replace(pos,from.size(),to);
}

static string pair_for(const string& name) {
    string text=R"C(asm(".section \"__ksymtab_strings\",\"aMS\",%progbits,1\n"
    "__kstrtab_@" ":\n.asciz \"@\"\n__kstrtabns_@:\n"
    ".asciz \"bus\x3a" "demo\"\n.previous\n"
    ".section \"___ksymtab+@\", \"a\"\n.balign 4\n__ksymtab_@:\n"
    ".long @- .\n.long __kstrtab_@- .\n.long __kstrtabns_@- .\n.previous\n");
    asm(".section \"___kflagstab+@\",\"a\"\n__flags_@:\n.byte 0xa5\n.previous\n");)C";
    for (size_t i; (i=text.find('@'))!=string::npos;) text.replace(i,1,name);
    return text;
}

int main() {
    string pair=pair_for("widget");
    string info=R"C(_Static_assert(sizeof("X\101") - 1 == __builtin_strlen("XA"),
        "MODULE_INFO(" "unit.tag" ", ...) contains embedded NUL byte");
        static const char item_1[] __attribute__((__used__))
        __attribute__((__section__(".modinfo"))) __attribute__((__aligned__(1)))
        = "unit.tag" "=" "X\x41";)C";
    string second=changed(changed(pair_for("_v2"),"bus\\x3a\" \"demo",""),"0xa5","0");
    string more=changed(info,"item_1","item_2");
    assert(accepts(pair+second+info+more));
    assert(table.nentry==2 && table.ninfo==2);
    assert(read_span(table.entries[0].name)=="widget" && table.entries[0].flags==165);
    assert(read_span(table.entries[0].ns)=="bus:demo");
    assert(read_span(table.entries[1].name)=="_v2" && !table.entries[1].flags);
    assert(read_span(table.entries[1].ns).empty());
    assert(read_span(table.info[0].name)=="item_1" && read_span(table.info[1].name)=="item_2");
    assert(read_span(table.info[0].value)=="unit.tag=XA");
    assert(accepts(pair) && !table.ninfo);
    assert(!accepts("") && !accepts(info) && !accepts(pair+pair));
    assert(!accepts(pair+info+info) && !accepts(pair+info+second));
    assert(!accepts(pair+changed(info,"item_1","widget")));
    for (auto label:{"__ksymtab_widget","__kstrtab_widget","__kstrtabns_widget","__flags_widget"}) {
        assert(!accepts(pair+changed(info,"item_1",label)));
        assert(!accepts(pair_for(label)+pair));
    }
    assert(!accepts(changed(pair,"bus",string(record_size,'a'))));
    assert(!accepts(pair.substr(0,pair.rfind("asm("))));
    assert(!accepts(pair+info.substr(0,info.size()-1)));
    assert(!accepts(pair+changed(info,"X\\x41","X\\0A")));
    assert(!accepts(pair+";") && !accepts(pair+info+"static") && !accepts(pair+"junk"+info));
    for (auto flag:{"256","0x100","0x","-1","01","0x00junk","1+1","1,2",""})
        assert(!accepts(changed(pair,"0xa5",flag)));
    for (auto word:{"aMS","%progbits,1","__kstrtab_widget",".asciz","__kstrtabns_widget",
                   ".previous","___ksymtab+widget",".balign 4","__ksymtab_widget",
                   ".long widget","__kstrtab_widget-","__kstrtabns_widget-","- .",
                   "___kflagstab+widget","__flags_widget",".byte"})
        assert(!accepts(changed(pair,word,string(word)+"x")));
    for (auto word:{"sizeof","__builtin_strlen","__used__","__section__",".modinfo","__aligned__",
                   "unit.tag","contains embedded NUL byte","X\\101","X\\x41","- 1","(1)"})
        assert(!accepts(pair+changed(info,word,string(word)+"x")));
    for (auto bad:{"\\0","\\x00","\\x","\\q","\\400","\\x100"})
        assert(!accepts(changed(pair,"bus",bad)));
    Input in;
    in.append("prefix;");
    unsigned first=in.kinds.size();
    in.append(pair);
    unsigned a=in.kinds.size();
    in.append("declaration;");
    unsigned b=in.kinds.size();
    in.append(info);
    TokenStreamSoA ts=in.finish();
    assert(run(ts,first,a,b) && table.nentry==1 && table.ninfo==1);
    assert(!run(ts,first) && !run(ts,first,a+1,b) && !run(ts,first,a,b+1));
    assert(!run(ts,first,b,a) && !run(ts,first,a,ts.total_tokens) && !run(ts,ts.total_tokens));
    for (unsigned i=first; i<ts.total_tokens; ++i) {
        if (i>=a && i<b) continue;
        uint8_t save=in.kinds[i];
        in.kinds[i]=TK_HASH;
        assert(!run(ts,first,a,b));
        in.kinds[i]=save;
    }
    in.lengths[first+2]=UINT32_MAX;
    assert(!run(ts,first,a,b));
    in.lengths[first+2]=3;
    in.offsets[first+2]=UINT32_MAX;
    assert(!run(ts,first,a,b));
    return 0;
}
