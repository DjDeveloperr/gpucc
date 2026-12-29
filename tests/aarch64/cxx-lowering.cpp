// CPU harness only. The production frontend runs these helpers on device.
#include "gpu_cxx.cuh"
struct RelocRec;
#include "gpu_types.cuh"
#include <cassert>
#include <cmath>
#include <string>
#include <vector>

template<class T> T __ldg(const T* p) { return *p; }
template<class T> T atomicAdd(T*, T) { abort(); }
template<class T> T atomicCAS(T*, T, T) { abort(); }
void __threadfence() { abort(); }
#include "lexer-helpers.h"

static bool lower(const std::string& source, const std::string& expected = "",
                  unsigned tail = gpu_cxx::source_tail) {
    const unsigned n = source.size() + 1;
    std::vector<char> bytes(n + tail);
    memcpy(bytes.data(), source.c_str(), n);
    std::vector<uint8_t> kinds(n);
    std::vector<uint16_t> flags(n);
    std::vector<uint32_t> offsets(n), lengths(n);
    std::vector<uint64_t> values(n);
    TokenStreamSoA ts{};
    ts.d_src = bytes.data();
    ts.src_size = n;
    ts.src_cap = bytes.size();
    ts.d_kind = kinds.data();
    ts.d_off = offsets.data();
    ts.d_len = lengths.data();
    ts.d_val = values.data();
    ts.d_flags = flags.data();
    ts.total_tokens = tokenize_range<true>(ts.d_src, n, 0, n, 0, ts.d_kind, ts.d_off,
                                            ts.d_len, ts.d_val, ts.d_flags);
    for (unsigned i = 0; i < ts.total_tokens; ++i)
        lex_classify_and_store_one(ts.d_src, i, kinds[i], flags[i], offsets[i], lengths[i],
                                   ts.d_kind, ts.d_off, ts.d_len, ts.d_val, ts.d_flags);
    gpu_cxx::Symbol symbols[gpu_cxx::max_symbols];
    gpu_cxx::Parser parser{ts, symbols};
    bool ok = parser.lower();
    assert(!memcmp(ts.d_src, source.c_str(), n));
    if (!ok) return false;

    // Index the first occurrence and resolve subsequent prototypes, calls
    // and definitions through the backend's exact string + FNV lookup.
    TuEnv env{};
    std::vector<int32_t> table(TU_SYM_HASH_CAP, -1);
    SymRec syms[gpu_cxx::max_symbols]{};
    env.wave_src = ts.d_src;
    env.syms = syms;
    env.max_syms = gpu_cxx::max_symbols;
    env.single_threaded = 1;
    env.sym_hash = table.data();
    std::string names;
    for (unsigned i = 0; i + 1 < ts.total_tokens; ++i) {
        if (kinds[i] != TK_IDENT || kinds[i+1] != TK_LPAREN) continue;
        assert(offsets[i] + lengths[i] <= ts.src_cap);
        const char* p = ts.d_src + offsets[i];
        assert(fnv1a_hash(p, lengths[i]) == values[i]);
        if (!names.empty()) names += " ";
        names.append(p, lengths[i]);
        int sid = tu_find_sym_ro(env, ts.d_src, env.sym_hash, values[i], p, lengths[i]);
        if (sid < 0) {
            SymRec sym{};
            sym.name_off = offsets[i];
            sym.name_len = lengths[i];
            sym.name_hash = values[i];
            sym.kind = SYM_FUNC;
            assert(tu_add_sym(env, env.sym_hash, sym) >= 0);
        } else if (offsets[i] >= n) {
            assert(syms[sid].name_off == offsets[i]);
        }
    }
    if (names != expected) {
        fprintf(stderr, "source %s\nexpected %s\nactual %s\n", source.c_str(), expected.c_str(), names.c_str());
        abort();
    }
    return true;
}

int main() {
    assert(lower(""));
    assert(lower("int first(void); int first() { return 2; } int main() { return first(); }",
                 "_Z5firstv _Z5firstv main _Z5firstv"));
    assert(lower("int all(bool, char, signed char, unsigned char, short, unsigned short int,"
                 "signed int, unsigned, long, unsigned long, long long, unsigned long long int,"
                 "float, double);", "_Z3allbcahstijlmxyfd"));
    assert(lower("typedef unsigned long long Word; typedef Word Alias;"
                 "Word fold(const Alias, signed); unsigned long long fold(Word a, int b) { return a+b; }"
                 "extern \"C\" int entry(int n) { return fold(fold(3, n), n); }",
                 "_Z4foldyi _Z4foldyi entry _Z4foldyi _Z4foldyi"));
    assert(lower("extern \"C\" { int receive(const int *); int forward(int *); }"
                 "int forward(int *p) { return receive(p); } int recurse(int x) { return recurse(x); }",
                 "receive forward forward receive _Z7recursei _Z7recursei"));
    assert(lower("void emit(bool); void run() { emit(true); return; }"
                 "double scale(float, double); double outer(float x, double y) { return scale(x,y); }",
                 "_Z4emitb _Z3runv _Z4emitb _Z5scalefd _Z5outerfd _Z5scalefd"));
    assert(lower("extern double scale(double); double apply(){ return scale(1.25e-2) + .5f; }",
                 "_Z5scaled _Z5applyv _Z5scaled"));
    assert(lower("void put(int); void send() { return put(2); }", "_Z3puti _Z4sendv _Z3puti"));
    assert(lower("int f();", "_Z1fv", 6));
    assert(!lower("int f();", "", 5));
    std::string args = "int";
    for (unsigned i = 1; i < gpu_cxx::max_params; ++i) args += ",int";
    assert(lower("int wide(" + args + ");", "_Z4wide" + std::string(64, 'i')));
    assert(!lower("int wide(" + args + ",int);"));
    assert(!lower("int " + std::string(256, 'a') + "();"));

    // Fill the symbol table with maximum-length signatures, then redeclare
    // the first. A new source name must fail even if its ABI name is short.
    std::string full, names;
    for (unsigned i = 0; i <= gpu_cxx::max_symbols; ++i) {
        std::string id = "fn" + std::to_string(i % gpu_cxx::max_symbols);
        id.resize(255, 'x');
        full += "int " + id + "(" + args + ");";
        if (i) names += " ";
        names += "_Z255" + id + std::string(64, 'i');
    }
    assert(lower(full, names));
    assert(!lower(full + "int extra();"));
    assert(!lower(full, "", gpu_cxx::source_tail - 1));
    for (const char* bad : {
        "int f(int); int f(unsigned);", "long f(int); int f(int);",
        "int f(char); int f(signed char);", "int f(long); int f(long long);",
        "int f(); int f(int);", "int f() {return 0;} int f() {return 2;}",
        "int f(); extern \"C\" int f();", "extern \"C\" int f(int); int f(double);",
        "extern \"C\" int _Z1fv(); int f();", "int f(int &);", "int f(int *);",
        "typedef int *P; int f(P);", "int *f();", "int f(int[]);", "int f(void x);",
        "int f(int, void);", "int f(int, ...);", "int f(int = 3);", "int x;",
        "int f() noexcept;", "int f() { return missing(); }", "int f(int); int g(){return f();}",
        "int f(int); int g(){return f(1,2);}", "int f(); int g() { return f; }",
        "int main(int);", "void main();", "int main() { return main(); }",
        "int operator+(int);", "int class();", "namespace ns { int f(); }",
        "void f(){return 1;}", "void f(); int g(){return f();}", "void f(); void g(){f()+2;}",
        "int f(){return 1_hello;}", "double f(){return 2.0_suffix;}", "int f(){return 1uu;}",
        "template<class T> T f(T);", "int f(){ return 1_suffix; }"
    }) assert(!lower(bad));
    puts("C++ device lowering and symbol lookup passed");
}
