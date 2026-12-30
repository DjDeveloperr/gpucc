// CPU harness only. The production frontend runs these helpers on device.
#include "gpu_cxx.cuh"
struct RelocRec;
#include "gpu_types.cuh"
#include <cassert>
#include <cmath>
#include <fstream>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

template<class T> T __ldg(const T* p) { return *p; }
template<class T> T atomicAdd(T*, T) { abort(); }
template<class T> T atomicCAS(T*, T, T) { abort(); }
void __threadfence() { abort(); }
#include "lexer-helpers.h"

static bool lower(const std::string& source, const std::string& expected = "",
                  unsigned tail = gpu_cxx::source_tail, bool short_wchar = false,
                  bool no_spare_tokens = false, const std::string& expected_visibility = "",
                  unsigned expected_shifts = 0, uint8_t severity = 1,
                  const std::string& diagnostics = "", bool optimize = false,
                  uint8_t deprecated_severity = 1) {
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
    ts.cap_tokens = no_spare_tokens ? ts.total_tokens : n;
    gpu_cxx::SymbolScratch scratch;
    bool large = ts.total_tokens > gpu_cxx::shared_symbols;
    gpu_cxx::Parser parser{ts, large ? symbols : scratch.local};
    if (large) parser.index = &scratch.index;
    else parser.symbol_limit = gpu_cxx::shared_symbols;
    parser.short_wchar = short_wchar;
    parser.optimize = optimize;
    parser.unused_result_severity = severity;
    parser.deprecated_severity = deprecated_severity;
    bool ok = parser.lower();
    assert(!memcmp(ts.d_src, source.c_str(), n));
    if (!ok) { assert(diagnostics.empty()); return false; }
    assert(ts.src_cap + parser.diagnostic_count * sizeof(gpu_cxx::Diagnostic) == bytes.size());
    if (parser.diagnostic_count || !diagnostics.empty()) {
        std::vector<gpu_cxx::Diagnostic> records(parser.diagnostic_count);
        assert(!records.empty());
        memcpy(records.data(), bytes.data()+ts.src_cap, records.size()*sizeof(records[0]));
        FILE* stream = tmpfile();
        assert(stream);
        ok = gpu_cxx::report_diagnostics(stream, records.data(), parser.diagnostic_count, false);
        rewind(stream);
        char text[1024];
        size_t size = fread(text, 1, sizeof(text), stream);
        fclose(stream);
        assert(std::string(text, size) == diagnostics);
    }

    assert(ts.total_tokens <= ts.cap_tokens);
    assert(kinds[ts.total_tokens-1] == TK_EOF);
    std::string visibility;
    unsigned lowered_shifts = 0;
    for (unsigned i = 0; i+1 < ts.total_tokens; ++i) {
        auto text = std::string(bytes.data()+offsets[i], lengths[i]);
        assert(!(flags[i] >> 8));
        if ((text == "aligned" || text == "__aligned__") && i+2 < ts.total_tokens &&
            kinds[i+1] == TK_LPAREN && kinds[i+2] == TK_INT) {
            auto literal = std::string(bytes.data()+offsets[i+2], lengths[i+2]);
            assert(values[i+2] == std::stoull(literal, nullptr, 0));
        }
        if (kinds[i] == TK_ATTRIBUTE && offsets[i] >= n) {
            const uint8_t expect[] = { TK_ATTRIBUTE, TK_LPAREN, TK_LPAREN, TK_IDENT, TK_LPAREN,
                                       TK_STR, TK_RPAREN, TK_RPAREN, TK_RPAREN };
            assert(i + 9 < ts.total_tokens && !memcmp(kinds.data()+i, expect, sizeof(expect)));
            assert(values[i+3] == fnv1a_hash("visibility", 10));
            const std::string value(bytes.data()+offsets[i+5], lengths[i+5]);
            assert(std::string(bytes.data()+offsets[i], offsets[i+8]+1-offsets[i]) ==
                   "__attribute__((visibility(" + value + ")))");
            visibility += value;
        }
        if (kinds[i] == TK_INT && offsets[i] >= n && i && kinds[i-1] == TK_LBRACE) {
            assert(text == "0" && values[i] == 0 && kinds[i+1] == TK_RBRACE);
        } else if (kinds[i] == TK_INT && offsets[i] >= n) {
            const uint8_t expected[] = { TK_IDENT, TK_LT, TK_INT, TK_QUEST, TK_MINUS, TK_IDENT, TK_COLON, TK_IDENT };
            assert(i >= 2 && i+5 < ts.total_tokens && !memcmp(kinds.data()+i-2, expected, sizeof(expected)));
            assert(text == "0" && values[i] == 0);
            for (unsigned j : {i+3, i+5}) {
                assert(offsets[j] == offsets[i-2] && lengths[j] == lengths[i-2]);
                assert(values[j] == fnv1a_hash(bytes.data()+offsets[j], lengths[j]));
            }
        }
        if (kinds[i] == TK_INT && text == "(") {
            assert(i && kinds[i-1] == TK_LPAREN && kinds[i+1] == TK_RPAREN && values[i] <= 1);
        }
        if (kinds[i] == TK_ASSIGN && offsets[i] >= 2 && offsets[i] < n &&
            (!memcmp(bytes.data()+offsets[i]-2, "<<=", 3) || !memcmp(bytes.data()+offsets[i]-2, ">>=", 3))) {
            assert(i > 0 && i+6 < ts.total_tokens && kinds[i-1] == TK_IDENT);
            assert(kinds[i+1] == TK_LPAREN && kinds[i+2] == TK_UNSIGNED && kinds[i+3] == TK_RPAREN);
            assert(kinds[i+4] == TK_IDENT && offsets[i+4] == offsets[i-1] && values[i+4] == values[i-1]);
            assert(kinds[i+5] == (bytes[offsets[i]-2] == '<' ? TK_SHL : TK_SHR));
            assert(lengths[i+5] == 2 && offsets[i+5]+2 == offsets[i]);
        }
        if (expected_shifts && (kinds[i] == TK_SHL || kinds[i] == TK_SHR)) {
            // The outer cast narrows to the private storage typedef.
            // The inner cast promotes to unsigned before the shift.
            assert(i >= 8 && kinds[i-1] == TK_IDENT && kinds[i-2] == TK_RPAREN &&
                   kinds[i-3] == TK_UNSIGNED);
            unsigned j = i-4;
            while (j && kinds[j] == TK_EXTENSION) --j;
            assert(j >= 4 && kinds[j] == TK_LPAREN && kinds[j-1] == TK_LPAREN &&
                   kinds[j-2] == TK_RPAREN && kinds[j-3] == TK_IDENT && kinds[j-4] == TK_LPAREN);
            assert(offsets[j-3] >= n && values[j-3] == fnv1a_hash(bytes.data()+offsets[j-3], lengths[j-3]));
            ++lowered_shifts;
        }
        if (text == "enum" && kinds[i] == TK_TYPEDEF) {
            unsigned j = i+1;
            while (j < ts.total_tokens && kinds[j] != TK_SEMI) ++j;
            assert(j >= i+3 && j < ts.total_tokens && kinds[j-1] == TK_IDENT);
            assert(offsets[j-1] >= n && values[j-1] == fnv1a_hash(bytes.data()+offsets[j-1], lengths[j-1]));
            if (j == i+3) assert(kinds[i+1] == TK_INT_KW);
        }
        if (text == "using" && kinds[i] != TK_SEMI) {
            assert(i+4 < ts.total_tokens && kinds[i] == TK_TYPEDEF && kinds[i+1] == TK_EXTENSION);
            unsigned j = i+2;
            while (j < ts.total_tokens && kinds[j] == TK_EXTENSION) ++j;
            assert((j == i+2 || j == i+3 || j == i+5) && j+2 < ts.total_tokens);
            assert(kinds[j] == TK_IDENT && kinds[j+1] == TK_IDENT && kinds[j+2] == TK_SEMI);
            assert((j == i+2 ? offsets[j] < n : offsets[j] >= n) && offsets[j+1] >= n);
            assert(offsets[j] != offsets[j+1]);
        }
        if (text == "__null" && kinds[i] != TK_SEMI)
            assert(kinds[i] == TK_INT && values[i] == 0 && flags[i] == TF_LONG);
        if (text == "thread_local") assert(kinds[i] == TK_THREAD);
        if (kinds[i] != TK_SEMI && kinds[i] != TK_EXTENSION && (text == "char16_t" || text == "wchar_t" || text == "char32_t")) {
            assert(kinds[i] == TK_UNSIGNED);
            bool half = text == "char16_t" || (text == "wchar_t" && short_wchar);
            if (half) {
                ++i;
                assert(kinds[i] == TK_SHORT && offsets[i] == offsets[i-1]);
            }
        }
    }

    assert(visibility == expected_visibility);
    assert(lowered_shifts == expected_shifts);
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
        if (kinds[i] == TK_ATTRIBUTE) {
            assert(kinds[i+1] == TK_LPAREN);
            unsigned depth = 0;
            do {
                ++i;
                assert(i < ts.total_tokens);
                if (kinds[i] == TK_LPAREN) ++depth;
                else if (kinds[i] == TK_RPAREN) --depth;
            } while (depth);
            continue;
        }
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
    return ok;
}

int main() {
    assert(lower(""));
    assert(lower(R"cpp(namespace numeric {
    typedef __decltype(0.0bf16) Sample;
    typedef __bf16 Sample;
}
typedef numeric::Sample Value;
static_assert(sizeof(Value) == 2);
static_assert(alignof(numeric::Sample) == 2);
int same(const Value *a, const __bf16 *b) { return a == b; }
extern "C" int layout() { return 10 * sizeof(Value) + alignof(numeric::Sample); }
)cpp", "_Z4samePKu6__bf16S0_ layout"));
    assert(lower(R"cpp(extern "C" {
    extern long double strtold(const char *__restrict src, char **__restrict end)
        noexcept(true) __attribute__((__nonnull__(1)));
    extern int strfroml(char *, unsigned long, const char *, long double) noexcept;
}
typedef long double Extended;
static_assert(sizeof(Extended) == 16);
static_assert(alignof(long double) == 16);
int same_wide(const Extended *a, const long double *b) { return a == b; }
extern "C" int wide_layout() { return 10 * sizeof(Extended) + alignof(long double); }
extern "C" {
    extern _Float128 strtof128(const char *__restrict src, char **__restrict end)
        noexcept(true) __attribute__((__nonnull__(1)));
    extern int strfromf64x(char *, unsigned long, const char *, _Float64x) noexcept;
}
static_assert(sizeof(_Float32) == 4);
static_assert(sizeof(_Float64) == 8);
static_assert(sizeof(_Float128) == 16);
static_assert(alignof(_Float32x) == 8);
static_assert(alignof(_Float64x) == 16);
int same_quad(const _Float128 *a, const _Float128 *b) { return a != b; }
extern "C" int gnu_layout() { return sizeof(_Float128) + alignof(_Float64x) + sizeof(_Float32); }
)cpp", "strtold strfroml _Z9same_widePKeS0_ wide_layout "
                 "strtof128 strfromf64x _Z9same_quadPKDF128_S0_ gnu_layout"));
    assert(lower("typedef long double A; typedef double long A; void convert(A, _Float32x, _Float64x);"
                 "void convert(long double, _Float32x, _Float64x);"
                 "void widths(_Float32, _Float64, _Float128, const _Float128 *, const _Float128 *);",
                 "_Z7converteDF32xDF64x _Z7converteDF32xDF64x _Z6widthsDF32_DF64_DF128_PKDF128_S0_"));
    assert(lower("typedef long double Extended; typedef struct { Extended value; } Wide;"));
    for (const char* bad : {
        "typedef int _Float128;", "long double x;", "extern _Float128 data;",
        "thread_local _Float64x sample;", "typedef struct { long double value:2; } Bad;",
        "static_assert(sizeof(long double) == 8);", "static_assert(alignof(_Float128) == 8);",
        "long double f(); double f();", "long double f(); _Float128 f();",
        "_Float64x f(); _Float128 f();", "void f(double); void f(_Float32x);",
        "void f(long double); void f(_Float64x);", "void f(_Float32); void f(float);",
        "extern \"C\" { void f(_Float128); void f(_Float64x); }",
        "extern \"C\" { long double f(); _Float128 f(); }",
        "int load(long double *a, long double *b) { return *a == *b; }",
        "int test(_Float128 *a, long double *b) { return a == b; }",
        "int test(_Float64x *a, _Float128 *b) { return a == b; }",
        "int test(long double a, long double b) { return a == b; }",
        "int test(long double *a, long double b) { return a == a; }",
        "extern \"C\" long double get(); int read() { return get(); }",
        "extern \"C\" void use(_Float32); void test() { use(1); }",
        "_Float128 get() { return 0; }", "int test() { long double a = 1; return 0; }",
        "void f(long long double);", "void f(unsigned long double);"
    }) assert(!lower(bad));
    const std::string bfloat = "typedef __decltype(0.0bf16) Value; ";
    assert(lower(bfloat + "typedef decltype(.25BF16) Value; typedef decltype(1e-3bf16) Value;"
                 "void inspect(__bf16); void inspect(Value);"
                 "bool different(Value *a, __bf16 *b) { return a != b; }",
                 "_Z7inspectu6__bf16 _Z7inspectu6__bf16 _Z9differentPu6__bf16S_"));
    assert(lower(bfloat + "static_assert(sizeof(Value*) == 8); static_assert(sizeof(char16_t) == 2);"
                 "static_assert(alignof(wchar_t) == 4);"));
    assert(lower("static_assert(alignof(wchar_t) == 2);", "", gpu_cxx::source_tail, true));
    for (const char* bad : {
        "typedef short Value;", "typedef float Value;", "typedef int __bf16;",
        "static_assert(alignof(Value) == 4);", "static_assert(sizeof(Value) == 1);",
        "static_assert(sizeof(void) == 0);", "static_assert(sizeof(Value) != 2);",
        "typedef decltype(1.0bF16) T;", "typedef decltype(1.0Bf16) T;",
        "typedef decltype(1bf16) T;", "typedef decltype(1.0bf16_suffix) T;",
        "typedef decltype(1.0f) T;", "typedef decltype(1.0bf16 + 2) T;",
        "void inspect(Value); void inspect(short);", "Value get(); short get();",
        "void inspect(Value*); void inspect(short*);", "void inspect(Value a) {}",
        "void inspect(Value); void run() { inspect(0); }", "Value get() { return 0; }",
        "Value get(); int run() { return get(); }", "Value *f() { return nullptr; }",
        "extern \"C\" void inspect(Value);", "thread_local Value sample;", "extern Value sample;",
        "typedef struct { Value member; } Record;", "void f() { Value local = 0; }",
        "void f() { Value *local = 0; }", "void f() { __bf16 a[1] = {0}; }",
        "int f(Value *a, Value *b) { return *a == *b; }",
        "int f(Value *a, Value b) { return a == a; }", "int f(Value *a, short *b) { return a == b; }",
        "int f(Value *a, Value *b) { return a+1 == b; }", "int f() { return 0.0bf16; }",
        "int f() { int x = 2; return alignof(x); }"
    }) assert(!lower(bfloat + bad));
    const std::string empty_overload = R"cpp(namespace checks {
extern "C++" __attribute__((__noreturn__)) __attribute__((__cold__))
void report(const char*, int) noexcept;
__attribute__((__always_inline__, __visibility__("default")))
inline void report() {}
}
extern "C" void route(const char* x) { checks::report(x, 8); }
extern "C" int touch(int n) { checks::report(); return n + 1; }
)cpp";
    assert(lower(empty_overload, "_ZN6checks6reportEPKci _ZN6checksL6reportEv route "
                 "_ZN6checks6reportEPKci touch _ZN6checksL6reportEv"));
    assert(lower("int select(int x) { return x; }"
                 "__attribute__((__always_inline__)) inline void select() {} "
                 "int call(int x) { select(); return select(x); }",
                 "_Z6selecti _ZL6selectv _Z4calli _ZL6selectv _Z6selecti"));
    for (const char* bad : {
        "int test() { return checks::report(); }",
        "void test() { checks::report(1); }",
        "void test() { checks::report(1, 2, 3); }",
        "namespace checks { __attribute__((__always_inline__)) inline void report() {} }",
        "namespace checks { void report(); }", "namespace checks { void report(int); }",
        "__attribute__((__always_inline__)) inline void f() { checks::report(); }",
        "__attribute__((__always_inline__)) inline void f() { return; }",
        "__attribute__((__visibility__(\"default\"))) inline void f() {}",
        "__attribute__((__always_inline__,__visibility__(\"unknown\"))) inline void f() {}",
        "__attribute__((__always_inline__,__unknown__)) inline void f() {}",
        "__attribute__((__always_inline__)) inline void f(int) {}",
        "void f(); __attribute__((__always_inline__)) inline void f() {}",
        "extern \"C\" void f(int); __attribute__((__always_inline__)) inline void f() {}",
        "typedef int f; __attribute__((__always_inline__)) inline void f() {}"
    }) assert(!lower(empty_overload + bad));
    assert(lower(R"cpp(typedef int Word __attribute__((__mode__(__word__)));
typedef unsigned int Count __attribute__((mode(word)));
typedef int Byte __attribute__((mode(QI)));
typedef unsigned int Half __attribute__((__mode__(__HI__)));
typedef int Unit __attribute__((mode(SI)));
typedef unsigned int DoubleWord __attribute__((mode(DI)));
static_assert(sizeof(Word) == 8);
static_assert(sizeof(Count) == 8);
static_assert(sizeof(Byte) == 1);
static_assert(sizeof(Half) == 2);
static_assert(sizeof(Unit) == 4);
static_assert(sizeof(DoubleWord) == 8);
Word fold(Word x, Count n) { return x + n; }
extern "C" int mode_size() { return sizeof(Word) + sizeof(Byte) + sizeof(Half) + sizeof(Unit); }
)cpp", "_Z4foldlm mode_size"));
    assert(lower("typedef int A __attribute__((mode(QI))); typedef int B __attribute__((mode(HI)));"
                 "typedef int C __attribute__((mode(SI))); typedef int D __attribute__((mode(DI)));"
                 "typedef long D; void modes(A,B,C,D);", "_Z5modesasil"));
    for (const char* bad : {
        "typedef int Word __attribute__((__mode__(__word__))); typedef long long Word;",
        "typedef int Word __attribute__((mode(word))); typedef int Word;",
        "typedef int Word __attribute__((mode(word), unused));",
        "typedef int Word __attribute__((mode(TI)));", "typedef float Word __attribute__((mode(word)));",
        "typedef int Word __attribute__((mode()));", "typedef int *Ptr __attribute__((mode(word)));",
        "typedef int Word __attribute__((mode(word)))", "typedef int Word __attribute__((mode(word, DI)));"
    }) assert(!lower(bad));
    const std::string query = R"cpp(namespace versioned {
inline namespace revision __attribute__((__abi_tag__("r1"))) {}
__attribute__((__always_inline__))
constexpr inline bool querying() noexcept { return __builtin_is_constant_evaluated(); }
}
static_assert(versioned::querying(), "constant query required");
static_assert(__builtin_is_constant_evaluated());
extern "C" bool runtime() { return versioned::querying(); }
extern "C" bool direct() { return __builtin_is_constant_evaluated(); }
)cpp";
    const std::string query_names = "_ZN9versionedL8queryingEv runtime direct";
    assert(lower(query, query_names));
    assert(lower(query + R"cpp(namespace versioned {
        inline namespace revision __attribute__((__abi_tag__("r1"))) {}
        static_assert(querying());
    })cpp", query_names));
    const std::string literals = R"cpp(namespace bits {
    __attribute__((__always_inline__)) constexpr inline bool off() noexcept { return false; }
    constexpr inline bool on() noexcept { return true; }
    static_assert(!off());
    static_assert(on());
}
static_assert(!bits::off());
static_assert(bits::on());
extern "C" bool read_off() { return bits::off(); }
extern "C" bool read_on() { const bool b = bits::on(); return b; }
)cpp";
    assert(lower(literals, "_ZN4bitsL3offEv _ZN4bitsL2onEv read_off read_on"));
    for (const char* bad : {
        "static_assert(bits::off());", "static_assert(!bits::on());",
        "static_assert(bits::on(1));", "int f() { return bits::off(1); }",
        "constexpr inline bool q() noexcept { return false || true; }",
        "constexpr inline bool q() noexcept { return missing; }",
        "constexpr inline bool q() noexcept { return 1; }"
    }) assert(!lower(literals + bad));
    assert(lower("static_assert(true); static_assert(1); static_assert(!false); static_assert(!0);"));
    assert(lower("namespace report { extern \"C++\" __attribute__((__noreturn__)) "
                 "__attribute__((__cold__)) void fail(const char *, int) noexcept; }",
                 "_ZN6report4failEPKci"));
    for (const char* bad : {
        "static_assert(false);", "static_assert(0);", "static_assert(!versioned::querying());",
        "static_assert(!__builtin_is_constant_evaluated());", "static_assert(runtime());",
        "static_assert(versioned::querying(1));", "static_assert(versioned::querying(), 99);",
        "bool test() { const bool c = versioned::querying(); return c; }",
        "bool test() { const int c = __builtin_is_constant_evaluated(); return c; }",
        "bool test() { return versioned::querying(1); }", "bool __builtin_is_constant_evaluated();",
        "constexpr inline bool q() noexcept { return true; return false; }",
        "constexpr inline bool q() noexcept { return __builtin_is_constant_evaluated(1); }",
        "constexpr inline bool q() { return __builtin_is_constant_evaluated(); }",
        "namespace versioned { inline namespace revision __attribute__((__abi_tag__(\"r2\"))) {} }",
        "namespace versioned { inline namespace nested __attribute__((__abi_tag__(\"t\"))) { int f(); } }",
        "namespace versioned { inline namespace nested __attribute__((__abi_tag__(\"9bad\"))) {} }",
        "namespace versioned { inline namespace nested __attribute__((__abi_tag__(\"b-ad\"))) {} }",
        "namespace versioned { inline namespace nested __attribute__((__abi_tag__(\"\"))) {} }",
        "namespace versioned { int revision(); }", "namespace versioned { int f() { return revision(); } }",
        "extern \"C++\" __attribute__((__noreturn__)) void f();",
        "extern \"C++\" __attribute__((__noreturn__)) int f() noexcept;",
        "extern \"C++\" __attribute__((__cold__)) void f() noexcept;"
    }) assert(!lower(query + bad));
    const std::string conversion = R"cpp(extern "C" {
    extern long parse(const char *__restrict src, char **__restrict end, int radix)
        noexcept(true) __attribute__((__nonnull__(1)));
    extern long parse(const char *__restrict src, char **__restrict end, int radix)
        noexcept(true) __asm__("" "parse_backend") __attribute__((__nonnull__(1)));
    extern int small(const char *) noexcept(true);
    extern long wide(const char *) noexcept(true);
    extern __inline __attribute__((__gnu_inline__)) int
    __attribute__((__leaf__)) small(const char *s) noexcept(true) {
        return (int)parse(s, (char **)__null, 10);
    }
    extern inline __attribute__((__gnu_inline__)) long
    __attribute__((__leaf__)) wide(const char *s) noexcept(true) {
        return parse(s, (char **)__null, 16);
    }
    int decode(const char *s) { return small(s); }
    long decode_wide(const char *s) { return wide(s); }
}
)cpp";
    assert(lower(conversion, "parse parse small wide _Z_gnu_inline_small parse _Z_gnu_inline_wide parse "
                 "decode _Z_gnu_inline_small decode_wide _Z_gnu_inline_wide"));
    assert(lower(R"cpp(extern "C" {
    int samples(double data[], int n) noexcept __attribute__((__nonnull__(1)));
    double decimal(const char *__restrict input, char **__restrict end)
        noexcept(true) __attribute__((__nonnull__(1)));
    double real_value(const char *) noexcept(true);
    extern inline __attribute__((__gnu_inline__)) double
    __attribute__((__leaf__)) real_value(const char *s) noexcept(true) {
        return decimal(s, (char **)__null);
    }
    double decode_real(const char *s) { return real_value(s); }
}
)cpp", "samples decimal real_value _Z_gnu_inline_real_value decimal decode_real _Z_gnu_inline_real_value"));
    assert(lower(R"cpp(extern "C" int schedule(int, const char *, char *const argv[], char *const envp[], int)
    noexcept(true) __attribute__((__nonnull__(2,3)));
int choose(char *const argv[], char *const envp[]);
int choose(char *const *argv, char *const *envp) { return argv[1] == envp[0]; }
typedef char *P;
int inspect(const char *const data[]) { return data[0] != 0; }
int first(const int a[4]) { return a[0]; }
int accept(const P argv[]) { return argv[0] != 0; }
extern "C" int forward(char *const *a, char *const *b) { return choose(a, b); }
)cpp", "schedule _Z6choosePKPcS1_ _Z6choosePKPcS1_ _Z7inspectPKPKc _Z5firstPKi "
           "_Z6acceptPKPc forward _Z6choosePKPcS1_"));
    assert(lower("int f(int[]); int f(int *); int f(int a[3]);", "_Z1fPi _Z1fPi _Z1fPi"));
    assert(lower("int typed(const char *v[], char *const w[], const char *const z[]);",
                 "_Z5typedPPKcPKPcPKS0_"));
    assert(lower("extern \"C\" int log(const char fmt[], ...) __attribute__((__format__(__printf__,1,2)));",
                 "log"));
    for (const char* bad : {
        "int f(char *const v[]); int f(char **);", "int f(const char *v[]); int f(char *const *);",
        "int f(int[]); int f(unsigned *);", "int f(char *const v[][]);", "int f(void []);",
        "int f(int a[0]);", "int f(int a[bad]);", "int f(int a[1+]);", "int f(int v[] **);",
        "int f(int ********p[]);", "int f(const int *******p[]);", "int f(decltype(nullptr) x[]);",
        "int f(char *const v[]); int g(char **p) { return f(p); }",
        "int f(int a[]); int g(int x) { return f(x); }",
        "int f(int a[]); void g(int *p) { return f(p); }",
        "int f(int a[]); int g(int *p) { return f(p, p); }",
        "int f(int a[]); int g(int *p) { return f(p+1); }",
        "extern \"C\" int f(char *const x[], ...) __attribute__((__format__(__printf__,1,2)));",
        "extern \"C\" void *f(int v[]) __attribute__((__alloc_size__(1)));"
    }) assert(!lower(bad));
    std::ifstream forced_file("tests/aarch64/cxx-forced-inline.cc");
    assert(forced_file);
    const std::string forced_fixture((std::istreambuf_iterator<char>(forced_file)), {});
    const std::string forced_names = "span offset lookup_slot retire_slot current_slot advance_slot same_slot "
        "_Z_gnu_inline_same_slot find_item lookup_slot remove_item retire_slot item_key current_slot "
        "skip_item advance_slot check_keys";
    assert(lower(forced_fixture, forced_names + " same_slot", gpu_cxx::source_tail, false, true));
    assert(lower(forced_fixture, forced_names, gpu_cxx::source_tail, false, true, "", 0, 1, "", true));
    auto changed_forwarder = [&](const std::string& original, const std::string& replacement) {
        std::string altered = forced_fixture;
        auto at = altered.find(original);
        assert(at != std::string::npos);
        return altered.replace(at, original.size(), replacement);
    };
    for (const auto& bad : {
        changed_forwarder("locate(Index", "locate(long"),
        changed_forwarder("void **out", "void *out"),
        changed_forwarder("lookup_slot(id, out)", "lookup_slot(out, id)"),
        changed_forwarder("lookup_slot(id, out)", "lookup_slot(id, 0)"),
        changed_forwarder("same_slot(a, b)", "same_slot(b, a)"),
        changed_forwarder("same_slot(a, b)", "same_slot(a, a)"),
        changed_forwarder("first == second", "first == first"),
        changed_forwarder("first == second", "first != second"),
        changed_forwarder("current_slot()", "current_slot(1)"),
        changed_forwarder("Index current()", "int current()"),
        changed_forwarder("retire_slot(id)", "retire_slot(id+1)"),
        changed_forwarder("int retire_slot(Index) noexcept;", "int retire_slot(Index) __attribute__((returns_twice));"),
        changed_forwarder("int retire_slot(Index) noexcept;", "int retire_slot(Index, ...);"),
        changed_forwarder("int lookup_slot(Index, void **);", "int lookup_slot(Index, void **); int locate(Index, void **);"),
        changed_forwarder("return locate(key, value);", "return locate(value, key);"),
        changed_forwarder("return retire(key);", "return retire(1);"),
        changed_forwarder("return retire(key);", "return retire(key) + 1;"),
        changed_forwarder("return current();", "return current;"),
        changed_forwarder("next_slot();", "next_slot(1);")
    }) assert(!lower(bad));
    assert(!lower("int target(int); inline __attribute__((always_inline)) int f(int x) { return target(x); }"));
    const std::string fixed_int = "inline __attribute__((always_inline)) int fixed(void) { return 5; }";
    assert(lower(fixed_int + "extern \"C\" int value() { return fixed(); }", "value", 0, false, true));
    for (const char* bad : {
        "static_assert(fixed());", "int f() { return fixed(1); }", "int f() { return fixed; }",
        "int f() { return &fixed; }", "void f() { return fixed(); }", "int *f() { return fixed(); }",
        "int fixed();", "extern \"C\" int fixed();",
        "int fixed() { return 5; }", "inline __attribute__((always_inline)) int fixed(){return 5;}"
    }) assert(!lower(fixed_int + bad));
    for (const char* bad : {
        "int fixed();", "typedef int fixed;", "extern \"C\" int fixed();"
    }) assert(!lower(bad + fixed_int));
    for (const char* body : {
        "return 7U;", "return 2147483648;", "return 18446744073709551617;", "return 1_suffix;",
        "return false;", "return fixed();", "return 1; return 0;", "throw 0;", ""
    }) assert(!lower(std::string("inline __attribute__((always_inline)) int fixed() { ") + body + " }"));

    std::ifstream guarded_file("tests/aarch64/cxx-guarded-inline.cc");
    assert(guarded_file);
    const std::string guarded_fixture((std::istreambuf_iterator<char>(guarded_file)), {});
    const std::string guarded_names = "open_once claim_key read_key write_key init_gate wait_gate await_event "
        "use_open open_once use_claim claim_key use_read read_key use_write write_key use_prepare init_gate "
        "use_wait wait_gate use_event await_event";
    assert(lower(guarded_fixture, guarded_names, 0));
    assert(lower(guarded_fixture + std::string(gpu_cxx::shared_symbols, ';'), guarded_names,
                 0, false, false, "", 0, 1, "", true));
    assert(!lower(guarded_fixture, "", 0, false, true));
    auto guarded_edit = [&](const std::string& original, const std::string& replacement) {
        std::string altered = guarded_fixture;
        auto at = altered.find(original);
        assert(at != std::string::npos);
        return altered.replace(at, original.size(), replacement);
    };
    for (const auto& bad : {
        guarded_edit("return 1;", "return 0;"),
        guarded_edit("if (enabled())", "if (open_slot())"),
        guarded_edit("if (enabled())", "if (enabled(1))"),
        guarded_edit("if (enabled())", "if (read_key(1))"),
        guarded_edit("else return -1;", "else return enabled();"),
        guarded_edit("else return -1;", "else return -1 + 2;"),
        guarded_edit("else return -1;", ""),
        guarded_edit("else return 0;", "else return 0_bad;"),
        guarded_edit("void (*notify)(void)", "void (*notify)(void *)"),
        guarded_edit("void (*run)(void)", "void (*run)(int)"),
        guarded_edit("void (*drop)(void *)", "void (*drop)(void)"),
        guarded_edit("void (*cleanup)(void *)", "int (*cleanup)(void *)"),
        guarded_edit("void (*fn)(void)", "void (*fn)(void *)"),
        guarded_edit("void (*fn)(void *)", "void (*fn)(void)"),
        guarded_edit("open_once(out, run)", "open_once(out, out)"),
        guarded_edit("create_key(key, fn)", "create_key(fn, key)"),
        guarded_edit("create_key(key, fn)", "create_key(key, 0)"),
        guarded_edit("unsigned *key, void (*fn)", "int *key, void (*fn)"),
        guarded_edit("void *get_value", "int get_value"),
        guarded_edit("const void *data", "void *data"),
        guarded_edit("init_gate(lock, __null)", "init_gate(lock, 1)"),
        guarded_edit("init_gate(lock, __null)", "init_gate(lock, lock)"),
        guarded_edit("__nonnull__(1)", "__nonnull__(1, 2)"),
        guarded_edit("prepare(g);", "return prepare(g);"),
        guarded_edit("Gate *lock, const Timeout *limit", "Gate *lock, Timeout *limit"),
        guarded_edit("NestedGate *item", "Event *item"),
        guarded_edit("struct Deadline Timeout", "struct Other Timeout"),
        guarded_edit("wait_until(item, end)", "wait_until(item, item)"),
        guarded_edit("wait_event(e, g, d)", "wait_event(g, e, d)"),
        guarded_edit("await_event(ev, lock, end)", "await_event(ev, lock, lock)"),
        guarded_edit("await_event(ev, lock, end)", "await_event(ev, lock)")
    }) assert(!lower(bad));

    std::ifstream worker_file("tests/aarch64/cxx-worker.cc");
    assert(worker_file);
    const std::string worker_fixture((std::istreambuf_iterator<char>(worker_file)), {});
    assert(lower(worker_fixture, "dispatch schedule_task dispatch schedule_more dispatch", 0));
    assert(!lower(worker_fixture, "", 0, false, true));
    auto worker_edit = [&](const std::string& original, const std::string& replacement) {
        std::string altered = worker_fixture;
        auto at = altered.find(original);
        assert(at != std::string::npos);
        return altered.replace(at, original.size(), replacement);
    };
    for (const auto& bad : {
        worker_edit("Ticket *__restrict result", "int *result"),
        worker_edit("const struct Options *options", "int options"),
        worker_edit("(*action)(void *)", "(*action)(int *)"),
        worker_edit("void *(*action)", "void (*action)"),
        worker_edit("void *__restrict data", "int *data"),
        worker_edit("1,3", "1,2,3"), worker_edit("noexcept", "__attribute__((__returns_twice__))"),
        worker_edit("(*work)(void *)", "(*work)(int *)"),
        worker_edit("Ticket *out", "Ticket *work"),
        worker_edit("void *input", "const void *input"),
        worker_edit("out, __null", "__null, out"), worker_edit("__null", "input"),
        worker_edit("work, input", "input, work"), worker_edit("work, input", "work, work"),
        worker_edit("dispatch(out", "missing(out"), worker_edit("dispatch(out", "submit(out"),
        worker_edit("Ticket *slot", "long *slot"), worker_edit("void *(*task)", "int (*task)"),
        worker_edit("(*task)(void *)", "(*task)(char *)"),
        worker_edit("slot, task, payload", "slot, payload, task"),
        worker_edit("slot, task, payload", "slot, task, 0"),
        worker_edit("slot, task, payload", "slot, task, payload + 1")
    }) assert(!lower(bad));
    assert(!lower(worker_fixture + "int bad() { return submit(0, 0, 0); }"));

    std::ifstream callback_file("tests/aarch64/cxx-callback.cc");
    assert(callback_file);
    const std::string callbacks((std::istreambuf_iterator<char>(callback_file)), {});
    assert(lower(callbacks, "visit traverse visit signal_value publish signal_value", 0, false, true));
    for (const auto& edit : std::vector<std::pair<std::string, std::string>>{
        {"int (*apply)", "long (*apply)"}, {"int (*apply)", "int (*other)"},
        {"(*apply)(const void *", "(*apply)(void *"},
        {"(*apply)(const void *, unsigned", "(*apply)(const void *, int"},
        {"unsigned, void *), void *state", "unsigned, const void *), void *state"},
        {"unsigned, void *), void *state", "unsigned), void *state"},
        {"void *context", "const void *context"}, {"unsigned n", "long n"},
        {"void *items", "const void *items"}, {"unsigned stride", "unsigned *stride"},
        {"Action op", "Notify op"}, {"Action op", "unsigned op"},
        {"void *context)", "void *context, ...)"}, {"void visit", "int visit"},
        {"void *items", "void *"}, {"visit(items", "traverse(items"},
        {"visit(items", "unknown(items"}, {"n, stride", "stride, n"},
        {"apply, state", "state, apply"}, {"apply, state", "apply, items"},
        {"apply, state", "apply, state + 1"}, {"apply, state", "apply"},
        {"notify, value", "notify, 1"}, {"Notify notify", "Action notify"}
    }) {
        auto changed = callbacks;
        auto at = changed.find(edit.first);
        assert(at != std::string::npos);
        assert(!lower(changed.replace(at, edit.first.size(), edit.second)));
    }
    assert(!lower(R"cpp(extern "C" {
        typedef int (*Four)(int, int, int, int);
        void send(Four);
        void relay(int (*fn)(int, int, int, long)) { send(fn); }
    })cpp"));

    const std::string packets = "struct Packet { long words[3]; }; union Flag { int bits; }; extern \"C\" { ";
    const std::string redirect = "int checkpoint(struct Packet records[2], int option) noexcept(true) "
                                 "asm(\"\" \"save_state\") __attribute__((__returns_twice__));";
    assert(lower(packets + redirect +
                 "int read_flags(const union Flag [1+2]); int inspect(struct Packet[]);"
                 "int alternate(void*) __attribute__((returns_twice)); }",
                 "checkpoint read_flags inspect alternate", 0, false, true));
    for (const char* decl : {
        "int f(struct Packet x);", "int f(struct Pending x[1]);", "int f(union Packet x[1]);",
        "int f(struct Packet a[0]);", "int f(struct Packet a[2][1]);", "int f(struct Packet a[bad]);",
        "int f(struct Packet x[2]) { return 0; }", "int f(struct Packet x[2]); int g() { return f(0); }",
        "int f() __attribute__((returns_twice(1)));", "void f() __attribute__((returns_twice));",
        "int f() __attribute__((returns_twice)) {}", "int f() __attribute__((returns_twice, pure));",
        "int f(); int f() __attribute__((returns_twice));",
        "int f() __attribute__((returns_twice)); int f();",
        "int f() __attribute__((returns_twice)); int g() { return f(); }",
        "int f() __attribute__((returns_twice)); int g() asm(\"f\");",
        "int f() asm(\"save\"); int g() asm(\"save\") __attribute__((returns_twice));"
    }) assert(!lower(packets + decl + "}"));
    for (const char* use : {
        "int f() { return checkpoint(0, 1); }", "void f() { checkpoint(0, 1); }",
        "int save_state(void *, int);", "int another(void *, int) asm(\"save_state\");",
        "int checkpoint(struct Packet *, int) noexcept;", "int save_state() { return 1; }"
    }) assert(!lower(packets + redirect + use + "}"));
    assert(!lower("int f() __attribute__((returns_twice));"));
    assert(!lower(packets + redirect + "} namespace N { using ::checkpoint; }"));
    const std::string floating_conversion =
        "float f(const char *) noexcept; extern inline __attribute__((__gnu_inline__)) "
        "float f(const char *s) noexcept { return decimal(s,(char **)nullptr); } }";
    assert(lower("extern \"C\" { float decimal(const char *,char **) noexcept;" + floating_conversion,
                 "decimal f _Z_gnu_inline_f decimal"));
    for (const char* bad : {
        "int decimal(const char *, char **) noexcept;", "double decimal(const char *, char **) noexcept;",
        "float decimal(const char *, char **, int) noexcept;", "float decimal(const char *, char **);",
        "float decimal(const char *, char **) noexcept __attribute__((__nonnull__(2)));",
        "float decimal(const char *, const char **) noexcept;", "float decimal(const char *, char *[]) noexcept;"
    }) assert(!lower(std::string("extern \"C\" {") + bad + floating_conversion));
    for (const char* bad : {
        "int get(double a[]) { return 0; }", "int get(double a[]); int work() { return get(3); }",
        "int get(double a[][]);", "int get(double a[);", "int get(void a[]);", "struct S { int a[]; };"
    }) assert(!lower(std::string("extern \"C\" {") + bad + "}"));
    const std::string parse = "extern \"C\" { long parse(const char *,char **,int) noexcept; ";
    const std::string convert =
        "int value(const char *) noexcept; extern inline __attribute__((__gnu_inline__)) int "
        "__attribute__((__leaf__)) value(const char *p) noexcept { return ";
    const std::string valid = "(int)parse(p,(char **)__null,10); } }";
    assert(lower(parse + convert + valid, "parse value _Z_gnu_inline_value parse"));
    assert(lower(parse + convert + "(int)parse(p,(char **)((void *)0),10); } }",
                 "parse value _Z_gnu_inline_value parse"));
    assert(lower(parse + convert + "(int)parse(p,(char **)nullptr,16); } }",
                 "parse value _Z_gnu_inline_value parse"));
    for (const char* bad : {
        "(int)parse(p,(char **)((void *)1),10); } }", "(int)parse(p,(char **)(void *)p,10); } }",
        "(int)parse(p,(char **)((int *)0),10); } }", "(int)parse(p,((void *)0),10); } }",
        "(int)parse(p,(char **)((void *)18446744073709551616ULL),10); } }",
        "parse(p,(char **)__null,10); } }", "(int)parse(p,(char *)__null,10); } }",
        "(int)parse(p,(const char **)__null,10); } }", "(int)parse(p,__null,10); } }",
        "(int)parse(p,(char **)1,10); } }", "(int)parse(p,(char **)p,10); } }",
        "(int)parse(p+1,(char **)__null,10); } }", "(int)parse(p,(char **)__null,10u); } }",
        "(int)parse(p,(char **)__null,0x80000000); } }", "(int)parse(p,(char **)__null,10)+1; } }",
        "(int)parse(p,(char **)__null,10); return 1; } }", "(int)parse(p,(char **)__null); } }"
    }) assert(!lower(parse + convert + bad));
    for (const char* target : {
        "long parse(const char *,char **,int);", "long parse(char *,char **,int) noexcept;",
        "long parse(const char *,char **,unsigned) noexcept;", "long parse(const char *,char *,int) noexcept;",
        "long parse(const char *,char *__restrict *,int) noexcept;",
        "long parse(const char *,char *__restrict *__restrict,int) noexcept;",
        "long parse(const char *,char **end[2],int) noexcept;",
        "double parse(const char *,char **,int) noexcept;",
        "long parse(const char *,char **,int) noexcept __attribute__((__nonnull__(2)));",
        "long parse(const char *,char **,int) noexcept __attribute__((__access__(__write_only__,2)));"
    }) assert(!lower(std::string("extern \"C\" { ") + target + convert + valid));
    assert(!lower(parse + convert + valid + "extern \"C\" long parse(const char *,char **,int) noexcept "
                 "__attribute__((__nonnull__(2)));"));
    assert(lower("extern \"C\" { long parse(const char *,char **,int) noexcept "
                 "__attribute__((__access__(__none__,2)));" + convert + valid,
                 "parse value _Z_gnu_inline_value parse"));
    assert(lower("extern \"C\" { int token(int, const void*) __attribute__((access(none,2)));"
                 "int token(int, const void*) __attribute__((__access__(__none__,2)));"
                 "int use() { return token(1,0); } }", "token token use token"));
    assert(lower("extern \"C\" int inspect(int, int, int, char []) "
                 "__attribute__((__access__(__none__,4)));", "inspect"));
    for (const char* bad : {
        "1", "0", "3", "2,1", "2,2", "2x", "18446744073709551618ULL", "", "-1"
    }) assert(!lower(std::string("extern \"C\" int key(int, const void*) "
                                 "__attribute__((__access__(__none__,") + bad + ")));"));
    for (const char* bad : {
        "int f(void (*fn)(int)) __attribute__((access(none,1)));",
        "typedef int Fn(int); int f(Fn *) __attribute__((access(none,1)));",
        "typedef void (*Handler)(int); int f(Handler) __attribute__((access(none,1)));",
        "int f(int*) __attribute__((access(none,1))) __attribute__((__access__(__read_only__,1)));",
        "int f(int*) __attribute__((__access__(__write_only__,1))); int f(int*) __attribute__((access(none,1)));",
        "int f(int*) __attribute__((access(none,1))); int f(int*) __attribute__((__access__(__read_only__,1)));"
    }) assert(!lower(std::string("extern \"C\" { ") + bad + " }"));
    assert(!lower("int f(int __null) { return __null; }"));
    const std::string terminal = R"cpp(namespace fatal {
#pragma GCC visibility push(default)
extern "C++" __attribute__((__noreturn__, __always_inline__))
inline void exit_now() noexcept {
    void panic() noexcept __attribute__((__noreturn__, __cold__));
    panic();
}
#pragma GCC visibility pop
}
extern "C" void launch() { fatal::exit_now(); }
)cpp";
    assert(lower(terminal,
                 "_ZN5fatal5panicEv _ZN5fatalL8exit_nowEv _ZN5fatal5panicEv launch _ZN5fatal5panicEv",
                 gpu_cxx::source_tail, false, false, "\"default\""));
    for (const char* bad : {
        "void f() { fatal::panic(); }", "namespace fatal { void f() { panic(); } }",
        "namespace fatal { void panic(int); }", "namespace fatal { void exit_now() noexcept; }",
        "void f() { fatal::exit_now(1); }", "int f() { return fatal::exit_now(); }"
    }) assert(!lower(terminal + bad));
    const std::string header =
        "extern \"C++\" __attribute__((__always_inline__)) __attribute__((__noreturn__)) "
        "inline void quit() noexcept { ";
    const std::string prototype = "void stop() noexcept __attribute__((__noreturn__)); ";
    assert(lower(header + prototype + "stop(); } void run() { quit(); }",
                 "_Z4stopv _ZL4quitv _Z4stopv _Z3runv _Z4stopv"));
    for (const char* bad : {
        "void stop() __attribute__((__noreturn__)); stop(); }",
        "void stop() noexcept __attribute__((__cold__)); stop(); }",
        "void stop() noexcept __attribute__((__noreturn__,__unknown__)); stop(); }",
        "void stop() noexcept __attribute__((__noreturn__,__noreturn__)); stop(); }",
        "int stop() noexcept __attribute__((__noreturn__)); stop(); }",
        "void quit() noexcept __attribute__((__noreturn__)); quit(); }",
        "void stop(int) noexcept __attribute__((__noreturn__)); stop(1); }",
        "void stop() noexcept __attribute__((__noreturn__)); stop(1); }"
    }) assert(!lower(header + bad));
    for (const char* bad : { "quit(); }", "other(); }", "stop(); stop(); }", "return; }", "}" })
        assert(!lower(header + prototype + bad));
    assert(pp_cxx_builtin_marker("__GPUCC_CXX_HAS_BUILTIN", 23));
    assert(!pp_cxx_builtin_marker("__has_builtin", 13));
    auto probe = [](const std::string& input, bool builtin) {
        unsigned cursor = 0;
        int result = pp_feature_probe(input.data(), input.size(), cursor, builtin);
        assert(cursor == (result < 0 ? 0u : input.size()));
        return result;
    };
    assert(probe(" ( __builtin_is_constant_evaluated )", true) == 1);
    assert(probe("(__builtin_is_constant_evaluated__)", true) == 0);
    assert(probe("(__builtin_is_constant_evaluated)", false) == 0);
    assert(probe("(__aligned__)", true) == 0 && probe("(__aligned__)", false) == 1);
    assert(probe("(__builtin_unknown)", true) == 0);
    assert(probe("(__builtin_unknown, 1)", true) == -1 && probe("()", true) == -1);
    auto preserved = [](const std::string& input, bool cxx) {
        char text[128];
        uint32_t n = 0, k = 0, first = 0;
        pp_strip_comments_and_splice(input.data(), input.size(), text, sizeof(text), n, true);
        while (k < n && text[k] == ' ') ++k;
        while (k+first < n && is_ident_cont_ch(text[k+first])) ++first;
        return pp_raw_pragma(text+k, n-k, first, cxx);
    };
    assert(preserved("pack(push, 1)", false) && preserved("pack(pop)", true));
    assert(preserved("  GCC /* header */ visibility push(default)", true));
    assert(preserved("GCC\tvisibility pop", true));
    assert(!preserved("GCC visibility pop", false));
    assert(!preserved("GCC visibility_alias", true) && !preserved("GCC diagnostic pop", true));
    assert(lower(R"cpp(namespace example {
#pragma GCC visibility push(default)
    char16_t exported(char16_t);
    static int local() { return 1; }
#pragma GCC visibility push(hidden)
    int nested() { return local(); }
#pragma GCC visibility pop
    int outer() { return nested(); }
#pragma GCC visibility pop
    char16_t exported(char16_t x) { return x; }
    int normal() { return 2; }
}
#pragma GCC visibility push(protected)
thread_local int tls;
extern "C" { int number = 3; }
#pragma GCC visibility pop
)cpp",
                 "_ZN7example8exportedEDs _ZN7exampleL5localEv _ZN7example6nestedEv _ZN7exampleL5localEv "
                 "_ZN7example5outerEv _ZN7example6nestedEv _ZN7example8exportedEDs _ZN7example6normalEv",
                 gpu_cxx::source_tail, false, false,
                 "\"default\"\"hidden\"\"default\"\"default\"\"protected\"\"protected\""));
    assert(lower(R"cpp(extern "C++" {
namespace bytes __attribute__((__visibility__("default"))) {
    int offset(int n) { return n + 1; }
    extern "C++" { int scale(int n) { return offset(n) * 2; } }
}
}
namespace bytes { int back(int n) { return offset(n) - 2; } }
namespace bytes __attribute__((__visibility__("protected"))) {
    int edge(int n) { return n; }
}
extern "C" int test(int n) { return bytes::scale(n) + bytes::back(n) + bytes::edge(n); }
)cpp",
                 "_ZN5bytes6offsetEi _ZN5bytes5scaleEi _ZN5bytes6offsetEi _ZN5bytes4backEi "
                 "_ZN5bytes6offsetEi _ZN5bytes4edgeEi test _ZN5bytes5scaleEi _ZN5bytes4backEi _ZN5bytes4edgeEi",
                 gpu_cxx::source_tail, false, false, "\"default\"\"default\"\"protected\""));
    assert(lower(R"cpp(#pragma GCC visibility push(hidden)
extern "C++" { namespace A __attribute__((visibility("default"))) {
#pragma GCC visibility push(protected)
int nested();
#pragma GCC visibility pop
int exposed();
} }
int after();
#pragma GCC visibility pop
)cpp", "_ZN1A6nestedEv _ZN1A7exposedEv _Z5afterv",
                 gpu_cxx::source_tail, false, false, "\"protected\"\"default\"\"hidden\""));
    for (const char* bad : {
        "namespace A __attribute__((visibility(unknown))) {}",
        "namespace A __attribute__((visibility(\"private\"))) {}",
        "namespace A __attribute__((visibility(\"hidden\"),unused)) {}",
        "extern \"C\" { namespace A {} }", "extern \"C++\" { namespace A {}",
        "extern \"C++\" { namespace A { extern \"C++\" { int f(); } }",
        "namespace A __attribute__((visibility(\"hidden\"))) {\n#pragma GCC visibility push(default)\n}",
        "#pragma GCC visibility push(default)\nnamespace A __attribute__((visibility(\"hidden\"))) {\n"
        "#pragma GCC visibility pop\n}"
    }) assert(!lower(bad));
    const std::string push = "#pragma GCC visibility push(default)\n";
    const std::string pop = "#pragma GCC visibility pop\n";
    assert(!lower(push + "int f();\n" + pop, "", gpu_cxx::source_tail, false, true));
    assert(!lower(push + "int f();\n" + pop, "", 10));
    assert(!lower(push + "int f();\n#pragma GCC visibility push(hidden)\nint f();\n" + pop + pop));
    assert(!lower(push + "int f();") && !lower(pop));
    assert(!lower(push + "#pragma GCC visibility pop int hidden();\n"));
    for (const char* bad : {"push", "push()", "push(private)", "push(internal)", "push(\"hidden\")",
                            "push(\ndefault)", "push(default) extra", "pop()", "ignored"})
        assert(!lower(std::string("#pragma GCC visibility ") + bad + "\n" + pop));
    std::string levels;
    for (unsigned i = 0; i < 32; ++i) levels += push;
    std::string close;
    for (unsigned i = 0; i < 32; ++i) close += pop;
    assert(lower(levels + close) && !lower(push + levels + close + pop));
    assert(lower(R"cpp(int shift(int x) { return x + 1; }
namespace alpha {
    typedef unsigned long Size;
    Size jump(Size n) { return shift(n); }
    void sink(Size) {}
}
namespace beta {
    typedef unsigned int Size;
    Size jump(Size n) { return n + 2; }
}
namespace alpha {
    typedef unsigned long Size;
    Size twice(Size n) { return jump(jump(n)); }
}
extern "C" unsigned long combine(alpha::Size x, beta::Size y) {
    alpha::sink(x);
    return alpha::twice(x) + beta::jump(y);
}
)cpp",
                 "_Z5shifti _ZN5alpha4jumpEm _Z5shifti _ZN5alpha4sinkEm _ZN4beta4jumpEj "
                 "_ZN5alpha5twiceEm _ZN5alpha4jumpEm _ZN5alpha4jumpEm combine "
                 "_ZN5alpha4sinkEm _ZN5alpha5twiceEm _ZN4beta4jumpEj"));
    assert(lower("namespace std { typedef decltype(nullptr) nullptr_t; void helper(nullptr_t) {}"
                 "static int local(int x) { return x+1; } int test(int x) { return local(x); } }"
                 "void use() { std::helper(nullptr); }",
                 "_ZSt6helperDn _ZStL5locali _ZSt4testi _ZStL5locali _Z3usev _ZSt6helperDn"));
    for (const char* bad : {
        "namespace { int f(); }", "namespace A { namespace B {} }", "int A(); namespace A {}",
        "namespace A { int f(); } int g() { return f(); }", "namespace A {} A::T f();",
        "namespace A { typedef long T; } T f();", "namespace A { typedef int T; typedef long T; }",
        "namespace A { int f(int x) { return A::x; } }", "namespace A { extern \"C\" int f(); }",
        "namespace A { thread_local int n; }", "namespace A { struct S {}; }",
        "namespace A { int f(); } int g() { return A: :f(); }",
        "namespace A { int f(); } int g() { return A::missing(); }"
    }) assert(!lower(bad));
    assert(lower(R"cpp(extern "C" {
    struct Slice;
    struct Slice {
        struct Slice *next;
        struct Page *pages[2];
        int flags:24;
        char code[1];
        char scratch[12 * sizeof(int) - 5 * sizeof(void *)];
        unsigned long words[(1024 / (8 * sizeof(unsigned long int)))];
        char bytes[1024 / (8 * (int) sizeof(long))];
        char data[2 * (3 + sizeof(char)) / (4 - 2) - 3];
    };
    typedef struct Slice *SlicePtr;
    typedef SlicePtr Handle;
    typedef int Reader(void *ctx, char *buf, unsigned long n);
    typedef struct { Reader *read; Handle handle; } Callbacks;
    typedef Callbacks Pair;
    __extension__ extern int release(Handle p);
    extern Handle acquire(void) __attribute__((__malloc__)) __attribute__((__malloc__(release,1)));
    extern char *getpath(char path[20]);
    unsigned report() { return sizeof(Pair); }
}
)cpp", "Reader release acquire getpath report"));
    assert(lower("typedef __builtin_va_list Args; typedef Args MoreArgs;"
                 "extern \"C\" char *copy(char[20]) __attribute__((__malloc__(__builtin_free,1)));", "copy"));
    assert(lower("extern \"C\" { typedef int Callback(int); typedef struct { Callback *fn; } Hook;"
                 "typedef Hook Alias; int invoke(int, const char *, Hook);"
                 "int forward(int n, const char *s, Alias h) { return invoke(n,s,h); }"
                 "Hook produce(int); }", "Callback invoke forward invoke produce"));
    assert(lower("extern \"C\" { struct Buffer; typedef __builtin_va_list Args;"
                 "extern int write(struct Buffer *, const char *, ...) __attribute__((__format__(__printf__,2,3)));"
                 "extern int write(struct Buffer *, const char *, ...) asm(\"sink\");"
                 "extern int read(const char *, Args) __attribute__((__format__(__scanf__,1,0)));"
                 "extern void warn(const char *) __attribute__((__cold__)); }", "write write read warn"));
    for (const char* attr : {"format", "__format__"}) {
        for (const char* family : {"printf", "__printf__", "scanf", "__scanf__"}) {
            auto contract = [=](const char* indices) {
                return std::string("__attribute__((") + attr + "(" + family + "," + indices + ")));";
            };
            const std::string variable = "extern \"C\" int log_args(void *, const char *, ...) ";
            const std::string fixed = "typedef __builtin_va_list Args; "
                                      "extern \"C\" int log_list(const char *, Args) ";
            assert(lower(variable + contract("2,3"), "log_args"));
            assert(lower(fixed + contract("1,0"), "log_list"));
            for (const char* invalid : {"1,3", "0,3", "3,4", "2,2", "2,4", "2,3,4",
                                       "18446744073709551618ULL,3", "2,0x10000000000000003"})
                assert(!lower(variable + contract(invalid)));
            assert(!lower(fixed + contract("1,2")));
        }
    }
    assert(lower("extern \"C\" char *message(const void *, const char *, ...) "
                 "__attribute__((format(__printf__,2,3))) __attribute__((__malloc__));", "message"));
    assert(!lower("extern \"C\" int v(const char *, ...) __attribute__((format(unknown,1,2)));"));
    assert(!lower("extern \"C\" int v(const char *, ...) __attribute__((_format(printf,1,2)));"));
    assert(lower("extern \"C\" { typedef __builtin_va_list A; typedef __builtin_va_list B;"
                 "typedef A B; typedef __builtin_va_list A; extern int prefix; int emit(int,const char*,A);"
                 "int route(const char*,B); extern inline __attribute__((__gnu_inline__))"
                 "int route(const char *s,B ap) { return emit(prefix,s,ap); }"
                 "int wrapper(const char *s,A ap) { return route(s,ap); }}",
                 "emit route _Z_gnu_inline_route emit wrapper _Z_gnu_inline_route"));
    assert(lower("extern \"C\" { int get(); extern int data; int next(int);"
                 "extern inline __attribute__((__gnu_inline__)) int get() { return next(data); }}"
                 "int fetch() { return get(); }", "get next _Z_gnu_inline_get next _Z5fetchv _Z_gnu_inline_get"));
    for (const char *bad : {
        "typedef int A; typedef __builtin_va_list A;",
        "typedef __builtin_va_list A; typedef int A;",
        "typedef __builtin_va_list A; typedef int B; typedef A B;",
        "extern inline __attribute__((__gnu_inline__)) int f() { return 1; }",
        "int f(); extern inline __attribute__((__gnu_inline__)) int f() { return f(); }",
        "int f(); int call(){return f();} extern inline __attribute__((__gnu_inline__)) int f(){return 2;}",
        "int f(); extern inline __attribute__((__gnu_inline__)) int f() { return x; }",
        "int f(); extern inline __attribute__((__gnu_inline__)) long f() { return 2; }",
        "int f(); extern inline __attribute__((__gnu_inline__)) int f() { throw 1; }",
        "int f(); extern inline __attribute__((__always_inline__,__gnu_inline__)) int f() {return 1;}"
    }) assert(!lower(std::string("extern \"C\" { ") + bad + "}"));
    const std::string stream =
        "struct S; typedef struct S S; struct S { int flags; char *cur; char *end; };"
        "extern \"C\" int slow(S *);";
    assert(lower(stream +
                 "extern \"C\" int get(S *p) { return __builtin_expect((p)->cur >= p->end, 0)"
                 " ? slow(p) : *(unsigned char *)(p)->cur++; }"
                 "extern \"C\" int put(S *p, int c){ return (unsigned char)(*p->cur++ = (c)); }"
                 "extern \"C\" int line() { return '\\n'; }",
                 "slow get slow put line"));
    assert(lower(stream + "extern \"C\" { int test(S *__restrict) noexcept;"
                 "extern inline __attribute__((__gnu_inline__)) int __attribute__((__leaf__))"
                 "test(S *p) noexcept { return ((p)->flags & 16) != 0; } }",
                 "slow test _Z_gnu_inline_test"));
    for (const char* bad : {
        "int f(S *s) {return s->missing;}", "int f(S *s) {return s->flags++;}",
        "int f(S *s) {return s->flags = 2;}", "int f(const S *s) {return *s->cur++;}",
        "int f(int *s) {return s->flags;}", "int f(S **s) {return s->flags;}",
        "int f(int x) {return x ? 3;}", "int f(int x) {return x : 3;}",
        "int f(int x) {return (x ? 2) : 3;}", "int f(int x) {return x? : 3;}",
        "int f(int x) {return __builtin_expect(x);}",
        "int f(int x) {return __builtin_expect(x,2);}",
        "int f(int x) {return __builtin_expect(x,x);}",
        "int f() {return 'ab';}", "int f() {return L'a';}",
        "int f(S *) noexcept; extern inline __attribute__((__gnu_inline__)) int f(S *p) noexcept {return slow(p);}",
        "int f(S *); extern inline __attribute__((__gnu_inline__)) int __attribute__((__leaf__)) f(S *p) {return slow(p);}"
    }) assert(!lower(stream + "extern \"C\" {" + bad + "}"));
    assert(lower("typedef decltype(nullptr) Nil; int size(Nil);"
                 "int size(decltype(nullptr) n) { return sizeof(n); }"
                 "int use() { return size(nullptr); } extern \"C\" void *clear() { return nullptr; }",
                 "_Z4sizeDn _Z4sizeDn _Z3usev _Z4sizeDn clear"));
    assert(lower(R"cpp(extern "C" {
        typedef unsigned long Word;
        static inline int pop(unsigned *p) {
            const int bit = __builtin_ffs(*p) - 1;
            *p &= *p - 1;
            return bit;
        }
        void span(Word *w, int *pos, int *size) {
            if (*w == (18446744073709551615UL)) {
                *w = 0; *pos = 0; *size = 64; return;
            }
            *pos = __builtin_ffsl(*w) - 1;
            *size = __builtin_ffsll(~(*w >> *pos)) - 1;
            *w &= ~(((((Word)1) << *size) - 1) << *pos);
        }
        int width(unsigned x) { return x ? 32 - __builtin_clz(x) : 0; }
        int ones(Word x) { return __builtin_popcountll(x); }
        int zeros(const Word *x) { return __builtin_ctzl(*x); }
        void clear(Word *w) { if (*w == 0xffffffffffffffffULL) { *w = 0; return; } }
    })cpp", "pop span width ones zeros clear"));
    for (const char *bad : {
        "int f(unsigned x) { return __builtin_ffsll(x); }",
        "int f(unsigned long x) { return __builtin_clz(x); }",
        "int f(float x) { return __builtin_popcount(x); }",
        "int f(unsigned *x) { return __builtin_ctz(x); }",
        "int f(int x) { return __builtin_ffs(x,x); }",
        "int f(int x) { return __builtin_ffs(*x); }",
        "int f(int x) { return &(__builtin_ffs(x)); }",
        "int f(int x) { return __builtin_ffs(unknown); }",
        "int f() { int a[1] = {1}; return __builtin_ffs(a); }",
        "void f(const unsigned *x) { *x &= *x - 1; }",
        "void f(unsigned *x) { *x &= *x - ; }",
        "void f(unsigned *x) { *x |= 1u << 32; }",
        "void f(unsigned long *x) { *x |= *x ^ (1u << 40); }",
        "void f(unsigned *x) { *x ^= 1u << 2 << 1; }",
        "void f(unsigned *x, int *p) { *p = __builtin_ffs(*x) + 2147483647; }",
        "void f(unsigned *x) { if (*x == 0xffffffff) { *x = 1; } }",
        "void f(unsigned *x) { if (*x == 4294967296UL) { *x = 1; return; } }",
        "void f(unsigned long *x) { *x = 0x10000000000000000; }",
        "void f(unsigned long *x) { *x = 02000000000000000000000; }",
        "void f(unsigned long *x) { *x = 18446744073709551616UL; }"
    }) assert(!lower(bad));
    assert(lower(R"cpp(extern "C" {
        unsigned width(unsigned n) { return n ? 32 - __builtin_clz(n) : 0; }
        unsigned signed_width(int n) {
            if (n >= 0) return width(n);
            else return width(~(unsigned)n);
        }
        typedef unsigned long Word;
        Word field(unsigned start, unsigned count) {
            if (count == 64) return ~(Word)0;
            return (((Word)1 << count) - 1) << start;
        }
    })cpp", "width signed_width width width field"));
    for (const char *bad : {
        "unsigned f(int n) { if (n >= 0) return 1; }",
        "unsigned f(int n) { if (n >= 0) return 1; else 0; }",
        "unsigned f(int n) { if (n = 0) return 1; return 0; }",
        "unsigned f(int *n) { if (n >= 0) return 1; return 0; }",
        "unsigned f(float n) { if (n >= 0) return 1; return 0; }",
        "unsigned f(int n) { if (n >= 0) return missing(n); return 0; }",
        "unsigned f(int n) { if (n >= 0) return g(~(float)n); return 0; }",
        "unsigned f(int n) { if (n >= 0) return g(n,n); return 0; }",
        "unsigned f(long n) { if (n >= 0) return g(n); return 0; }",
        "unsigned f(int n) { if (n >= 0) return g(unknown); return 0; }",
        "unsigned f(int n) { if (n >= 0) return 1; return 0; return 2; }",
        "unsigned f(unsigned n) { if (n == 32) return ~0; return 1u << 32; }"
    }) assert(!lower(std::string("extern \"C\" unsigned g(unsigned); ") + bad));
    assert(lower(R"cpp(extern "C" {
        typedef unsigned Word;
        Word spread(Word bits, unsigned step) {
            Word out = 0;
            for (Word left = (bits), index; ((index) = __builtin_ffs(left) - 1, left); left &= left - 1)
                out |= 1u << (index * step);
            Word index = out;
            return index;
        }
        unsigned long checksum(unsigned long x) {
            unsigned long y = 0;
            for (unsigned long w = x, n; n = __builtin_ffsll(w), w; w &= w - 1u) { y ^= n; }
            return y;
        }
    })cpp", "spread checksum"));
    const std::string counted = R"cpp(extern "C" void combine(unsigned *out,
        const unsigned *a, const unsigned *b, unsigned n) {
        for (unsigned i = 0; i < n; i++) out[i] = a[i] & ~b[i];
    })cpp";
    assert(lower(counted, "combine"));
    assert(lower(R"cpp(extern "C" {
        typedef unsigned long Word;
        void invert(Word *p, unsigned size) {
            for (unsigned j = 0u; j < size; ++j) { p[j] = ~p[j]; }
            for (unsigned j = 0; j < size; j++) p[j] = p[j] | p[j];
        }
    })cpp", "invert"));
    for (auto edit : {std::pair<const char*, const char*>{"unsigned *out", "const unsigned *out"},
                      {"unsigned *out", "unsigned **out"}, {"unsigned *a", "unsigned long *a"},
                      {"unsigned *b", "unsigned b"}, {"unsigned n", "int n"},
                      {"unsigned i", "const unsigned i"}, {"i = 0", "i = 1"},
                      {"i < n", "i <= n"}, {"i < n", "i < i"}, {"i < n", "n < i"},
                      {"i++", "n++"}, {"i++", "i--"}, {"out[i]", "out[n]"},
                      {"out[i]", "a[i]"}, {"a[i]", "a[i++]"}, {"~b[i]", "~b[*i]"},
                      {"a[i] &", "a[i] +" }, {"~b[i]", "unknown[i]"},
                      {"~b[i];", "~b[i]; unsigned x = i;"}}) {
        auto invalid = counted;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(invalid));
    }
    const std::string shift_words = R"cpp(typedef unsigned long Word;
        extern "C" void down(Word *p, unsigned k, unsigned n) {
            if (k == 0) return;
            for (unsigned j = 0; j < n - 1; j++) {
                p[j] = (p[j] >> k) | (p[j+1] << (64 - k));
            }
            p[n-1] = p[n-1] >> k;
        }
        extern "C" void up(Word *p, unsigned k, unsigned n) {
            if (k == 0) return;
            for (int j = n - 1; j > 0; j--) {
                p[j] = (p[j] << k) | (p[j-1] >> ((sizeof(Word)*8) - k));
            }
            p[0] = p[0] << k;
        }
    )cpp";
    assert(lower(shift_words, "down up"));
    for (auto edit : {std::pair<const char*, const char*>{"Word *p", "const Word *p"},
                      {"k == 0", "k == 1"}, {"k == 0", "n == 0"},
                      {"j < n - 1", "j <= n - 1"}, {"j < n - 1", "j < n"},
                      {"p[j+1]", "p[j-1]"}, {"p[j-1]", "p[j+1]"},
                      {"64 - k", "32 - k"}, {"64 - k", "64 - n"},
                      {"sizeof(Word)", "sizeof(unsigned)"}, {"sizeof(Word)*8", "sizeof(Word)*4"},
                      {"p[n-1]", "p[n]"}, {"p[0]", "p[j]"}, {"p[0]", "p[1]"},
                      {"int j = n", "unsigned j = n"}, {"j > 0", "j >= 0"},
                      {"j--", "j++"}, {"p[0] << k", "p[0] >> k"}}) {
        auto invalid = shift_words;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(invalid));
    }
    const std::string move_words = R"cpp(
        void discard_low(Word *p, unsigned k, unsigned n) {
            const unsigned skip = k / 64;
            if (k == 0) return;
            if (skip) {
                unsigned j;
                for (j = 0; j < n - skip; j++) p[j] = p[j+skip];
                while (j < n) p[j++] = 0;
                k %= 64;
            }
            down(p, k, n);
        }
        void discard_high(Word *p, unsigned k, unsigned n) {
            const int skip = k / (sizeof(Word)*8);
            if (k == 0) return;
            if (skip) {
                int j;
                for (j = n-1; j >= skip; j--) { p[j] = p[j-skip]; }
                while (j >= 0) { p[j--] = 0; }
                k %= (sizeof(Word)*8);
            }
            up(p, k, n);
        }
    )cpp";
    assert(lower(shift_words + move_words,
                 "down up _Z11discard_lowPmjj down _Z12discard_highPmjj up"));
    for (auto edit : {std::pair<const char*, const char*>{"k / 64", "n / 64"},
                      {"k / 64", "k / 32"}, {"k / 64", "k / 64 + 1"},
                      {"const int skip", "const unsigned skip"}, {"unsigned j;", "int j;"},
                      {"j < n - skip", "j < n"}, {"p[j+skip]", "p[j-skip]"},
                      {"j >= skip", "j > skip"}, {"p[j-skip]", "p[j+skip]"},
                      {"j >= 0", "j >= 0u"}, {"j >= 0", "j >= skip"},
                      {"p[j++]", "p[j--]"}, {"p[j--]", "p[j++]"},
                      {"k %= 64", "n %= 64"}, {"k %= 64", "k %= 32"},
                      {"down(p, k, n)", "down(p, n, k)"}, {"down(p, k, n)", "down(p, k, j)"},
                      {"down(p, k, n)", "discard_low(p, k, n)"}}) {
        auto invalid = move_words;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(shift_words + invalid));
    }
    const std::string ranges = R"cpp(extern "C" {
        void toggle(unsigned *p, int bit, int last) {
            while (bit <= last) {
                unsigned off = bit % 32;
                unsigned len = ((32-off) < (last-bit+1u) ? (32-off) : (last-bit+1u));
                p[bit/32] ^= (len == 32 ? ~0u : (1u << (len % 32)) - 1u) << off;
                bit += len;
            }
        }
        bool any(const unsigned *p, int bit, int last) {
            while (bit <= last) {
                unsigned off = bit % 32;
                unsigned len = ((32-off) < (last-bit+1u) ? (32-off) : (last-bit+1u));
                if (len == 0 ? ((static_cast<void>(0)), 0) :
                    ((p[bit/32] >> off) & (len == 32 ? ~0u : (1u << (len % 32)) - 1u)))
                    return true;
                bit += len;
            }
            return false;
        }
    })cpp";
    assert(lower(ranges, "toggle any"));
    for (auto edit : {std::pair<const char*, const char*>{"toggle(unsigned", "toggle(const unsigned"},
                      {"int bit", "unsigned bit"}, {"int bit", "const int bit"},
                      {"bit <= last", "bit < last"}, {"bit <= last", "bit <= bit"},
                      {"bit % 32", "bit % 0"}, {"bit % 32", "last % 32"},
                      {"(32-off) :", "(32-len) :"}, {"last-bit+1u", "last-bit+0u"},
                      {"p[bit/32]", "p[last/32]"}, {"p[bit/32]", "p[bit/64]"},
                      {"p[bit/32]", "1u + p[bit/32]"}, {"^=", "="}, {"^=", "+="},
                      {"len % 32", "len % 0"}, {"len % 32", "len + 1 % 32"},
                      {"<< off", "<< len"}, {"<< off", "<< off + 1"},
                      {"<< (len % 32)", "<< (len % 32) + 1"}, {"bit += len", "bit -= len"},
                      {"bit += len", "bit += off"}, {"bit += len", "last += len"},
                      {"static_cast<void>(0)", "static_cast<int>(0)"},
                      {"static_cast<void>(0)", "static_cast<void>(missing())"},
                      {"return true", "return unknown"}, {"return false", "return len"}}) {
        auto invalid = ranges;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(invalid));
    }
    const std::string fields = R"cpp(
extern "C" unsigned sample(const unsigned *p, unsigned bit, unsigned n) {
    unsigned off = bit % 32;
    unsigned a = p[bit / 32] >> off;
    unsigned b = off ? p[(bit + n - 1) / 32] << (32 - off) : 0;
    unsigned bits = a | b;
    return n != 32 ? bits & ((1u << n) - 1) : bits;
}
extern "C" unsigned long sample_pair(const unsigned *p, unsigned bit, unsigned n) {
    unsigned long value = sample(p, bit, n < 32 ? n : 32);
    if (n > 32)
        value |= (unsigned long)sample(p, bit + 32, n - 32) << 32;
    return value;
}
)cpp";
    assert(lower(fields, "sample sample_pair sample sample"));
    for (auto edit : {std::pair<const char*, const char*>{"unsigned *p", "unsigned long *p"},
                      {"unsigned bit", "int bit"}, {"unsigned n", "unsigned *n"},
                      {"bit % 32", "n % 32"}, {"bit % 32", "bit % 64"},
                      {"bit / 32", "bit / 0"}, {"bit / 32", "n / 32"},
                      {"off ?", "n ?"}, {"(bit + n - 1) / 32", "(bit + n - 1 / 32)"},
                      {"bit + n - 1", "bit + n"}, {"32 - off", "32 - n"},
                      {"n != 32", "n == 32"}, {"1u << n", "1u << off"},
                      {"1u << n", "1 << n"}, {"n < 32 ? n", "n < 32 ? bit"},
                      {"n > 32", "n >= 32"}, {"n > 32", "bit > 32"},
                      {"(unsigned long)sample", "(unsigned)sample"},
                      {"bit + 32", "bit - 32"}, {"n - 32", "n - 31"},
                      {"<< 32", "<< 64"}, {"value |=", "value ^="},
                      {"return value", "return bit"}}) {
        auto invalid = fields;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(invalid));
    }
    std::ifstream scan_file("tests/aarch64/cxx-scans.cc");
    assert(scan_file);
    const std::string scans((std::istreambuf_iterator<char>(scan_file)), {});
    assert(lower(scans, "ones high weight ones ones present leading trailing high clipped high trailing"));
    for (auto edit : {std::pair<const char*, const char*>{"unsigned sum", "const unsigned sum"},
                      {"j < size", "j < bits"}, {"(j + 1)", "(j + 2)"},
                      {"<= bits", "< bits"}, {"ones(data[j] &", "high(data[j] &"},
                      {"bits - j * 32", "size - j * 32"}, {"& 31", "& 63"},
                      {"break;", "continue;"}, {"return sum", "return j"},
                      {"j < size; j++", "j <= size; j++"}, {"return true", "return missing"},
                      {"ffs(data[j])", "ffs(data[size])"}, {"size - 1", "size - 2"},
                      {"j >= 0", "j >= 0u"}, {"j--", "j++"}, {"high(data[j])", "high(data[j+1])"},
                      {"bits / 32", "bits / 64"}, {"bits % 32", "bits % 0"},
                      {"if (rest)", "if (words)"}, {"data[words]", "data[rest]"},
                      {"high(top)", "high(words)"}, {"trailing(data, words)", "clipped(data, words)"},
                      {"trailing(data, words)", "trailing(data, rest)"}}) {
        auto invalid = scans;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(invalid));
    }
    std::string walk = "unsigned f(unsigned x) { unsigned out = 0; "
                       "for (unsigned w = x, n; n = __builtin_ffs(w), w; w &= w - 1) "
                       "out ^= n; return out; }";
    assert(lower(walk, "_Z1fj"));
    for (auto change : {std::pair<const char*, const char*>{"w = x", "w = w"},
                        {"w = x", "w = missing"}, {"w = x, n", "w = x, x"},
                        {"unsigned w", "const unsigned w"}, {"n = __", "x = __"},
                        {"ffs(w)", "ffs(n)"}, {"ffs(w)", "ffsll(w)"},
                        {"ffs(w), w", "ffs(w), n"}, {"w &= w", "x &= w"},
                        {"w &= w", "w |= w"}, {"w &= w", "w &= x"},
                        {"w - 1", "w - 2"}, {"out ^=", "w ^="}, {"out ^=", "n ^="},
                        {"out ^=", "out +="}, {"return out", "return n"}}) {
        auto invalid = walk;
        invalid.replace(invalid.find(change.first), strlen(change.first), change.second);
        assert(!lower(invalid));
    }
    assert(lower("static inline unsigned swap(unsigned x) { (static_cast<void>(0));"
                 "return __builtin_bswap32(x); } unsigned trigger() { return swap(3); }",
                 "_ZL4swapj _Z7triggerv _ZL4swapj"));
    assert(lower(R"cpp(extern "C" {
        static __inline unsigned short flip(unsigned short x) { return __builtin_bswap16(x); }
        __extension__ static inline int copy(int x) { return x; }
        extern "C++" { static int run(int x) { return copy(x); } }
        int entry(unsigned short x) { return run(flip(x)); }
    })cpp", "flip copy _ZL3runi copy entry _ZL3runi flip"));
    for (const char* bad : {
        "extern \"C\" static int f() { return 1; }",
        "extern \"C\" { extern static int f(); }",
        "extern \"C\" { int f(); static int f() { return 1; } }",
        "extern \"C\" { static inline int f() { return missing(); } }",
        "extern \"C\" { static int f(int); static int f(float x) { return x; } }",
        "extern \"C\" { static int f() { return 1; } static int f() { return 2; } }"
    }) assert(!lower(bad));
    for (const char* bad : {
        "typedef decltype(0) Nil;", "typedef decltype(nullptr + 1) Nil;", "typedef decltype() Nil;",
        "int f(decltype(nullptr)); int f(void *);", "int f(decltype(nullptr)); int y(){ return f(1); }",
        "int f(decltype(nullptr) x) { return x+1; }", "int f(){ return nullptr; }",
        "decltype(nullptr) f(){ return 5; }", "thread_local decltype(nullptr) n = 2;",
        "extern \"C\" decltype(nullptr) n = 1;", "void f(){ (static_cast<int>(1)); }",
        "void f(){ (static_cast<void>(unknown())); }", "int f(float x){return __builtin_bswap32(x);}",
        "unsigned f(unsigned x){ return __builtin_bswap64(x); }"
    }) assert(!lower(bad));
    assert(lower(R"cpp(typedef union {
    __extension__ unsigned long long whole;
    struct { unsigned low; unsigned high; } halves;
} Counter;
struct State;
struct State { Counter flag; struct State *next; int lock; };
union Slot { struct State data; char reserve[16]; };
typedef struct { union Slot queue[2]; unsigned tail; } Buffer;
extern "C" int buffer_size() { return sizeof(Buffer); }
)cpp", "buffer_size"));
    std::string forward_tags;
    for (int i = 1; i < 64; ++i)
        forward_tags += "struct Forward" + std::to_string(i) + ";";
    assert(lower(forward_tags + "struct Last { int x; }; typedef struct { struct Last v; } Box;"));
    assert(!lower(forward_tags + "struct Last; typedef struct { struct Last v; } Box;"));
    for (const char* bad : {
        "struct A; struct B { struct A value; };",
        "struct A { struct A value; };",
        "struct A { struct { struct A value; } nested; };",
        "struct A { int x; }; struct B { union A value; };",
        "struct A { int x; __extension__ };",
        "struct A { __extension__ int method(); };",
        "struct A { __extension__ int x; int x; };"
    }) assert(!lower(bad));
    assert(lower(R"cpp(typedef volatile int Lock;
typedef int volatile Lock;
typedef Lock Alias;
typedef const Alias Readonly;
static_assert(sizeof(Alias) == 4);
static_assert(alignof(Readonly) == 4);
int same_lock(const Alias *a, const volatile int *b) { return a == b; }
int other_lock(volatile int *a, int volatile *b) { return a != b; }
extern "C" int lock_size() { return sizeof(Lock) + alignof(Readonly); }
extern "C" int try_lock(Lock *) noexcept;
int handle(volatile int **);
int value(volatile int);
)cpp", "_Z9same_lockPVKiS0_ _Z10other_lockPViS0_ lock_size try_lock _Z6handlePPVi _Z5valuei"));
    for (const char* bad : {
        "typedef int Lock;", "typedef volatile unsigned Lock;",
        "volatile int main();", "typedef volatile volatile int VV;",
        "typedef volatile int volatile VV;", "typedef volatile void V;",
        "int f(Lock *); int f(int *);", "int f(const Lock *); int f(Lock *);",
        "int f(Lock *p) { return *p; }", "int f(Lock x) { return x; }",
        "int f(Lock *a, int *b) { return a == b; }",
        "int f(Lock *a, Lock *b) { return *a == *b; }",
        "extern \"C\" int spin(Lock *); int work() { return spin(nullptr); }",
        "int work() { Lock n = 1; return n; }", "struct A { Lock n; };",
        "typedef int *Ptr; typedef volatile Ptr VP;"
    }) assert(!lower(std::string("typedef volatile int Lock;") + bad));
    assert(lower(R"cpp(extern "C" {
    typedef unsigned long Size;
    void *allocate(Size, Size) noexcept __attribute__((__malloc__))
        __attribute__((__alloc_align__(1))) __attribute__((__alloc_size__(2)));
    void *resize(void *, Size, Size) noexcept __attribute__((__warn_unused_result__))
        __attribute__((__alloc_size__(2,3)));
    void fail() noexcept __attribute__((__noreturn__)) __attribute__((__cold__));
    void *request(Size n) { return resize(allocate(16, n), 2, n); }
}
)cpp", "allocate resize fail request resize allocate"));
    assert(lower(R"cpp(extern "C" {
    typedef unsigned long Size;
    void *resize(void *, Size, Size) noexcept __attribute__((__warn_unused_result__))
        __attribute__((__alloc_size__(2,3))) __attribute__((__malloc__(__builtin_free, 1)));
    void *resize(void *, Size, Size) noexcept __attribute__((__malloc__(resize, 1)));
}
)cpp", "resize resize"));
    for (const char* bad : {
        "void *f(int) __attribute__((__alloc_size__(0)));",
        "void *f(int) __attribute__((__alloc_size__(2)));",
        "void *f(int) __attribute__((__alloc_size__()));",
        "void *f(int) __attribute__((__alloc_size__(1,1,1)));",
        "void *f(int) __attribute__((__alloc_align__(1,1)));",
        "void *f(int *) __attribute__((__alloc_size__(1)));",
        "void *f(int a[2]) __attribute__((__alloc_size__(1)));",
        "void *f(int,double) __attribute__((__alloc_size__(1,2)));",
        "void *f(float) __attribute__((__alloc_align__(1)));",
        "int f(int) __attribute__((__alloc_size__(1)));",
        "void *f(void *) __attribute__((__malloc__(f,1)));",
        "void release(int *); char *f(int) __attribute__((__malloc__(release,1)));",
        "void f() __attribute__((__warn_unused_result__));",
        "int f() __attribute__((__warn_unused_result__)); int f(); void g() { f(); }",
        "int f() __attribute__((__noreturn__));",
        "void f() __attribute__((__noreturn__)); void f() { return; }"
    }) assert(!lower(std::string("extern \"C\" {") + bad + "}"));
    assert(lower(R"cpp(extern "C" {
    int finish(void (*fn)(void)) noexcept __attribute__((__nonnull__(1)));
    extern "C++" int finish_fast(void (*fn)(void)) noexcept __asm__("fast_end")
        __attribute__((__nonnull__(1)));
    int notify(void (*fn)(int status, void *arg), void *arg) noexcept;
    typedef int (*Compare)(const void *, const void *);
    typedef Compare CompareAlias;
    typedef int (*CompareWith)(const void *, const void *, void *);
    void arrange(void *, unsigned long, CompareAlias) __attribute__((__nonnull__(1,3)));
    void arrange_with(void *, unsigned long, CompareWith, void *);
}
)cpp", "finish finish_fast notify arrange arrange_with"));
    assert(lower("extern \"C\" int run(void (*)(int), int (*)(void *));", "run"));
    for (const char* bad : {
        "typedef int (*F)(int x, int x);", "typedef int (*F)(void, int);",
        "typedef int (*F)(int,...);", "typedef int (**F)(int);",
        "typedef int (*F)(int); int f() { return F; }",
        "typedef int (*F)(int); int f(F previous) { return previous(2); }",
        "int f(void (*c)(int), int c);", "int f(void (*c)(int), int (*c)(int));",
        "int f(void (*c)(int, int (*)(int)));",
        "int f(void (*c)(int)); int f(int);", "int f(int); int f(void (*c)(int));",
        "int f(void (*c)(int)); int g() { return f(nullptr); }",
        "int f(void (*c)(int)) __attribute__((__nonnull__(2)));",
        "void *f(void (*c)(int)) __attribute__((__alloc_size__(1)));",
        "extern \"C++\" int f(void (*c)(int));"
    }) assert(!lower(std::string("extern \"C\" {") + bad + "}"));
    assert(lower(R"cpp(typedef int Word __attribute__((mode(word)));
typedef unsigned int Index;
namespace integer {
    using ::Word;
    using ::Index;
    Word offset(Word n, Index i) { return n + i; }
}
namespace integer { using ::Word; }
integer::Word adjust(integer::Word n) { return integer::offset(n, 3); }
)cpp", "_ZN7integer6offsetElj _Z6adjustl _ZN7integer6offsetElj"));
    assert(lower("typedef int I; namespace A { using ::I; } namespace B { using ::I; }"
                 "int f(A::I, B::I);", "_Z1fii"));
    for (const char* bad : {
        "namespace A { using ::missing; }", "namespace A { using : :I; }",
        "namespace A { using I; }", "namespace A { using ::I }",
        "namespace A { using ::I::J; }", "namespace A { typedef long I; using ::I; }",
        "namespace A { using ::I; typedef long I; }", "namespace A { int I(); using ::I; }",
        "namespace A { using ::I; } namespace B { int f(B::I); }"
    }) assert(!lower(std::string("typedef int I;") + bad));
    assert(lower(R"cpp(int shift(int);
extern "C" int read_code(int);
extern "C++" { namespace api __attribute__((__visibility__("default"))) {
    using ::shift;
    using ::read_code;
    int relay(int x) { return shift(read_code(x)); }
} }
namespace api { using ::shift; }
int shift(int x) { return x + 1; }
extern "C" int run(int x) { return api::shift(api::read_code(x)); }
)cpp", "_Z5shifti read_code _ZN3api5relayEi _Z5shifti read_code _Z5shifti run _Z5shifti read_code",
                 gpu_cxx::source_tail, false, false, "\"default\""));
    assert(lower(R"cpp(extern "C" {
    struct Channel;
    typedef struct Channel Handle;
    typedef struct { long offset; int index; } Position;
    int dispatch(Handle *, Position);
}
namespace bridge {
    using ::Handle;
    using ::Position;
    using ::dispatch;
}
namespace api {
    using ::bridge::Handle;
    using ::bridge::Position;
    using ::bridge::dispatch;
}
struct Channel { int status; };
extern "C" int forward_record(api::Handle *p, api::Position pos) { return api::dispatch(p, pos); }
extern "C" int state(const bridge::Handle *p) { return p->status; }
extern "C" unsigned width() { return sizeof(api::Position); }
)cpp", "dispatch forward_record dispatch state width"));
    assert(lower("namespace A { typedef int Code; Code test(Code); }"
                 "namespace B { using ::A::Code; using ::A::test; }"
                 "extern \"C\" int relay(B::Code x) { return B::test(x); }",
                 "_ZN1A4testEi relay _ZN1A4testEi"));
    const std::string tagged_alloc = R"cpp(struct Entry;
typedef struct Entry View;
struct Entry;
typedef struct Entry Owner;
struct Entry { unsigned code; };
extern "C" {
    int dispose(Owner *p);
    View *create(unsigned code) __attribute__((__malloc__)) __attribute__((__malloc__(dispose, 1)));
    Owner *obtain(unsigned n) { return create(n); }
    int finish(View *v) { return dispose(v); }
}
)cpp";
    assert(lower(tagged_alloc, "dispose create obtain create finish dispose"));
    auto edit_alloc = [&](const std::string& from, const std::string& to) {
        auto program = tagged_alloc;
        size_t at = program.find(from);
        assert(at != std::string::npos);
        return program.replace(at, from.size(), to);
    };
    for (const auto& bad : {
        edit_alloc("typedef struct Entry Owner;", "typedef struct Other Owner;"),
        edit_alloc("typedef struct Entry Owner;", "typedef union Other Owner;"),
        edit_alloc("Owner *p", "const Owner *p"),
        edit_alloc("Owner *p", "Owner **p"),
        edit_alloc("Owner *p", "Owner *p, ..."),
        edit_alloc("dispose, 1", "dispose, 2"),
        edit_alloc("Owner *obtain", "struct Other *obtain"),
        edit_alloc("unsigned n", "unsigned long n"),
        edit_alloc("View *v", "struct Other *v"),
        edit_alloc("View *v", "const View *v"),
        edit_alloc("dispose(v)", "dispose(v + 1)"),
        edit_alloc("dispose(v)", "dispose(1)"),
        edit_alloc("dispose(v)", "dispose(create(3))"),
        edit_alloc("View *create", "int earlier(Owner *p) { return dispose(p); } View *create")
    }) assert(!lower(bad));
    assert(lower(edit_alloc("Owner *p", "struct Entry *p"), "dispose create obtain create finish dispose"));
    assert(lower(edit_alloc("typedef struct Entry Owner;", "typedef struct Entry *Ref; typedef struct Entry Owner;")
                     .append("extern \"C\" int direct(Ref p) { return dispose(p); }"),
                 "dispose create obtain create finish dispose direct dispose"));
    assert(lower("extern \"C\" { typedef union Key A; typedef union Key B; void release(A *);"
                 "B *make() __attribute__((__malloc__(release,1))); }", "release make"));
    assert(!lower("extern \"C\" { void release(struct A *); struct B *make() __attribute__((__malloc__(release,1))); }"));
    assert(!lower("extern \"C\" { typedef struct A *P; typedef struct B *Q;"
                  "void release(P); Q make() __attribute__((__malloc__(release,1))); }"));
    assert(!lower("extern \"C\" { typedef struct { int x; } A; typedef struct { int x; } B;"
                  "void release(A *); B *make() __attribute__((__malloc__(release,1))); }"));
    assert(!lower("extern \"C\" { typedef struct X *Ref; void drop(struct X *);"
                  "Ref make() __attribute__((__malloc__(drop,1))); void bad(char *p) { drop(p); } }"));
    assert(!lower(tagged_alloc + "namespace api { using ::dispose; }"
                  "extern \"C\" int bad(char *p) { return api::dispose(p); }"));
    std::string tag_limit;
    for (unsigned i = 0; i < 63; ++i) tag_limit += "struct Spare" + std::to_string(i) + ";";
    assert(lower(tag_limit + edit_alloc("Owner *p", "struct Entry *p"),
                 "dispose create obtain create finish dispose"));
    assert(!lower(tag_limit + "struct Extra;" + tagged_alloc));
    const std::string relative = R"cpp(extern "C" int transform(int);
namespace base {
    typedef int Number;
    using ::transform;
    Number step(Number x) { return transform(x) + 1; }
}
namespace base { using base::step; using base::transform; using base::Number; }
namespace layer { using base::Number; using base::transform; using base::step; }
namespace layer { using layer::Number; using layer::transform; using layer::step; }
namespace final_api { using layer::transform; using layer::Number; }
extern "C" int via_layer(layer::Number x) { return layer::step(x); }
extern "C" int via_import(final_api::Number x) { return final_api::transform(x); }
)cpp";
    assert(lower(relative, "transform _ZN4base4stepEi transform via_layer _ZN4base4stepEi via_import transform"));
    assert(lower("namespace A { typedef int T; } namespace B { typedef int A; using ::A::T; }"
                 "static_assert(sizeof(B::T) == 4);"));
    assert(lower("typedef struct { long n; } Record; namespace Source { using ::Record; }"
                 "namespace Copy { using Source::Record; using Copy::Record; }"
                 "extern \"C\" unsigned width() { return sizeof(Copy::Record); }", "width"));
    for (const char* bad : {
        "namespace other { using missing::transform; }",
        "namespace other { using other::transform; }",
        "namespace other { using base: :step; }",
        "namespace other { using base::step::extra; }",
        "namespace other { using base::absent; }",
        "namespace other { typedef int base; using base::transform; }",
        "namespace other { using transform; }",
        "namespace other { typedef float Number; using base::Number; }",
        "namespace other { int step(int); using base::step; }",
        "namespace layer { using layer::transform }",
        "namespace layer { using layer::transform; int transform(int); }",
        "namespace other { using layer::transform; int f(){ return transform(); } }"
    }) assert(!lower(relative + bad));
    assert(!lower("char *find(char *, int) asm(\"search\"); namespace A { using ::find; }"
                  "const char *find(const char *, int) asm(\"search\"); namespace A { using A::find; }"));
    const std::string import_types =
        "struct Tag; typedef struct Tag Handle; typedef struct { int n; } Item;"
        "typedef struct { int n; } Other; extern \"C\" int use(Item);"
        "namespace A { using ::Handle; using ::Item; using ::use; }";
    assert(lower(import_types + "namespace A { using ::Handle; using ::Item; }"
                 "extern \"C\" int run(A::Item x) { return A::use(x); }", "use run use"));
    for (const char* bad : {
        "extern \"C\" int f(A::Handle x);",
        "extern \"C\" int f(A::Handle *x) { return x->n; }",
        "extern \"C\" int f(Other x) { return A::use(x); }",
        "extern \"C\" int f(A::Item *x) { return A::use(x); }",
        "namespace B { using ::A::Other; }",
        "namespace B { using ::A: :Item; }",
        "namespace B { using ::A::use::extra; }",
        "namespace B { using ::A::Item; typedef int Item; }",
        "namespace B { typedef int Item; using ::A::Item; }",
        "namespace B { int use(int); using ::A::use; }",
        "namespace C { int use(int); } namespace B { using ::A::use; using ::C::use; }",
        "typedef int Callback(int); namespace B { using ::Callback; }"
    }) assert(!lower(import_types + bad));
    assert(lower(import_types + "using A::Item; using ::A::Handle; using A::use; using ::A::use;"
                 "extern \"C\" int run(Item x) { return use(x); }", "use run use"));
    assert(lower("typedef int Code; namespace A { using ::Code; } using A::Code; Code code();",
                 "_Z4codev"));
    for (const char* bad : {
        "using Missing::use;", "using A::missing;", "using A::Other;",
        "using A::Item", "using ::Item;", "using : :A::Item;", "using A: :Item;",
        "using A::Item::extra;", "using A::use as call;",
        "namespace B { typedef int X; } using B::X;",
        "typedef int Code; namespace B { typedef long Code; } using B::Code;",
        "namespace B { int use(int); } using B::use;",
        "int f(int); namespace B { inline long f(long x) { return __builtin_labs(x); } } using B::f;"
    }) assert(!lower(import_types + bad));
    const std::string pair_source = R"cpp(extern "C" {
    typedef struct { int left; int right; } Small;
    typedef struct { long left; long right; } Large;
    Small split(int, int) noexcept(true);
    Large expand(long, long) noexcept(true) __attribute__((__const__));
}
namespace math {
    using ::Large;
    using ::split;
    using ::expand;
    inline Large split(long x, long y) noexcept { return expand(x, y); }
}
typedef struct { long long whole; long long fraction; } Wide;
namespace extra {
    using ::Wide;
    inline Wide split(long long x, long long y) {
        Wide out;
        out.whole = x / y;
        out.fraction = x % y;
        return out;
    }
}
namespace math { using ::extra::split; }
extern "C" Small compact(int x, int y) { return math::split(x, y); }
extern "C" Large full(long x, long y) { return math::split(x, y); }
extern "C" Wide combined(long long x, long long y) { return math::split(x, y); }
extern "C" Wide original(long long x, long long y) { return extra::split(x, y); }
)cpp";
    assert(lower(pair_source, "split expand _ZN4mathL5splitEll expand _ZN5extraL5splitExx "
                 "compact split full _ZN4mathL5splitEll combined _ZN5extraL5splitExx "
                 "original _ZN5extraL5splitExx"));
    assert(lower(pair_source + R"cpp(
        using math::split;
        using ::math::split;
        extern "C" Small first(int x, int y) { return split(x, y); }
        extern "C" Large second(long x, long y) { return split(x, y); }
        extern "C" Wide third(long long x, long long y) { return split(x, y); }
    )cpp", "split expand _ZN4mathL5splitEll expand _ZN5extraL5splitExx "
            "compact split full _ZN4mathL5splitEll combined _ZN5extraL5splitExx "
            "original _ZN5extraL5splitExx first split second _ZN4mathL5splitEll third _ZN5extraL5splitExx"));
    assert(!lower(pair_source, "", 0));
    auto reject_pair = [&](const std::string& from, const std::string& to) {
        std::string source = pair_source;
        size_t offset = source.find(from);
        assert(offset != std::string::npos);
        source.replace(offset, from.size(), to);
        assert(!lower(source));
    };
    reject_pair("long right;", "long long right;");
    reject_pair("long right;", "long right[1];");
    reject_pair("long right;", "long right; long third;");
    reject_pair("struct { long", "union { long");
    reject_pair("Large expand", "Small expand");
    reject_pair("Large expand", "typedef struct { long left; long right; } Other; Other expand");
    reject_pair("expand(long, long)", "expand(long, long long)");
    reject_pair("expand(long, long)", "expand(long, long, ...)");
    reject_pair("expand(long, long) noexcept(true)", "expand(long, long)");
    reject_pair("Large split(long x, long y)", "Small split(int x, int y)");
    reject_pair("long y) noexcept", "long long y) noexcept");
    reject_pair("noexcept {", "noexcept(false) {");
    reject_pair("expand(x, y)", "split(x, y)");
    reject_pair("expand(x, y)", "unknown(x, y)");
    reject_pair("expand(x, y)", "expand(y, x)");
    reject_pair("expand(x, y)", "expand(x, x)");
    reject_pair("expand(x, y)", "expand(x, y+1)");
    reject_pair("expand(x, y);", "expand(x, y); return expand(x, y);");
    reject_pair("full(long x, long y)", "full(int x, int y)");
    reject_pair("full(long x, long y)", "full(long x, int y)");
    reject_pair("full(long x, long y)", "full(long x, long y, long z)");
    reject_pair("Large full", "Small full");
    reject_pair("Wide out;", "Large out;");
    reject_pair("long long fraction;", "long fraction;");
    reject_pair("out.whole =", "out.fraction =");
    reject_pair("out.fraction =", "out.whole =");
    reject_pair("out.fraction =", "out.unknown =");
    reject_pair("out.fraction = x % y;", "");
    reject_pair("out.whole = x / y;", "out.whole = x / x;");
    reject_pair("x % y", "y % x");
    reject_pair("x % y", "x / y");
    reject_pair("return out;", "return x;");
    reject_pair("using ::extra::split;", "using ::extra::split; using ::extra::split;");
    reject_pair("using ::extra::split;", "using ::missing::split;");
    reject_pair("using ::extra::split;", "");
    reject_pair("Wide combined", "Large combined");
    reject_pair("long long x, long long y) { return extra", "long x, long y) { return extra");
    reject_pair("namespace math { using ::extra::split; }",
                "namespace math { using ::extra::split; } namespace more { using ::math::split; }");
    std::string collision = pair_source;
    for (size_t i; (i = collision.find("long long")) != std::string::npos;)
        collision.replace(i, 9, "long");
    assert(!lower(collision));
    const std::string unary = R"cpp(extern "C" int score(int x) noexcept(true) __attribute__((__const__));
extern "C++" {
namespace math __attribute__((__visibility__("default"))) {
    using ::score;
    inline long score(long x) { return __builtin_labs(x); }
    inline long long score(long long x) { return __builtin_llabs(x); }
    inline constexpr double score(double x) { return __builtin_fabs(x); }
    inline constexpr float score(float x) { return __builtin_fabsf(x); }
}
}
extern "C" int small(short x) { return math::score(x); }
extern "C" int word(int x) { return math::score(x); }
extern "C" long wide(long x) { return math::score(x); }
extern "C" long long wider(long long x) { return math::score(x); }
extern "C" float single(float x) { return math::score(x); }
extern "C" double twice(double x) { return math::score(x); }
)cpp";
    assert(lower(unary, "score _ZN4mathL5scoreEl _ZN4mathL5scoreEx _ZN4mathL5scoreEd __builtin_fabs "
                 "_ZN4mathL5scoreEf __builtin_fabsf small score word score wide _ZN4mathL5scoreEl "
                 "wider _ZN4mathL5scoreEx single _ZN4mathL5scoreEf twice _ZN4mathL5scoreEd"));
    assert(!lower(unary, "", gpu_cxx::source_tail, false, true));
    const std::string snapshot = R"cpp(
        extern "C" int score(int);
        namespace math { using ::score; inline long score(long x) { return __builtin_labs(x); } }
        using math::score;
        namespace math { inline double score(double x) { return __builtin_fabs(x); } }
    )cpp";
    assert(lower(snapshot + R"cpp(
        extern "C" int word(short x) { return score(x); }
        extern "C" long wide(long x) { return score(x); }
        extern "C" double real(double x) { return math::score(x); }
    )cpp", "score _ZN4mathL5scoreEl _ZN4mathL5scoreEd __builtin_fabs "
            "word score wide _ZN4mathL5scoreEl real _ZN4mathL5scoreEd"));
    assert(!lower(snapshot + "double later(double x) { return score(x); }"));
    assert(lower("namespace N { inline float f(float x) { return __builtin_fabsf(x); }"
                 "inline double f(double x) { return __builtin_fabs(x); }"
                 "float g(float x) { return f(x); } }",
                 "_ZN1NL1fEf __builtin_fabsf _ZN1NL1fEd __builtin_fabs _ZN1N1gEf _ZN1NL1fEf"));
    assert(lower("namespace N { inline int f(int x) { return __builtin_abs(x); }"
                 "inline double f(double x) { return __builtin_fabs(x); }"
                 "double g(float x) { return f(x); } }"
                 "int test(char16_t x) { return 1; }",
                 "_ZN1NL1fEi _ZN1NL1fEd __builtin_fabs _ZN1N1gEf _ZN1NL1fEd _Z4testDs"));
    assert(lower("int f(int); namespace N { using ::f; inline long f(long y) { return __builtin_labs(y); } }"
                 "int test(unsigned short y) { return N::f(y); }", "_Z1fi _ZN1NL1fEl _Z4testt _Z1fi"));
    for (const char* bad : {
        "namespace math { inline int score(int x) { return __builtin_abs(x); } }",
        "namespace math { inline long score(long x) { return __builtin_labs(x); } }",
        "int f(unsigned x) { return math::score(x); }",
        "int f(long x) { return math::score(x); }",
        "int f(int *x) { return math::score(x); }",
        "int f(int x) { return math::score(x + 1); }",
        "int f(int x) { return math::score(x, x); }",
        "int f(int x) { return math::score(); }",
        "int f(int x) { return math::score; }"
    }) assert(!lower(unary + bad));
    for (const char* bad : {
        "inline long f(int x) { return __builtin_labs(x); }",
        "inline long f(long x) { return __builtin_llabs(x); }",
        "inline long f(long x) { return __builtin_labs(y); }",
        "inline long f(long x) { return __builtin_labs(x++); }",
        "inline long f(long x) { return __builtin_labs(x); return 1; }",
        "inline float f(float x) { return __builtin_fabs(x); }",
        "inline long double f(long double x) { return __builtin_fabs(x); }",
        "inline double f(double x) { return __builtin_fabsl(x); }",
        "inline long double f(double x) { return __builtin_fabsl(x); }",
        "inline long double f(long double x) { return __builtin_fabsl(x + x); }",
        "inline long double f(long double x) { return __builtin_fabsl(x, x); }",
        "inline long double f(long double x) { return __builtin_fabsl(y); }",
        "inline _Float128 f(_Float128 x) { return __builtin_fabsl(x); }",
        "inline long double f(long double __builtin_fabsl) { return __builtin_fabsl(__builtin_fabsl); }",
        "inline long f(long __builtin_labs) { return __builtin_labs(__builtin_labs); }",
        "inline long f(volatile long x) { return __builtin_labs(x); }"
    }) assert(!lower(std::string("namespace N { ") + bad + " }"));
    const std::string quad = R"cpp(extern "C" int abs(int);
namespace std {
    using ::abs;
    inline constexpr double abs(double x) { return __builtin_fabs(x); }
    inline constexpr long double abs(long double x) { return __builtin_fabsl(x); }
}
)cpp";
    assert(lower(quad + R"cpp(
extern "C" long double wide(long double x) { return std::abs(x); }
long double direct(long double y) { return __builtin_fabsl(y); }
double twice(double x) { return std::abs(x); }
int word(int x) { return std::abs(x); }
)cpp", "abs _ZStL3absd __builtin_fabs _ZStL3abse __builtin_fabsl "
       "wide __builtin_fabsl _Z6directe __builtin_fabsl _Z5twiced _ZStL3absd _Z4wordi abs"));
    for (const char* bad : {
        "long double f(long double x) { return std::abs(x) + x; }",
        "long double f(long double x) { return std::abs(x, x); }",
        "long double f(long double x) { return std::__builtin_fabsl(x); }",
        "long double f(long double x) { return __builtin_fabs(x); }",
        "long double f(long double x) { return __builtin_fabsl(x); return x; }",
        "long double f(long double x, ...) { return std::abs(x); }",
        "long double f(volatile long double x) { return std::abs(x); }",
        "long double f(long double *x) { return std::abs(x); }",
        "long double f(double x) { return std::abs(x); }",
        "double f(long double x) { return std::abs(x); }",
        "long double f(long double x) { return x; }",
        "namespace std { inline long double abs(long double y) { return __builtin_fabsl(y); } }"
    }) assert(!lower(quad + bad));
    const std::string wide_abs = quad + R"cpp(
namespace std {
  __extension__ inline constexpr __int128
  abs(__int128 __x) { return __x >= 0 ? __x : -__x; }
}
)cpp";
    assert(lower(wide_abs + R"cpp(
__int128 magnitude(__int128 x) { return std::abs(x); }
__int128 direct(__int128 y) { return y >= 0 ? y : -y; }
long double wide(long double x) { return std::abs(x); }
int word(int x) { return std::abs(x); }
)cpp", "abs _ZStL3absd __builtin_fabs _ZStL3abse __builtin_fabsl _ZStL3absn "
       "_Z9magnituden _ZStL3absn _Z6directn _Z4widee __builtin_fabsl _Z4wordi abs",
       gpu_cxx::source_tail, false, true));
    for (const char* bad : {
        "unsigned __int128 f(__int128 x) { return x >= 0 ? x : -x; }",
        "__uint128_t f(__uint128_t x) { return x >= 0 ? x : -x; }",
        "__int128 f(__uint128_t x) { return x >= 0 ? x : -x; }",
        "__int128 f(volatile __int128 x) { return x >= 0 ? x : -x; }",
        "__int128 f(long x) { return x >= 0 ? x : -x; }",
        "long f(__int128 x) { return x >= 0 ? x : -x; }",
        "__int128 f(__int128 x, __int128 y) { return x >= 0 ? x : -x; }",
        "__int128 f(__int128 x) { return y >= 0 ? x : -x; }",
        "__int128 f(__int128 x) { return x >= 0 ? y : -x; }",
        "__int128 f(__int128 x) { return x >= 0 ? x : -y; }",
        "__int128 f(__int128 x) { return x <= 0 ? x : -x; }",
        "__int128 f(__int128 x) { return x >= 1 ? x : -x; }",
        "__int128 f(__int128 x) { return x >= 0u ? x : -x; }",
        "__int128 f(__int128 x) { return x >= 0 ? -x : x; }",
        "__int128 f(__int128 x) { return x >= 0 ? x++ : -x; }",
        "__int128 f(__int128 x) { return x >= 0 ? x : -x + 1; }",
        "__int128 f(__int128 x) { return x >= 0 ? x : -x; return x; }",
        "__int128 f(__int128 x) { return __builtin_llabs(x); }"
    }) assert(!lower(std::string("namespace N { __extension__ inline constexpr ") + bad + " }"));
    for (const char* bad : {
        "__int128 f(__int128 x) { return std::abs(x) + x; }",
        "__int128 f(__int128 x) { return std::abs(x++); }",
        "__int128 f(__int128 x) { return std::abs(y); }",
        "__int128 f(__int128 x) { return __builtin_fabsl(x); }",
        "__int128 f(__int128 x) { return x; }",
        "__int128 f(__int128 x, ...) { return std::abs(x); }",
        "__int128 f(__int128 x[]) { return std::abs(x); }",
        "__int128 f(long x) { return std::abs(x); }",
        "__int128 f(__uint128_t x) { return std::abs(x); }",
        "long f(__int128 x) { return std::abs(x); }",
        "namespace std { inline __int128 abs(__int128 x) { return x >= 0 ? x : -x; } }"
    }) assert(!lower(wide_abs + bad));
    assert(!lower(quad + "__int128 f(__int128 x) { return std::abs(x); }"));
    const std::string imported_search = R"cpp(char *find(char *,int) noexcept asm("entry");
const char *find(const char *,int) noexcept asm("entry");
namespace lookup { using ::find; }
)cpp";
    assert(lower(imported_search +
                 "extern \"C\" const char *read(const char *s) { return lookup::find(s, 1); }"
                 "extern \"C\" char *write(char *s) { return lookup::find(s, 2); }",
                 "_Z4findPci _Z4findPKci read _Z4findPKci write _Z4findPci"));
    assert(!lower(imported_search +
                  "extern \"C\" char *read(const char *s) { return lookup::find(s, 1); }"));
    for (const char* bad : {
        "int f(int); namespace A { using ::f; int f(int); }",
        "int f(int); namespace A { int f(int); using ::f; }",
        "int f(int); namespace A { using ::f; } namespace B { int g() { return B::f(2); } }",
        "int f(int); namespace A { using ::f; } int g() { return A::f(); }",
        "int main(); namespace A { using ::main; }",
        "extern \"C\" int f(); namespace A { using ::f; } int g() { return A::f(); }"
        "extern \"C\" { extern inline __attribute__((__gnu_inline__)) int f() { return 2; } }",
        "char *f(char *) asm(\"x\"); namespace A { using ::f; } const char *f(const char *) asm(\"x\");"
        "extern \"C\" const char *g(const char *s) { return A::f(s); }"
    }) assert(!lower(bad));
    const std::string shifts = R"cpp(extern "C++" {
namespace octets {
    enum class Unit : unsigned char {};
    template<typename T> struct Gate {};
    template<> struct Gate<int> { using type = Unit; };
    template<> struct Gate<unsigned long> { using type = Unit; };
    template<typename T> using Enabled = typename Gate<T>::type;
    template<typename N> [[__gnu__::__always_inline__]]
    constexpr Enabled<N> operator<<(Unit value, N count) noexcept
    { return (Unit)(unsigned char)((unsigned)value << count); }
    template<typename N> [[__gnu__::__always_inline__]]
    constexpr Enabled<N> operator>>(Unit value, N count) noexcept
    { return (Unit)(unsigned char)((unsigned)value >> count); }
    static_assert((unsigned)((Unit)255 << 4) == 240);
}
namespace words {
    enum class Unit : unsigned short {};
    template<class T> struct Gate {};
    template<> struct Gate<int> { using type = Unit; };
    template<class T> using Enabled = typename Gate<T>::type;
    template<class K> [[__gnu__::__always_inline__]]
    constexpr Enabled<K> operator<<(Unit data, K bits) noexcept
    { return (Unit)(unsigned short)((unsigned)data << bits); }
}
}
static_assert((unsigned)((octets::Unit)511 >> 1) == 127);
static_assert((unsigned)((words::Unit)65535 << 8) == 65280);
extern "C" unsigned up(unsigned char x, const int n) { return (unsigned)((octets::Unit)x << n); }
extern "C" unsigned down(unsigned char x, unsigned long n) { return (unsigned)((octets::Unit)x >> n); }
extern "C" unsigned high(unsigned char x) { return (unsigned)((octets::Unit)x >> 7); }
extern "C" unsigned widen(unsigned short x, int n) { return (unsigned)((words::Unit)x << n); }
)cpp";
    assert(lower(shifts, "up down high widen", gpu_cxx::source_tail, false, true, "", 4));
    auto edit_shift = [&](const std::string& before, const std::string& after) {
        auto program = shifts;
        size_t i = program.find(before);
        assert(i != std::string::npos);
        return program.replace(i, before.size(), after);
    };
    for (const auto& bad : {
        edit_shift("operator>>", "operator<<"),
        edit_shift("__always_inline__", "__unknown__"),
        edit_shift("Enabled<N>", "Enabled<int>"),
        edit_shift("N count", "int count"),
        edit_shift("N count", "N value"),
        edit_shift("N count", "N Unit"),
        edit_shift("noexcept", "noexcept(false)"),
        edit_shift("return (Unit)", "return (unsigned)"),
        edit_shift("(unsigned char)", "(signed char)"),
        edit_shift("(unsigned)value", "(int)value"),
        edit_shift("value << count", "value >> count"),
        edit_shift("value << count", "count << value"),
        edit_shift("value << count", "value << (count + 1)"),
        edit_shift("count); }", "count); return value; }"),
        edit_shift("== 240", "== 241"),
        edit_shift("255 << 4", "255 << 32"),
        edit_shift("511 >> 1", "511 >> 1u"),
        edit_shift("x >> 7", "x >> -1"),
        edit_shift("x >> 7", "x >> 32"),
        edit_shift("x >> 7", "x >> 18446744073709551617"),
        edit_shift("const int n", "unsigned int n"),
        edit_shift("unsigned long n", "unsigned long long n"),
        edit_shift("unsigned char x", "signed char x"),
        edit_shift("x << n", "x << (n++)"),
        edit_shift("words::Unit)x <<", "words::Unit)x >>"),
        edit_shift("unsigned up", "int up")
    }) assert(!lower(bad));
    assert(!lower("namespace N { enum class X : unsigned char {}; }"
                  "static_assert((unsigned)((N::X)2 << 1) == 4);"));
    const std::string bitwise = R"cpp(namespace flags {
    enum class Bits : unsigned char {};
    template<class T> struct Allow {};
    template<> struct Allow<int> { using item = Bits; };
    template<class T> using Result = typename Allow<T>::item;
    template<class T> [[__gnu__::__always_inline__]] constexpr Result<T>
    operator<<(Bits a, T b) noexcept { return (Bits)(unsigned char)((unsigned)a << b); }
    template<class T> [[__gnu__::__always_inline__]] constexpr Result<T>
    operator>>(Bits a, T b) noexcept { return (Bits)(unsigned char)((unsigned)a >> b); }
    [[__gnu__::__always_inline__]] constexpr Bits
    operator|(Bits a, Bits b) noexcept { return (Bits)(unsigned char)((unsigned)a | (unsigned)b); }
    [[__gnu__::__always_inline__]] constexpr Bits
    operator&(Bits a, Bits b) noexcept { return (Bits)(unsigned char)((unsigned)a & (unsigned)b); }
    [[__gnu__::__always_inline__]] constexpr Bits
    operator^(Bits a, Bits b) noexcept { return (Bits)(unsigned char)((unsigned)a ^ (unsigned)b); }
    [[__gnu__::__always_inline__]] constexpr Bits
    operator~(Bits a) noexcept { return (Bits)(unsigned char)~(unsigned)a; }
    template<class T> [[__gnu__::__always_inline__]] constexpr Result<T>&
    operator<<=(Bits& a, T b) noexcept { return a = a << b; }
    template<class T> [[__gnu__::__always_inline__]] constexpr Result<T>&
    operator>>=(Bits& a, T b) noexcept { return a = a >> b; }
    [[__gnu__::__always_inline__]] constexpr Bits&
    operator|=(Bits& a, Bits b) noexcept { return a = a | b; }
    [[__gnu__::__always_inline__]] constexpr Bits&
    operator&=(Bits& a, Bits b) noexcept { return a = a & b; }
    [[__gnu__::__always_inline__]] constexpr Bits&
    operator^=(Bits& a, Bits b) noexcept { return a = a ^ b; }
}
static_assert((unsigned)((flags::Bits)256 | (flags::Bits)7) == 7);
static_assert((unsigned)((flags::Bits)255 & (flags::Bits)23) == 23);
static_assert((unsigned)((flags::Bits)127 ^ (flags::Bits)255) == 128);
static_assert((unsigned)(~(flags::Bits)128) == 127);
extern "C" unsigned invert(unsigned char x) { return (unsigned)(~(flags::Bits)x); }
extern "C" unsigned join_bits(unsigned char x, unsigned char y) {
    return (unsigned)((flags::Bits)x | (flags::Bits)y);
}
extern "C" unsigned common_bits(unsigned char x, unsigned char y) {
    return (unsigned)((flags::Bits)x & (flags::Bits)y);
}
extern "C" unsigned differ(unsigned char x, unsigned char y) {
    return (unsigned)((flags::Bits)x ^ (flags::Bits)y);
}
extern "C" unsigned toggle(unsigned char x, unsigned char y) {
    flags::Bits v = (flags::Bits)x;
    return (unsigned)(v ^= (flags::Bits)y);
}
extern "C" unsigned slide(unsigned char x, int n) {
    flags::Bits v = (flags::Bits)x;
    v <<= n;
    return (unsigned)v;
}
extern "C" unsigned sequence(unsigned char x, unsigned char y, int n, int m) {
    flags::Bits v = (flags::Bits)x;
    v |= (flags::Bits)y;
    v ^= (flags::Bits)x;
    v &= (flags::Bits)y;
    v <<= n;
    return (unsigned)(v >>= m);
}
)cpp";
    const std::string bit_names = "invert join_bits common_bits differ toggle slide sequence";
    assert(lower(bitwise, bit_names));
    assert(!lower(bitwise, "", gpu_cxx::source_tail, false, true));
    assert(lower("int before(char16_t);" + bitwise +
                 "#pragma GCC visibility push(hidden)\nint after(char16_t);\n#pragma GCC visibility pop\n",
                 "_Z6beforeDs " + bit_names + " _Z5afterDs", gpu_cxx::source_tail, false, false, "\"hidden\""));
    auto edit_bitwise = [&](const std::string& from, const std::string& to) {
        auto program = bitwise;
        size_t i = program.find(from);
        assert(i != std::string::npos);
        return program.replace(i, from.size(), to);
    };
    for (const auto& bad : {
        edit_bitwise("operator&(", "operator|("),
        edit_bitwise("operator^(", "operator+("),
        edit_bitwise("(unsigned)a | (unsigned)b", "(unsigned)a & (unsigned)b"),
        edit_bitwise("(unsigned)a | (unsigned)b", "(unsigned)b | (unsigned)a"),
        edit_bitwise("~(unsigned)a", "!(unsigned)a"),
        edit_bitwise("~(unsigned)a", "~(unsigned)b"),
        edit_bitwise("return a = a << b", "return a = a >> b"),
        edit_bitwise("return a = a | b", "return b = a | b"),
        edit_bitwise("return a = a ^ b", "a = a ^ b; return b"),
        edit_bitwise("operator&=(Bits&", "operator&=(Bits"),
        edit_bitwise("Bits&\n    operator|=", "Bits\n    operator|="),
        edit_bitwise("operator<<=", "operator>>="),
        edit_bitwise("Result<T>&", "Result<T>"),
        edit_bitwise("== 128", "== 127"),
        edit_bitwise("(flags::Bits)x | (flags::Bits)y", "(flags::Bits)x | y"),
        edit_bitwise("v |= (flags::Bits)y", "v |= y"),
        edit_bitwise("v |= (flags::Bits)y", "v += (flags::Bits)y"),
        edit_bitwise("v <<= n", "v <<= n++"),
        edit_bitwise("v <<= n", "v <<= 32"),
        edit_bitwise("v >>= m", "v >>= (m + 1)"),
        edit_bitwise("unsigned char y, int n", "unsigned char y, unsigned n"),
        edit_bitwise("return (unsigned)v;", "return v;"),
        edit_bitwise("return (unsigned)v;", "return (unsigned)&v;"),
        edit_bitwise("return (unsigned)v;", "return (unsigned)v; v <<= n;"),
        edit_bitwise("return (unsigned)(v ^=", "return (unsigned)(y ^=")
    }) assert(!lower(bad));
    assert(!lower("namespace other { enum class Bits : unsigned char {}; }" +
                 edit_bitwise("x | (flags::Bits)y", "x | (other::Bits)y")));
    assert(!lower("namespace other { enum class Bits : unsigned char {}; }" +
                 edit_bitwise("v |= (flags::Bits)y", "v |= (other::Bits)y")));
    const std::string enum_convert = R"cpp(namespace numbers {
    enum class Octet : unsigned char {};
    template<class T> struct Allowed {};
    template<> struct Allowed<bool> { using result = Octet; };
    template<> struct Allowed<int> { using result = Octet; };
    template<> struct Allowed<unsigned> { using result = Octet; };
    template<> struct Allowed<signed char> { using result = Octet; };
    template<> struct Allowed<char16_t> { using result = Octet; };
    template<class T> struct Allowed<const T> : Allowed<T> {};
    template<class T> using Input = typename Allowed<T>::result;
    template<class K> [[nodiscard,__gnu__::__always_inline__]]
    constexpr K unpack(Input<K> v) noexcept { return K(v); }
}
)cpp";
    const std::string runtime_conversions = R"cpp(typedef unsigned Index;
static_assert(numbers::unpack<const Index>((numbers::Octet)511) == 255);
static_assert(numbers::unpack<bool>((numbers::Octet)256) == 0);
static_assert(numbers::unpack<bool>((numbers::Octet)255) == 1);
static_assert(numbers::unpack<char16_t>((numbers::Octet)127) == 127);
extern "C" Index word(unsigned char x) { return numbers::unpack<const Index>((numbers::Octet)x); }
extern "C" signed char narrow(unsigned char x) { return numbers::unpack<signed char>((numbers::Octet)x); }
extern "C" char16_t unit(unsigned char x) { return numbers::unpack<char16_t>((numbers::Octet)x); }
extern "C" bool nonzero(unsigned char x) { return numbers::unpack<bool>((numbers::Octet)x); }
extern "C" int explicit_drop(unsigned char x) {
    (void)numbers::unpack<int>((numbers::Octet)x);
    static_cast<void>(numbers::unpack<bool>((numbers::Octet)x));
    return numbers::unpack<int>((numbers::Octet)x);
}
)cpp";
    assert(lower(enum_convert + runtime_conversions, "word narrow unit nonzero explicit_drop"));
    assert(!lower(enum_convert + "static_assert(numbers::unpack<bool>((numbers::Octet)2) == 2);"));
    assert(!lower(enum_convert + "static_assert(numbers::unpack<int>((numbers::Octet)256) == 256);"));
    assert(!lower(enum_convert + "static_assert(numbers::unpack<double>((numbers::Octet)1) == 1);"));
    assert(!lower(enum_convert + "static_assert(numbers::unpack<volatile int>((numbers::Octet)1) == 1);"));
    const std::string unused = enum_convert + R"cpp(extern "C" void drop(unsigned char x) {
    numbers::unpack<int>((numbers::Octet)x);
    numbers::unpack<bool>((numbers::Octet)x);
}
)cpp";
    auto diagnostic = [](const std::string& severity, const std::string& flag) {
        std::string expected;
        for (int line : {15, 16})
            expected += "gpucc: AArch64: " + severity + ": ignoring return value of 'unpack' declared with "
                        "attribute 'nodiscard' at preprocessed line " + std::to_string(line) + " [-W" + flag + "]\n";
        return expected;
    };
    assert(lower(unused, "drop", gpu_cxx::source_tail, false, false, "", 0, 1,
                 diagnostic("warning", "unused-result")));
    assert(!lower(unused, "drop", gpu_cxx::source_tail, false, false, "", 0, 2,
                  diagnostic("error", "error=unused-result")));
    assert(lower(unused, "drop", gpu_cxx::source_tail, false, false, "", 0, 0));
    assert(!lower(unused, "", 9 + sizeof(gpu_cxx::Diagnostic)));
    const std::string deprecated = R"cpp(extern "C" int legacy(int) __attribute__((__deprecated__));
extern "C" int legacy(int);
namespace api { using ::legacy; }
extern "C" int early(int x) { return legacy(x); }
extern "C" int forward(int x) { return api::legacy(legacy(x)); }
extern "C" void discard(int x) { legacy(x); }
int stale(int) __attribute__((deprecated));
int stale(int x) { return x + 1; }
extern "C" int invoke(int x) { return stale(x); }
)cpp";
    const std::string deprecated_names =
        "legacy legacy early legacy forward legacy legacy discard legacy _Z5stalei _Z5stalei invoke _Z5stalei";
    auto deprecated_at = [](const char* name, unsigned line, bool error = false) {
        return std::string("gpucc: AArch64: ") + (error ? "error" : "warning") + ": '" + name +
               "' is deprecated at preprocessed line " + std::to_string(line) +
               " [-W" + (error ? "error=" : "") + "deprecated-declarations]\n";
    };
    auto deprecated_calls = [&](bool error) {
        std::string expected;
        for (unsigned line : {4, 5, 5, 6}) expected += deprecated_at("legacy", line, error);
        return expected + deprecated_at("stale", 9, error);
    };
    assert(lower(deprecated, deprecated_names, gpu_cxx::source_tail, false, false, "", 0, 1,
                 deprecated_calls(false)));
    assert(!lower(deprecated, deprecated_names, gpu_cxx::source_tail, false, false, "", 0, 1,
                  deprecated_calls(true), false, 2));
    assert(lower(deprecated, deprecated_names, gpu_cxx::source_tail, false, false, "", 0, 1, "", false, 0));
    assert(lower("extern \"C\" int old(int); int before(int x) { return old(x); }\n"
                 "extern \"C\" int old(int) __attribute__((deprecated));\n"
                 "int after(int x) { return old(x); }", "old _Z6beforei old old _Z5afteri old",
                 gpu_cxx::source_tail, false, false, "", 0, 1, deprecated_at("old", 3)));
    const std::string mixed = unused + "extern \"C\" int old(int) __attribute__((deprecated));\n"
                                      "extern \"C\" int next(int x) { return old(x); }";
    assert(!lower(mixed, "drop old next old", gpu_cxx::source_tail, false, false, "", 0, 2,
                  diagnostic("error", "error=unused-result") + deprecated_at("old", 19)));
    assert(!lower(mixed, "drop old next old", gpu_cxx::source_tail, false, false, "", 0, 0,
                  deprecated_at("old", 19, true), false, 2));
    assert(lower("extern \"C\" int score(int) __attribute__((deprecated));\n"
                 "namespace N { using ::score; inline long score(long v) { return __builtin_labs(v); } }\n"
                 "long wide(long x) { return N::score(x); }\n"
                 "int narrow(int x) { return N::score(x); }",
                 "score _ZN1NL5scoreEl _Z4widel _ZN1NL5scoreEl _Z6narrowi score",
                 gpu_cxx::source_tail, false, false, "", 0, 1, deprecated_at("score", 4)));
    assert(lower("extern \"C\" int old(int) __attribute__((deprecated));", "old",
                 gpu_cxx::source_tail, false, false, "", 0, 1, "", false, 2));
    assert(!lower("extern \"C\" int old(int) __attribute__((deprecated)); int run(int i) {return old(i);}",
                  "", sizeof(gpu_cxx::Diagnostic)-1));
    const std::string redirect_warning = R"cpp(extern "C" {
    extern int advance(void) noexcept(true);
    extern int previous(void) noexcept(true);
    extern int previous(void) noexcept(true) __asm__ ("" "advance")
        __attribute__((__deprecated__("use " "advance instead")));
    extern int previous(void) noexcept(true);
}
namespace dispatch { using ::previous; }
extern "C" int invoke() { return dispatch::previous(); }
extern "C" int direct() { return advance(); }
)cpp";
    const std::string redirect_names = "advance previous previous previous invoke previous direct advance";
    auto reason_at = [&](const char* name, unsigned line, const std::string& message, bool error = false) {
        std::string expected = deprecated_at(name, line, error);
        return expected.insert(expected.find(" at preprocessed"), ": " + message);
    };
    const unsigned warning_space = sizeof(gpu_cxx::Deprecation) + sizeof(gpu_cxx::Diagnostic);
    assert(lower(redirect_warning, redirect_names, warning_space, false, true, "", 0, 1,
                 reason_at("previous", 9, "use advance instead")));
    assert(!lower(redirect_warning, redirect_names, warning_space, false, true, "", 0, 1,
                  reason_at("previous", 9, "use advance instead", true), false, 2));
    assert(lower(redirect_warning, redirect_names, 0, false, true, "", 0, 1, "", false, 0));
    assert(!lower(redirect_warning, "", warning_space-1));
    assert(!lower(redirect_warning, "", sizeof(gpu_cxx::Deprecation)-1));
    const std::string multiple_messages = R"cpp(extern "C" int first() __attribute__((deprecated("old")));
extern "C" int before() { return first(); }
extern "C" int first() __attribute__((deprecated("use \"new\" or " "a\\b, 100%")));
extern "C" int second() __attribute__((deprecated("another")));
extern "C" int first() __attribute__((deprecated));
extern "C" int after() { return first() + second(); }
)cpp";
    assert(lower(multiple_messages, "first before first first second first after first second",
                 gpu_cxx::source_tail, false, false, "", 0, 1,
                 reason_at("first", 2, "old") + reason_at("first", 6, "use \"new\" or a\\b, 100%") +
                 reason_at("second", 6, "another")));
    const std::string message_limit(gpu_cxx::max_deprecation_bytes, 'x');
    auto with_message = [](const std::string& text) {
        return "extern \"C\" int api() __attribute__((deprecated(\"" + text + "\")));\n"
               "extern \"C\" int call() { return api(); }";
    };
    assert(lower(with_message(message_limit), "api call api", warning_space, false, true, "", 0, 1,
                 reason_at("api", 2, message_limit)));
    assert(!lower(with_message(message_limit+"x")));
    assert(!lower(with_message(message_limit+"x"), "", 0, false, true, "", 0, 1, "", false, 0));
    assert(lower(with_message(""), "api call api", warning_space, false, true, "", 0, 1, reason_at("api", 2, "")));
    assert(lower("int warn(int) __attribute__((deprecated(\"use now\")));\n"
                 "int warn(int n) { return n; }\n"
                 "int next(int n) { return warn(n); }", "_Z4warni _Z4warni _Z4nexti _Z4warni",
                 gpu_cxx::source_tail, false, false, "", 0, 1, reason_at("warn", 3, "use now")));
    for (const char* bad : {
        R"cpp(int f() __attribute__((deprecated()));)cpp",
        R"cpp(int f() __attribute__((deprecated("one", "two")));)cpp",
        R"cpp(int f() __attribute__((deprecated(L"wide")));)cpp",
        R"cpp(int f() __attribute__((deprecated("zero\0")));)cpp",
        R"cpp(int f() __attribute__((deprecated("invalid\q")));)cpp",
        R"cpp(int f() __attribute__((deprecated("one" L"two")));)cpp",
        R"cpp(int f() __attribute__((deprecated("one" "two"))); int f() asm("bad-label");)cpp",
        R"cpp(int f() asm("first") __attribute__((deprecated("old"))); int f() asm("second");)cpp",
        "int f() __attribute__((__deprecated__(1)));",
        "int f() __attribute__((deprecated,other));",
        "int f() __attribute__((deprecated);",
        "int f() __attribute__((__deprecate__));",
        "char *f(char*) asm(\"a\") __attribute__((deprecated)); const char *f(const char*) asm(\"a\");"
    }) assert(!lower(bad));
    for (const char* bad : {
        "numbers::unpack((numbers::Octet)x);",
        "numbers::unpack<double>((numbers::Octet)x);",
        "numbers::unpack<unsigned long>((numbers::Octet)x);",
        "numbers::unpack<volatile int>((numbers::Octet)x);",
        "numbers::unpack<int *>(x);",
        "numbers::unpack<int>(x);",
        "numbers::unpack<int>((Other)x);",
        "numbers::unpack<int>((numbers::Octet)x++);",
        "(void)numbers::unpack<double>((numbers::Octet)x);",
        "static_cast<void>(numbers::unpack<int>(x));"
    }) assert(!lower(enum_convert + "enum class Other : unsigned char {}; void f(unsigned char x) {" +
                     bad + "}", "", gpu_cxx::source_tail, false, false, "", 0, 0));
    assert(!lower(enum_convert + "int f(unsigned char x) { return numbers::unpack<unsigned>((numbers::Octet)x); }"));
    auto edit_conversion = [&](const std::string& from, const std::string& to) {
        auto program = enum_convert;
        size_t i = program.find(from);
        assert(i != std::string::npos);
        return program.replace(i, from.size(), to);
    };
    for (const auto& bad : {
        edit_conversion("nodiscard", "unknown"),
        edit_conversion("nodiscard", "nodiscard,nodiscard"),
        edit_conversion("Input<K>", "Input<int>"),
        edit_conversion("Input<K>", "Octet"),
        edit_conversion("constexpr K", "constexpr int"),
        edit_conversion("return K(v)", "return K(0)"),
        edit_conversion("return K(v)", "return unsigned(v)"),
        edit_conversion("return K(v)", "return K(v); return K(v)"),
        edit_conversion("noexcept", "noexcept(false)")
    }) assert(!lower(bad));
    std::ifstream external_file("tests/aarch64/cxx-external.cc");
    assert(external_file);
    const std::string external_fixture((std::istreambuf_iterator<char>(external_file)), {});
    assert(lower(external_fixture, "middle choose all_labels default_label first_entry last_code all_codes sample "
                 "read_entry read_counter label_bytes item_bytes slot_bytes snapshot_bytes", 0, false, true));
    assert(lower("extern \"C\" char *names[2]; extern char *names[1+1]; extern char *msg; extern char *msg;"));
    assert(lower("extern char * const names[2]; extern \"C\" char * const *take() { return names; }", "take"));
    assert(lower("typedef int Row[2]; typedef int Row[1+1]; static_assert(sizeof(Row)==8);"
                 "namespace mem { typedef char Bytes[sizeof(Row)]; } static_assert(alignof(mem::Bytes)==1);"
                 "typedef struct { mem::Bytes data; } Header;"));
    assert(lower("extern int x[4]; static_assert(sizeof(x[1])==4); extern \"C\" int get(int i){ return x[i]; }", "get"));
    for (const char* bad : {
        "extern int bad[];", "extern int bad[0];", "extern int bad[-1];",
        "extern char *bad[1 / 0];", "extern char *bad[2][3];", "extern void bad[4];",
        "extern int bad[2] = {1,2};", "extern \"C\" { int bad[2]; }",
        "extern int main[2];", "extern int x[2]; extern int x[3];",
        "extern int *x; extern const int *x;", "extern int x; extern int x[1];",
        "extern int *x[2]; extern int **x;", "extern int x[2]; int x();",
        "extern int *x[2]; extern const int *x[2];",
        "extern char *x[2]; extern \"C\" char *x[2];",
        "extern int *x = 1;", "extern int x; int get() { return x[0]; }",
        "extern int x[2]; int get() { return x[2]; }",
        "extern int x[2]; int get() { return x[-1]; }",
        "extern int x[2]; int get() { return x[missing]; }",
        "extern int x[2]; int get(float n) { return x[n]; }",
        "extern int x[2]; int get() { return x; }",
        "extern int x[2]; int get() { return x(); }",
        "extern const int x[2]; int *get() { return x; }",
        "extern char * const x[2]; char **get() { return x; }",
        "extern const char *x[2]; char *get() { return x[1]; }",
        "extern const char *x; char *get() { return x; }",
        "extern void *p; int get() { return p[0]; }",
        "extern int x[2]; static_assert(sizeof(x)==4);",
        "typedef unsigned long Big[16384]; struct Bad { int x[sizeof(Big) / 4]; };",
        "typedef int A[0];", "typedef int A[sizeof(A*)];", "typedef int A[2]; typedef int A[3];",
        "typedef int A[2]; typedef unsigned A[2];", "typedef void A[3];",
        "typedef int A[3]; static_assert(alignof(A)==12);", "typedef int A[3]; int get(A);"
    }) assert(!lower(bad));

    std::ifstream layout_file("tests/aarch64/cxx-layout.cc");
    assert(layout_file);
    const std::string layout_fixture((std::istreambuf_iterator<char>(layout_file)), {});
    assert(lower(layout_fixture, "frame_size frame_alignment count_size wide_alignment pad_size flags_size hole_alignment "
                 "chain_bytes api_bytes chain_alignment api_alignment payload_size payload_alignment "
                 "envelope_size envelope_alignment word_size word_alignment", 0, false, true));
    assert(lower("typedef struct { long x; } A __attribute__((aligned(16)));"
                 "typedef A B; static_assert(alignof(B) == 16); static_assert(alignof(A*) == 8);"
                 "struct Container { B field; A *link; };"));
    const std::string aligned = "typedef struct { int a; int b; } X __attribute__((__aligned__));";
    for (const char* bad : {
        "static_assert(alignof(X)==4);", "typedef X Y; static_assert(alignof(Y)==8);",
        "struct Bad { X items[3]; };", "typedef X Y; struct Bad { Y items[2]; };",
        "extern \"C\" int consume(X);", "extern \"C\" X make(int,int);"
    }) assert(!lower(aligned + bad));
    for (const char* attr : {
        "aligned()", "aligned(3)", "__aligned__(0)", "aligned(16x)", "aligned(18446744073709551632ULL)",
        "packed", "aligned, packed", "aligned, aligned", "aligned(16, 16)", "aligned(32)"
    }) assert(!lower(std::string("typedef struct { long x; } X __attribute__((") + attr + "));"));
    assert(lower("struct Hook { int (*first)(int arg); int (*second)(int arg); int arg; };"));
    assert(lower("typedef __int128 Wide; typedef signed __int128 Wide; static_assert(sizeof(Wide*) == 8);"));
    assert(lower("namespace memory { typedef unsigned __int128 Counter __attribute__((aligned(16))); }"
                 "typedef struct { memory::Counter slots[2]; } Memory; static_assert(alignof(memory::Counter) == 16);"));
    for (const char* bad : {
        "typedef struct Tag X __attribute__((aligned));",
        "typedef struct Tag *X __attribute__((aligned));",
        "typedef union { int v; } X __attribute__((aligned)) __attribute__((aligned));",
        "typedef struct { int v; } X __attribute__((aligned);",
        "typedef signed __int128 X; typedef unsigned __int128 X;",
        "typedef unsigned __int128 X __attribute__((aligned(8)));",
        "typedef __int128 X __attribute__((__aligned__(32)));",
        "typedef __int128 X __attribute__((aligned(16),packed));",
        "typedef __int128 X __attribute__((aligned(16_ignore)));",
        "typedef __int128 X __attribute__((mode(DI)));",
        "typedef long __int128 X;", "typedef unsigned signed __int128 X;",
        "typedef __uint128_t X;", "typedef __int128_t X;",
        "typedef __int128 X; int value(X);", "typedef __int128 X; X result();",
        "typedef unsigned __int128 X; int value(X*);",
        "typedef unsigned __int128 X; typedef X Callback();",
        "typedef __int128 X; typedef X (*Callback)(int);",
        "typedef __int128 X; static_assert(sizeof(X)==8);",
        "struct Broken { int :; };", "struct Broken { int :0; };",
        "struct Broken { int :33; };", "struct Broken { int :18446744073709551617ULL; };",
        "struct Broken { const int :3; };", "struct Broken { double :6; };",
        "struct Broken { int :-1; };", "struct Broken { int :4 x; };",
        "struct Broken { int :2; int n; int n; };",
        "struct Broken { __int128 :32; };", "struct Broken {};",
        "struct Broken { void bad; };", "struct Broken { void (*)(int); };",
        "struct Broken { int (*call)(int n, int n); };", "struct Broken { int (*call)(void, int); };",
        "struct Broken { void (*drop)(void *); int drop; };",
        "struct Broken { int (*run)(Unknown *); };",
        "struct Broken { void (*drop)(int) = nullptr; };",
        "struct Broken { void (*drop)(int) noexcept; };",
        "struct Broken { void (*drop)(int) : 4; };",
        "struct Broken { __int128 (*query)(int); };",
        "struct Broken { int (*method)(int); }; int bad() { return method(1); }"
    }) assert(!lower(bad));

    std::ifstream class_file("tests/aarch64/cxx-class-layout.cc");
    assert(class_file);
    const std::string class_fixture((std::istreambuf_iterator<char>(class_file)), {});
    assert(lower(class_fixture, "update reporter_size reporter_align limits_size limits_align",
                 gpu_cxx::source_tail, false, true));
    const std::string class_header = "class Box { int code; void *data; void (*run)(void *); public: ";
    const std::string complete = class_header + "Box(int x) : code(x) {} ~Box() { if (code) run(data); } };";
    assert(lower(complete + "static_assert(sizeof(Box *) == 8); extern \"C\" int code() { return 1; }",
                 "code", gpu_cxx::offset_text_bytes, false, true));
    assert(!lower(complete, "", gpu_cxx::offset_text_bytes-1));
    for (const char* member : {
        "Box(int a) : code(a), code(1) {}", "Box(int a) : other(a) {}",
        "Box(int a) : a(0) {}", "Box(int a) : data(a) {}", "Box(int a) : run(data) {}",
        "Box(void (*f)(int)) : run(f) {}", "Box(int a, int a) {}", "Box() {} Box() {}",
        "~Box(int x) {}", "~Other() {}", "~Box() {} ~Box() {}", "~Box() { run(code); }",
        "void set(int x) { data = x; }", "void set(int x) const { code = x; }",
        "void fail() { run(); }", "void fail() { run(data, data); }", "void fail() { code(); }",
        "void fail() { missing(data); }", "void fail() { if (missing) run(data); }",
        "void fail() { code = 0_suffix; }", "void fail() { if (code) run(data) }",
        "void fail() { if (code) run(data); else run(0); }", "void fail() { throw 1; }",
        "void run() {}", "void reset() {} void reset() {}", "virtual void reset() {}",
        "void first(int n) {} void second() { code = n; }"
    }) assert(!lower(class_header + member + " };"));
    const std::string api = "extern \"C\" int assign(int, int *);";
    for (const char* body : {"{ assign(code); }", "{ assign(data, &code); }", "{ assign(1, code); }",
                             "const { assign(1, &code); }", "{ assign(1, &data); }"})
        assert(!lower(api + class_header + "void test() " + body + " };"));
    for (const char* use : {
        "Box item;", "Box produce();", "extern \"C\" void consume(Box);", "struct Record { Box member; };",
        "void f() { Box x(1); }", "int f() { return Box(0); }", "int f() { return code; }",
        "struct Box;", "typedef int Box;", "class Box { int value; public: };"
    }) assert(!lower(complete + use));
    for (const char* bad : {
        "struct Box; class Box { int x; public: };", "class Box { int a; int a; public: };",
        "class Box { int x; public: }", "class Box : Other { int x; public: };",
        "class Box { public: Box() {} };", "class Box { int code; public: void reset() {"
    }) assert(!lower(bad));

    std::ifstream cursor_file("tests/aarch64/cxx-cursor.cc");
    assert(cursor_file);
    const std::string cursor((std::istreambuf_iterator<char>(cursor_file)), {});
    const std::string cursor_names = "width alignment origin initial retain advance retreat add sub gap equal different";
    assert(lower(cursor, cursor_names));
    assert(!lower(cursor, "", gpu_cxx::source_tail, false, true));
    assert(!lower(cursor, "", 18 + gpu_cxx::offset_text_bytes - 1));
    assert(lower(cursor + "namespace cursors { typedef Cursor<int> Same; }", cursor_names));
    assert(lower(cursor + "static_assert(sizeof(cursors::Position*) == 8);", cursor_names));
    auto edit_cursor = [&](const std::string& from, const std::string& to) {
        size_t i = cursor.find(from);
        assert(i != std::string::npos);
        return std::string(cursor).replace(i, from.size(), to);
    };
    assert(lower(edit_cursor("Delta at;", "private: Delta at;"), cursor_names));
    auto global_delta = "typedef long Delta;" + edit_cursor("typedef long Delta;", "");
    global_delta.resize(global_delta.find("extern"));
    assert(lower(global_delta));
    assert(!lower(std::string(global_delta).insert(global_delta.find("template<class K>"), "typedef int Delta;")));
    for (const auto& bad : {
        edit_cursor("typedef long", "typedef unsigned"),
        edit_cursor("Delta at;", "Delta at; double extra;"),
        edit_cursor("S mark;", "S at;"),
        edit_cursor("at(origin)", "at(0)"),
        edit_cursor("at(0)", "at(1)"),
        edit_cursor("mark() {}", "mark() { at = 1; }"),
        edit_cursor("~Cursor() = default;", "~Cursor() {}"),
        edit_cursor("= default;", "= delete;"),
        edit_cursor("S stamp()", "S read()"),
        edit_cursor("return mark;", "return at;"),
        edit_cursor("mark = value", "mark = mark"),
        edit_cursor("return at;", "return mark;"),
        edit_cursor("at - other.at", "other.at - at"),
        edit_cursor("copy += step", "copy -= step"),
        edit_cursor("copy -= step", "copy -= copy"),
        edit_cursor("at -= amount", "at += amount"),
        edit_cursor("at += amount", "at += other"),
        edit_cursor("return *this;", "return amount;"),
        edit_cursor("Cursor& operator+=(Delta amount) { at += amount; return *this; }", ""),
        edit_cursor("Delta(left) == Delta(right)", "Delta(left) != Delta(right)"),
        edit_cursor("Delta(left) != Delta(right)", "Delta(left) != Delta(left)"),
        edit_cursor("const Cursor<K>& right", "const Cursor<K>& left"),
        edit_cursor("Cursor<int> Same", "Cursor<float> Same"),
        edit_cursor("Cursor<unsigned> Foreign", "Cursor<unsigned> Same"),
        edit_cursor("p.stamp(n)", "p.stamp(x)"),
        edit_cursor("p.stamp(n)", "p.unknown(n)"),
        edit_cursor("p.stamp()", "p.mark"),
        edit_cursor("p + y", "p + 1"),
        edit_cursor("p += y", "p *= y"),
        edit_cursor("Same q(y)", "Foreign q(y)"),
        edit_cursor("Same q(y)", "Same y(y)"),
        edit_cursor("return p == q", "return p == x"),
        edit_cursor("return p != q", "return p != q; p += x"),
        cursor + "long bad(long x) { cursors::Position p(x); return p.at; }",
        cursor + "long bad(long x) { cursors::Position p(x); return p; }",
        cursor + "int bad(long x) { cursors::Saved p(x); return p.stamp(); }",
        cursor + "int bad(cursors::Position p) { return 0; }"
    }) assert(!lower(bad));

    assert(lower("namespace A { struct S; }"));
    const std::string incomplete = R"cpp(namespace framing {
        class Buffer;
        struct Buffer;
        inline namespace version __attribute__((__abi_tag__("v2"))) {}
        namespace version {
            class Sink;
            template<class T> class Queue;
        }
    }
    namespace framing {
        class Buffer;
        namespace version { struct Sink; }
        typedef Queue<char> Bytes;
    }
    namespace other { class Buffer; }
    static_assert(sizeof(framing::Buffer*) == 8);
    static_assert(alignof(framing::Sink*) == 8);
    extern "C" unsigned long pointer_width() { return sizeof(other::Buffer*); }
    )cpp";
    assert(lower(incomplete, "pointer_width", 0, false, true));
    for (const char* bad : {
        "namespace framing { class Buffer {}; }",
        "namespace framing { struct Buffer { int value; }; }",
        "namespace framing { template<class> class Buffer; }",
        "namespace framing { class Queue; }",
        "namespace framing { class Bytes; }",
        "namespace framing { class Sink; }",
        "namespace framing { namespace version { class Buffer; } }",
        "namespace framing { typedef int Buffer; }",
        "namespace framing { enum class Buffer; }",
        "namespace framing { class int; }",
        "namespace framing { class Next }",
        "namespace framing { class Next : Buffer; }",
        "namespace framing { union Buffer; }",
        "namespace framing { int Buffer(); }",
        "int bad(framing::Buffer);",
        "int bad() { return framing::Buffer(); }",
        "int bad() { return sizeof(framing::Buffer); }",
        "int bad() { return alignof(framing::Sink); }",
        "int bad() { return sizeof(framing::Absent*); }",
        "static_assert(sizeof(framing::Buffer*) == 4);"
    }) assert(!lower(incomplete + bad));

    const std::string forwards = R"cpp(namespace storage {
    template<typename> class Pool;
    template<> class Pool<void>;
    template<class, typename> struct Linked;
    template<class Key> struct Codec;
    template<> struct Codec<char>;
    template<> struct Codec<wchar_t>;
    template<> struct Codec<char16_t>;
    template<> struct Codec<char32_t>;
}
namespace storage {
    template<class X> class Pool;
    template<> class Pool<void>;
    template<typename A, class B> struct Linked;
    template<class, class Key, typename> class Triple;
}
)cpp";
    for (bool narrow : {false, true})
        assert(lower(forwards + "extern \"C\" int probe() { return 1; }", "probe", 0, narrow, true));
    assert(lower(forwards + "namespace second { template<class, class> struct Pool; }"));
    for (const char* bad : {
        "template<class A, class A> class Same;",
        "template<typename T> struct T;",
        "template<class> class int;",
        "template<class,> class Extra;",
        "template<class...> class Pack;",
        "template<int> class Number;",
        "template<> struct Unknown<int>;",
        "template<> struct Linked<char>;",
        "template<> class Pool<int, int>;",
        "template<> class Pool<Missing>;",
        "template<class> struct Linked;",
        "template<class X> class Pool<X>;",
        "template<typename> struct Pool {};",
        "template<> struct Codec<char> {};",
        "template<class> struct Missing {};",
        "typedef int Pool;",
        "int Codec();",
        "int call() { return Codec(); }",
        "static_assert(sizeof(Pool<int>) == 1);"
    }) assert(!lower(forwards + "namespace storage { " + bad + " }"));
    assert(!lower(forwards + "namespace second { template<> class Pool<void>; }"));
    assert(!lower(forwards + "static_assert(sizeof(storage::Codec<char>) == 1);"));
    const std::string nested = forwards + R"cpp(namespace storage {
    inline namespace version __attribute__((__abi_tag__("v1"))) {}
    namespace version {
        template<class T, class Traits = Codec<T>, typename Alloc = Pool<T> >
        class Buffer;
    }
    typedef Buffer<char> Text;
    typedef Buffer<wchar_t> Wide;
    typedef Buffer<char16_t> Units;
    typedef Buffer<char32_t> Points;
}
namespace storage {
    namespace version {
        template<class, typename, class> class Buffer;
        template<class T, class Policy = Codec<T>> struct Stream;
    }
    typedef Buffer<char> Text;
    typedef Stream<char> Channel;
}
static_assert(sizeof(storage::Text*) == 8);
static_assert(alignof(storage::Units*) == 8);
extern "C" unsigned long pointer_size() { return sizeof(storage::Channel*); }
)cpp";
    for (bool narrow : {false, true}) assert(lower(nested, "pointer_size", 0, narrow, true));
    for (const char* bad : {
        "typedef Buffer<wchar_t> Text;",
        "typedef Stream<char> Text;",
        "typedef Linked<int> Pair;",
        "typedef Buffer<Unknown> Other;",
        "typedef Buffer<int, double> Other;",
        "typedef Buffer<char> Codec;",
        "template<class, class, class> class Buffer;",
        "namespace version { template<class, class> class Buffer; }",
        "namespace version { template<class T, class A = Codec<T>> struct Stream; }",
        "namespace version { template<class T, class A = Missing<T>> struct X; }",
        "namespace version { template<class T, class A = Linked<T>> struct X; }",
        "namespace version { template<class T, class A = Codec<U>> struct X; }",
        "namespace version { template<class T, class A = Codec<T>, class B> struct X; }",
        "namespace version { template<class Codec, class A = Codec<Codec>> struct X; }",
        "namespace version { template<class T, class A = Text<T>> struct X; }",
        "namespace version { template<class T> class Named {}; }",
        "namespace version { int unavailable(); }",
        "namespace fresh { template<class T> class Named; }",
        "static_assert(sizeof(Text) == 8);",
        "static_assert(sizeof(Text*) == 4);",
        "int bad() { return Text(); }"
    }) assert(!lower(nested + "namespace storage { " + bad + " }"));
    assert(!lower(nested + "struct Invalid { storage::Text *field; };"));
    assert(!lower(nested + "int bad(storage::Text *p);"));
    assert(!lower(nested + "static_assert(sizeof(storage::Text) == 8);"));
    assert(!lower(nested + "namespace other { typedef Buffer<char> Text; }"));
    assert(!lower(nested + "namespace storage { inline namespace v2 __attribute__((__abi_tag__(\"v2\"))) {}"
                           "namespace v2 { template<class, class, class> class Buffer; } }"));
    const std::string traits = R"cpp(extern "C++" {
namespace packet {
    enum class Code : unsigned short {};
    template<typename T> struct Lookup {};
    template<> struct Lookup<bool> { using item = Code; };
    template<> struct Lookup<int> { using item = Code; };
    template<> struct Lookup<unsigned long> { using item = Code; };
    template<> struct Lookup<wchar_t> { using item = Code; };
    template<> struct Lookup<char16_t> { using item = Code; };
    template<class T> struct Lookup<const T> : Lookup<T> {};
    template<class T> struct Lookup<volatile T> : Lookup<T> {};
    template<class T> struct Lookup<const volatile T> : Lookup<T> {};
    template<typename U> using Selected = typename Lookup<U>::item;
    static_assert(sizeof(Selected<bool>) == 2);
}
}
typedef unsigned long Index;
typedef struct {
    packet::Selected<const int> tag;
    packet::Selected<volatile Index> value;
    char payload[3 * sizeof(packet::Selected<const volatile char16_t>)];
} Message;
extern "C" unsigned message_size() { return sizeof(Message); }
extern "C" unsigned word_alignment() { return alignof(packet::Selected<unsigned long>); }
extern "C" unsigned character_size() { return sizeof(packet::Selected<volatile wchar_t>); }
)cpp";
    for (bool narrow : {false, true})
        assert(lower(traits, "message_size word_alignment character_size", gpu_cxx::source_tail, narrow, true));
    std::ifstream constant_file("tests/aarch64/cxx-constant.cc");
    assert(constant_file);
    const std::string constants((std::istreambuf_iterator<char>(constant_file)), {});
    assert(lower(constants, "enabled disabled capacity stride", 0, false, true));
    const std::string direct =
        "template<typename T, T X> class Box { public: static constexpr T data = X; };"
        "template<int I> using Slot = Box<int, I>; using First = Slot<1>;";
    assert(lower(direct + "static_assert(First::data == 1);"
                 "namespace N { using A = First; static_assert(A::data); }"
                 "extern \"C\" int get() { return N::A::data; }", "get", 0, false, true));
    for (const auto& edit : std::vector<std::pair<std::string, std::string>>{
        {"Number N>", "Unknown N>"}, {"Number N>", "Number Number>"},
        {"Number N>", "Number N, class Extra>"}, {"struct Setting", "struct N"},
        {"scalar = Number", "scalar = N"}, {"stored = N", "Number = N"},
        {"stored = N", "stored = Number"}, {"stored = N", "stored = 0"},
        {"stored = N;", "stored = N; int extra;"}, {"self =", "scalar ="},
        {"self =", "stored ="}, {"Setting<Number, N>", "Setting<N, Number>"},
        {"Setting<Number, N>", "Other<Number, N>"}, {"operator scalar", "operator self"},
        {"operator scalar", "operator int"}, {"return stored", "return missing"},
        {"operator()()", "operator()(int)"}, {"operator()() const", "operator()()"},
        {"Flag = Setting<bool, On>", "Flag = Setting<int, On>"},
        {"bool On", "bool Setting"}, {"Flag<Selected>", "Flag<On>"},
        {"Flag<Selected>", "Active<Selected>"}, {"Flag<true>", "Flag<2>"},
        {"Flag<false>", "Flag<unknown>"}, {"Flag<false>", "Flag<false, true>"},
        {"Switch<true>{}", "Switch<false>{}"}, {"!config::Inactive", "config::Inactive"},
        {"0xffffffffu>", "0x100000000ull>"}, {"== 123", "== 124"},
        {"::stored;", "::unknown;"}, {"Limit{}()", "Limit{}(42)"},
        {"int stride()", "unsigned stride()"}, {"int, 37>", "int, 2147483648u>"}
    }) {
        auto changed = constants;
        auto at = changed.find(edit.first);
        assert(at != std::string::npos);
        assert(!lower(changed.replace(at, edit.first.size(), edit.second)));
    }
    for (const char* bad : {
        "static_assert(First{});", "static_assert(First{}());", "static_assert(First: :data);",
        "static_assert(Box<float, 1>::data);", "static_assert(Slot<0>::data);",
        "using Second = Slot<1_bad>;", "using First = Slot<2>;", "First item;",
        "int f() { return First(); }", "int f() { return First::data + 2; }",
        "int f() { return Slot<2>; }", "const int *address() { return &First::data; }",
        "template<class T, T V> struct Box { static constexpr T data = V; };"
    }) assert(!lower(direct + bad));
    const std::string family =
        "namespace N { enum class E : unsigned char {}; enum class F : unsigned char {};"
        "template<typename A> struct Map {};"
        "template<> struct Map<int> { using result = E; };";
    const std::string select = "template<typename X> using Key = typename Map<X>::result;";
    const std::string partials =
        "template<typename T> struct Map<const T> : Map<T> {};"
        "template<typename T> struct Map<volatile T> : Map<T> {};";
    assert(lower(family + partials + select + "static_assert(alignof(Key<const int>) == 1); }"
                 "static_assert(sizeof(N::Key<int volatile>) == 1);"));
    for (const char* bad : {
        "template<class U> struct Map {};",
        "template<> struct Map<signed int> { using result = E; };",
        "typedef int Number; template<> struct Map<Number> { using result = E; };",
        "template<> struct Map<long> { using result = F; };",
        "template<> struct Map<long> { using other = E; };",
        "template<> struct Map<long> { using result = Missing; };",
        "template<> struct Map<long> { using result = E; int extra; };",
        "template<> struct Map<float> { using result = E; };",
        "template<> struct Map<int *> { using result = E; };",
        "template<class T> struct Map<const T> : Map<int> {};",
        "template<class T> struct Map<const T> : Map<const T> {};",
        "template<class T> struct Map<const Z> : Map<T> {};",
        "template<class T> struct Map<const T> : Map<T> { using result = F; };",
        "template<class T> struct Map<const T> : Other<T> {};",
        "template<class T> using Key = typename Map<T>::absent;",
        "template<class T> using Key = typename Map<int>::result;",
        "template<class T> using Key = typename Map<T>: :result;",
        "template<class Map> using Key = typename Map<Map>::result;",
        "template<class T> using Key = typename Map<T>::result; int f() { return Key(); }"
    }) assert(!lower(family + bad + "}"));
    for (const char* bad : {
        "static_assert(sizeof(Key<unsigned int>) == 1);",
        "static_assert(sizeof(Key<int *>) == 1);",
        "static_assert(sizeof(Key<const int>) == 1);",
        "static_assert(sizeof(Key<int>) == 4);",
        "static_assert(sizeof(Key<int, int>) == 1);",
        "static_assert(sizeof(Key<int>) == 1); template<> struct Map<long> { using result = E; };",
        "int f(Key<int> k) { return k; }", "int f() { return Key<int>(1); }"
    }) assert(!lower(family + select + bad + "}"));
    assert(lower(family + select + "} namespace M { enum class E : long {};"
                 "template<class T> struct Map {}; template<> struct Map<long> { using result = E; };" +
                 select + "} static_assert(sizeof(N::Key<int>) == 1); static_assert(sizeof(M::Key<long>) == 8);"));
    assert(!lower(traits + "static_assert(sizeof(packet::Selected<unsigned long long>) == 2);"));
    assert(!lower(traits + "static_assert(sizeof(packet::Selected<unsigned short>) == 2);"));
    assert(!lower(traits + "static_assert(sizeof(packet::Selected<char32_t>) == 2);"));
    assert(!lower(family + partials + select + "static_assert(sizeof(Key<const volatile int>) == 1); }"));
    assert(!lower(family + partials + partials + "}"));
    assert(!lower("namespace N { template<typename T> struct X { int data; }; }"));
    assert(!lower("namespace N { template<typename T> struct X { void f() {} }; }"));
    assert(!lower("namespace N { template<typename T> struct T {}; }"));
    assert(lower(R"cpp(extern "C++" {
namespace packet {
    enum class Byte : unsigned char;
    static_assert(sizeof(Byte) == 1);
    enum class Byte : unsigned char {};
    enum class Byte : unsigned char;
}
}
namespace packet {
    typedef unsigned long Word;
    enum struct Id : Word {};
}
namespace other { enum class Byte : unsigned short {}; }
enum class Status;
enum struct Status : signed int {};
static_assert(alignof(packet::Id) == 8);
static_assert(sizeof(Status) == 4);
typedef struct {
    packet::Byte tag;
    other::Byte code;
    Status state;
    packet::Id key;
    char tail[2 * sizeof(packet::Byte)];
} Frame;
extern "C" unsigned frame_size() { return sizeof(Frame); }
extern "C" unsigned byte_size() { return sizeof(packet::Byte); }
extern "C" unsigned code_size() { return sizeof(other::Byte); }
extern "C" unsigned word_align() { return alignof(packet::Id); }
extern "C" unsigned state_size() { return sizeof(Status); }
)cpp", "frame_size byte_size code_size word_align state_size"));
    assert(lower("namespace S { typedef unsigned long Index; }"
                 "enum class Code : S::Index; enum struct Code : unsigned long int {};"
                 "static_assert(sizeof(Code) == 8); static_assert(alignof(Code) == 8);"));
    assert(lower("enum class Key; enum class Key {}; enum class Key : int;"
                 "static_assert(sizeof(Key) == 4);"));
    assert(!lower("enum class Key : unsigned char {};", "", 8));
    assert(lower("enum class Key : unsigned char {};", "", 9, false, true));
    for (const char* bad : {
        "enum class E : unsigned char {}; enum class E : unsigned char {};",
        "enum class E : unsigned char; enum struct E : signed char {};",
        "enum class E : unsigned char {}; enum class E;",
        "enum class E; enum struct E : unsigned {};",
        "enum class E : unsigned long {}; enum class E : unsigned long long;",
        "enum class E : unsigned char { A };", "enum struct E : int {,};",
        "enum class E : float {};", "enum class E : int * {};",
        "enum class E : E {};", "enum class E : unsigned char {} value;",
        "enum class E : unsigned char {}", "enum class : unsigned char {};",
        "struct E; enum class E {};", "enum class E {}; union E;",
        "enum E { V }; enum class E {};", "enum class E {}; enum E { V };",
        "typedef int E; enum class E {};", "enum class E {}; typedef int E;",
        "namespace N { enum class E : unsigned char; } namespace N { enum class E : int {}; }",
        "enum class E : unsigned char {}; static_assert(sizeof(E) == 4);",
        "enum class E {}; typedef struct S { E code; } S;"
        "extern \"C\" int f(S *s) { return s->code; }",
        "enum class E {}; int f() { return E(); }",
        "enum class E {}; int f() { return E(1); }",
        "enum class E {}; int f() { return E; }",
        "enum class E {}; extern \"C\" int f(E e) { return e; }",
        "enum class E {}; extern \"C\" E f(int i) { return i; }",
        "enum class E {}; enum class F {}; extern \"C\" E f(F a) { return a; }",
        "namespace N { enum class E {}; } int f() { return N::E(0); }"
    }) assert(!lower(bad));
    assert(lower(R"cpp(extern "C" {
enum Direction { Left = -3, Down, Right = 7, East = Right, Up, };
typedef enum Flags { First = 0x20, Second, Last = First } Flags;
typedef enum { Empty = 0, Final = Second, Following } Label;
enum { Alternate = Down, FollowingAlternate };
int select_up() { return Up; }
int select_next() { return Following; }
int select_alias() { return Last; }
int select_negative() { return FollowingAlternate; }
}
static_assert(sizeof(enum Direction) == 4);
static_assert(alignof(Flags) == 4);
typedef struct {
    enum Direction facing;
    Flags mask;
    Label labels[2];
    char scratch[2 * sizeof(enum Direction)];
} View;
extern "C" int view_size() { return sizeof(View) + alignof(enum Direction) + sizeof(Label); }
)cpp", "select_up select_next select_alias select_negative view_size"));
    for (const char* bad : {
        "struct A { enum Missing value; };", "struct A { enum E v:3; };",
        "typedef enum { A } Anon; struct B { enum Anon item; };",
        "typedef enum Named { N } Alias; struct B { enum Alias item; };",
        "static_assert(sizeof(enum E) == 8);", "static_assert(alignof(enum E) == 1);",
        "struct B { enum E x[4 / sizeof(enum Missing)]; };"
    }) assert(!lower(std::string("enum E { Item };") + bad));
    assert(lower("enum Edge { Min = -2147483648, Max = 2147483647, Reset = 1, Next };"
                 "int value() { return Next; }", "_Z5valuev"));
    const std::string enum_routes = R"cpp(
        enum Choice { Left = -3, Alias = Left, Right = 4 };
        enum Other { Wrong = -3 };
        extern "C" unsigned first(unsigned n) { return n + 3; }
        unsigned second(unsigned n) { return n ^ 5u; }
        template<Choice C> inline unsigned choose(unsigned n) {
            if (C == Left) return first(n);
            else return second(n);
        }
    )cpp";
    assert(lower(enum_routes, "first _Z6secondj"));
    assert(lower(enum_routes + R"cpp(
        extern "C" unsigned a(unsigned x) { return choose<Alias>(x); }
        extern "C" unsigned b(unsigned x) { return choose<Right>(x); }
        template<Choice K> inline unsigned swap(unsigned n) {
            if (K != Left) return first(n);
            else return second(n);
        }
        extern "C" unsigned c(unsigned x) { return swap<Alias>(x); }
        extern "C" unsigned d(unsigned x) { return swap<Right>(x); }
    )cpp", "first _Z6secondj a first b _Z6secondj c _Z6secondj d first"));
    for (const char *bad : {
        "unsigned f(unsigned x) { return choose<Wrong>(x); }",
        "unsigned f(unsigned x) { return choose<-3>(x); }",
        "unsigned f(unsigned x) { return choose<Left,Right>(x); }",
        "unsigned f(unsigned x) { return choose<Unknown>(x); }",
        "unsigned f(unsigned x) { return choose(x); }",
        "unsigned f(unsigned x) { return choose<Left>(x,x); }",
        "unsigned f(unsigned x) { return choose<Left>(missing); }",
        "unsigned f(unsigned long x) { return choose<Left>(x); }",
        "unsigned f(unsigned x) { return choose<Left>(x) + 1; }",
        "int f(unsigned x) { return choose<Left>(x); }",
        "unsigned f(unsigned x) { return &choose<Left>; }",
        "unsigned choose(unsigned n) { return n; }"
    }) assert(!lower(enum_routes + bad));
    for (auto edit : {std::pair<const char*, const char*>{"Choice C", "Other C"},
                      {"Choice C", "Choice Right"}, {"Choice C", "Choice n"},
                      {"Choice C", "Choice C, Choice D"}, {"C == Left", "C == Wrong"},
                      {"C == Left", "n == Left"}, {"C == Left", "C = Left"},
                      {"return first(n)", "return first(n,n)"}, {"return second(n)", "return first(C)"},
                      {"return second(n)", "return missing(n)"}, {"return second(n)", "return choose(n)"},
                      {"return second(n)", "return second(n) + 1"},
                      {"unsigned second", "int second"}, {"second(unsigned n)", "second(int n)"}}) {
        auto invalid = enum_routes;
        invalid.replace(invalid.find(edit.first), strlen(edit.first), edit.second);
        assert(!lower(invalid));
    }
    // The declaration pass still sees the expression. Independently
    // check the frontend's value by colliding it with a switch label.
    auto check_enum = [&](const std::string& expr, int expected) {
        auto source = [&](int check) {
            return "enum { Start = 7 }; extern \"C\" { enum E { First = Start, Value = " + expr +
                ", Check = " + std::to_string(check) + " }; int choose(enum E e) { switch(e) { "
                "case Value: return 1; case Check: return 2; default: return 0; } } }";
        };
        assert(lower(source(expected == 0 ? 1 : 0), "choose"));
        assert(!lower(source(expected)));
    };
    check_enum("1 + 2", 3);
    check_enum("First + 50", 57);
    check_enum("First + 5 * 6 - 3", 34);
    check_enum("1 << 0", 1);
    check_enum("0 << 31", 0);
    check_enum("1u << 30", 1073741824);
    check_enum("2147483647 >> 31", 0);
    check_enum("First + 1 << 1 + 2 * 2 >> 3", 32);
    check_enum("(First << (1 << 2)) + (9 >> 1)", 116);
    check_enum("-(First << 2) + 3", -25);
    check_enum("32 >> 2 >> 1", 4);
    for (const char* bad : {
        "1 << -1", "1 << 32", "0 >> 32", "1 << 31", "1u << 31", "4 << 30",
        "-1 << 1", "(-1) >> 1", "2 << (4 - 5)", "1 << 30 + 2", "1 << 31 >> 1",
        "1 << 30 << 1", "1 << 0x10000000000000000", "1 <<", "1 >> >> 2"
    }) assert(!lower(std::string("enum E { X = ") + bad + " };"));
    check_enum("20 - 12 / 3 * 2 + 8 % 3", 14);
    check_enum("-13 / (First - 2)", -2);
    check_enum("-13 % (First - 2)", -3);
    check_enum("3 - -(2 * (First + 1))", 19);
    check_enum("+(0x10u + 07) / 2", 11);
    check_enum("2147483647 - 7 + Start", INT32_MAX);
    check_enum("-2147483647 - 1", INT32_MIN);
    check_enum("((((((((First))))))))", 7);
    std::string sum = "1";
    for (int i = 1; i < 32; ++i) sum += "+1";
    check_enum(sum, 32);
    assert(!lower("enum { X = " + sum + "+1 };"));
    assert(lower("enum { A = 1U, B, C = B + 50 }; enum { D = C - 60 };"));
    // A large enum must not consume a Symbol per value. Exercise chain
    // collisions, aliases and exact scratch-space exhaustion.
    std::string many = "enum Many {";
    for (unsigned i = 0; i < gpu_cxx::max_enumerators-1; ++i)
        many += "Item" + std::to_string(i) + ",";
    const unsigned enum_bytes = gpu_cxx::enum_heads_bytes +
                                gpu_cxx::max_enumerators * sizeof(gpu_cxx::Enumerator);
    assert(lower(many + "End = Item0};", "", enum_bytes));
    assert(!lower(many + "End = Item0};", "", enum_bytes-1));
    const auto large_switch = many + "End = Item0}; extern \"C\" { "
        "int code(enum Many m) { switch(m) { case End: return 1; default: return 2; } } }";
    assert(lower(large_switch, "code", enum_bytes + 512*sizeof(int32_t)));
    assert(!lower(large_switch, "", enum_bytes + 512*sizeof(int32_t) - 1));
    assert(!lower(many + "End, Extra};"));
    assert(!lower(many + "Item0};"));
    for (const char* bad : {
        "enum E {};", "enum class E { X };", "enum E : unsigned { X };",
        "enum E { A, A };", "enum E { A = B, B };", "enum E { A = A };",
        "enum E { A = 1,, B };", "enum E { A = 1 B };", "enum E { A = 1 + };",
        "enum E { A = (1 + 2 };", "enum E { A = 1 + 2) };", "enum E { A = () };",
        "enum E { A = (((((((((1))))))))) };", "enum E { A = (2,3) };", "enum E { A = (3)4 };",
        "enum E { A = 1 + missing };", "enum E { A = 1 + A };", "enum E { A = (B + 1), B };",
        "enum E { A = 1 / 0 };", "enum E { A = 2 % (1 - 1) };", "enum E { A = 1 + 2u_suffix };",
        "enum E { A = 2147483647 + 1 - 1 };", "enum E { A = 65536 * 65536 };",
        "enum E { A = -2147483648 - 1 };", "enum E { A = -2147483648, B = -A };",
        "enum E { A = -2147483648, B = A / -1 };", "enum E { A = -2147483648, B = A % -1 };",
        "enum E { A = 0U - 1 };", "enum E { A = 1U, B, C = B - 3 };", "enum E { A = 1U, B = -A };",
        "enum E { A = 1U, B = A, C = B + 2, D = C - 4 };", "enum E { A = 3 / -2u };",
        "enum E { A = 2147483647, B };", "enum E { A = -2147483649 };",
        "enum E { A = -1U };", "enum E { A = -0x80000000 };",
        "enum E { A = 18446744073709551617ULL };", "enum E { while };",
        "enum E { A }; enum F { A };", "enum E { A }; enum E { B };",
        "enum E { A }; struct E { int x; };", "struct E; enum E { A };",
        "int A(); enum E { A };", "enum E { A }; int A();",
        "enum E { A }; int f() { return E; }", "enum E { A }; int *f() { return A; }",
        "typedef enum E { X };", "enum E { A } object;", "enum E { A }"
    }) assert(!lower(bad));
    assert(lower(R"cpp(extern "C" {
enum Shade { Zero, Red = 4, Blue = 9, Green = 521, Crimson = Red, Dim = -1, White = 18 };
static inline enum Shade flip(enum Shade s, unsigned high) {
    switch (s) {
        case Zero:
        case Red: return Green;
        case Blue: return !high ? Red : White;
        case Green: return Blue;
        case Dim: return Red;
        default: return s;
    }
}
int flip_blue(unsigned high) { return flip(Blue, high); }
enum Shade tint(enum Shade s) {
    switch (s) {
        case Dim: return Green;
        case Green: return Crimson;
        default: return s;
    }
}
unsigned scaled(enum Shade s, unsigned flag, unsigned n) {
    if (!flag) return n;
    switch (s) {
        case Red:
        case Green: return (((n) + (2) - 1) / (2));
        default: return n;
    }
}
}
)cpp", "flip flip_blue flip tint scaled"));
    const std::string shades =
        "extern \"C\" { enum S { A, B, X = B, Y = A }; enum Other { O }; ";
    const std::string choose = shades + "static inline enum S f(enum S s, int flag) { switch(s) { ";
    const std::string body = "case A: return B; default: return s; } }";
    const auto scratch = gpu_cxx::enum_heads_bytes + 5*sizeof(gpu_cxx::Enumerator) + 512*sizeof(int32_t);
    assert(lower(choose + body + "}", "f", scratch));
    assert(!lower(choose + body + "}", "", scratch-1));
    for (const char* bad : {
        "case A: return A;", "default: return A;", "case A: case A: return B; default: return B;",
        "case A: case Y: return B; default: return B;", "case X: case B: return A; default: return A;",
        "case A: return B; default: default: return s;", "case O: return A; default: return s;",
        "case A: return O; default: return s;", "case A: return 1; default: return s;",
        "case B: return flag ? A : O; default: return s;", "case A: return flag; default: return s;",
        "case A: return !unknown ? B : A; default: return s;", "case B: break; default: return s;",
        "case B: return A; default:", "case A: return A; case B: return A; default: throw 1;"
    }) assert(!lower(choose + bad + "} } }"));
    for (const char* bad : {
        "int g() { return f(O, 1); }", "int g() { return f(0, 1); }",
        "int g() { return f(A); }", "int g() { return f(A, 1, 2); }",
        "int g(int *p) { return f(A, p); }", "void *g() { return f(A, 1); }",
        "int f(int, int);", "enum S f(enum S s, int flag) { return A; }"
    }) assert(!lower(choose + body + bad + "}"));
    for (const char* bad : {
        "int f(enum S s) { switch (s) { case A: return s; default: return 1; } }",
        "int f(enum S s, int n) { switch (n) { case A: return n; default: return 1; } }",
        "int f(enum S s, int n) { switch (s) { case A: return *n; default: return 1; } }",
        "int f(enum Missing s) { switch (s) { case A: return 2; default: return 1; } }",
        "enum S f(enum S s) { switch (s) { case A: return B; default: return s; } return B; }"
    }) assert(!lower(shades + bad + "}"));
    std::string labels = "extern \"C\" { enum Large {", cases;
    for (int i = 0; i <= 256; ++i) {
        auto name = "Key" + std::to_string(i);
        labels += name + "=" + std::to_string(i*512) + ",";
        if (i < 256) cases += "case " + name + ":";
    }
    labels += "}; int pick(enum Large k) { switch (k) { ";
    const std::string end_cases = "return 1; default: return 0; } } }";
    assert(lower(labels + cases + end_cases, "pick"));
    assert(!lower(labels + cases + "case Key256:" + end_cases));
    const std::string compare = R"cpp(extern "C" {
typedef unsigned long Size;
typedef int (*Compare)(const void *, const void *);
typedef Compare Predicate;
extern void *probe(const void *, const void *, Size, Size, Predicate)
    __attribute__((__nonnull__(1,2,5)));
extern __inline __attribute__((__gnu_inline__)) void *
probe(const void *needle, const void *base, Size items, Size stride, Predicate compare) {
    const void *mid;
    int diff;
    while (items) {
        mid = (const void *)(((const char *)base) + ((items >> 1) * stride));
        diff = (*compare)(needle, mid);
        if (diff == 0) { return (void *)mid; }
        if (diff > 0) {
            base = ((const char *)mid) + stride;
            --items;
        }
        items >>= 1;
    }
    return __null;
}
void *route(const void *key, const void *start, Size n, Size step, Compare test) {
    return probe(key, start, n, step, test);
}
}
)cpp";
    const char* compare_names = "probe _Z_gnu_inline_probe route _Z_gnu_inline_probe";
    assert(lower(compare, compare_names));
    auto edited_loop = [&](const std::string& old, const std::string& replacement) {
        std::string edited = compare;
        auto i = edited.find(old);
        assert(i != std::string::npos);
        return edited.replace(i, old.size(), replacement);
    };
    assert(lower(edited_loop("(*compare)", "compare"),
                 "probe _Z_gnu_inline_probe compare route _Z_gnu_inline_probe"));
    assert(lower(edited_loop("items >>= 1", "items >>= 3"), compare_names));
    assert(lower(edited_loop("return __null", "return nullptr"), compare_names));
    assert(lower(edited_loop("return __null", "return ((void *)0)"), compare_names));
    assert(lower(edited_loop("return __null", "return (void *)0L"), compare_names));
    for (const auto& bad : {
        edited_loop("typedef int (*Compare)", "typedef long (*Compare)"),
        edited_loop("(*Compare)(const void *, const void *)", "(*Compare)(void *, const void *)"),
        edited_loop("(*Compare)(const void *, const void *)", "(*Compare)(const void *)"),
        edited_loop("(*Compare)(const void *, const void *)", "(*Compare)(const void *, const void *, int)"),
        edited_loop("Size, Size, Predicate)", "Size, int, Predicate)"),
        edited_loop("Size, Size, Predicate)", "Size, Size, Compare)"),
        edited_loop("(*compare)(needle, mid)", "(*compare)(needle)"),
        edited_loop("(*compare)(needle, mid)", "(*unknown)(needle, mid)"),
        edited_loop("(*compare)(needle, mid)", "(*compare)(stride, mid)"),
        edited_loop("(*compare)(needle, mid)", "(*compare)(needle, mid, mid)"),
        edited_loop("mid = (const void *)", "base = (const void *)"),
        edited_loop("if (diff > 0)", "if (stride > 0)"),
        edited_loop("while (items)", "while (needle)"),
        edited_loop("((items >> 1) * stride)", "((items >> 64) * stride)"),
        edited_loop("((items >> 1) * stride)", "((items >> 1) * mid)"),
        edited_loop("const char *)base", "const void *)base"),
        edited_loop("return (void *)mid", "return mid"),
        edited_loop("return (void *)mid", "return (void *)stride"),
        edited_loop("return __null", "return (void *)mid"),
        edited_loop("return __null", "return ((void *)1)"),
        edited_loop("return __null", "return ((char *)0)"),
        edited_loop("return __null", "return ((void *)0 + 1)"),
        edited_loop("return __null", "return ((void *)0"),
        edited_loop("items >>= 1;", ""), edited_loop("items >>= 1", "items >>= 0"),
        edited_loop("items >>= 1", "stride >>= 1"), edited_loop("--items;", "--items; --items;"),
        edited_loop("--items;", "while (items) { --items; }"),
        edited_loop("n, step, test);", "step, n, test);"),
        edited_loop("n, step, test);", "n, step, nullptr);"),
        edited_loop("return probe(", "return route("),
        edited_loop("mid = (const void *)", "mid = " + std::string(17, '(') + "base" +
                    std::string(17, ')') + "; mid = (const void *)")
    }) assert(!lower(bad));
    const std::string records =
        "typedef struct { int n; } X; typedef struct { int n; } Y; extern \"C\" { "
        "int use(X); X make(); typedef __builtin_va_list List; int read(List);";
    for (const char* bad : {
        "int f(Y y) { return use(y); }", "int f(X *x) { return use(x); }",
        "int f(int n) { return use(n); }", "int f(X x) { return use(x+1); }",
        "int f(X x) { return x; }", "int f(X x) { return use(x)+1; }",
        "X make() { return make(); }", "void f() { make(); }", "void f(int n) { read(n); }",
        "int read(List args) { return args; }", "int f(X); int f(Y);"
    }) assert(!lower(records + bad + "}"));
    for (const char* bad : {
        "int v(...);", "int v(int,...,int);", "int v(int,...); int v(int);",
        "int v(int); int v(int,...);", "int v(int,...) {return 0;}",
        "int v(int,...); int f(){return v(1);}",
        "int v(int,...) __attribute__((__format__(__printf__,1,2)));",
        "int v(char*,...) __attribute__((__format__(__printf__,1,0)));",
        "int v(char*,...) __attribute__((__format__(__printf__,2,3)));",
        "int v(char*,...) __attribute__((__format__(unknown,1,2)));"
    }) assert(!lower(std::string("extern \"C\" { ") + bad + "}"));
    assert(lower("struct Stream; typedef struct Stream File; struct Stream;"
                 "typedef struct { long long n __attribute__((__aligned__(__alignof__(long long))));"
                 "long double d __attribute__((__aligned__(__alignof__(long double)))); } MaxAlign;"
                 "extern \"C\" int flush(File *);", "flush"));
    assert(lower("typedef long unsigned int Size; typedef unsigned long Size;"
                 "typedef struct { long long n; long double d; } Aligned;"
                 "typedef struct Tag { int n; union { unsigned code; char bytes[4]; } u; } State;"
                 "typedef struct { State first; Aligned second; } Pair;"
                 "typedef __builtin_va_list Args; extern \"C\" { extern Size total;"
                 "extern int test(const Pair *__restrict, Args *); }", "test"));
    assert(lower("extern \"C\" { extern int copy(void *__restrict p, int n) noexcept (true)"
                 " __attribute__ ((__nonnull__ (1))) __attribute__ ((__access__ (__write_only__, 1, 2)));"
                 " extern int inspect(int) noexcept __attribute__ ((__pure__)); }"
                 "int call() { return inspect(7); }", "copy inspect _Z4callv inspect"));
    for (bool narrow : {false, true}) {
        assert(lower("typedef wchar_t Wide; int size(Wide, char16_t, char32_t);"
                     "int size(wchar_t x, char16_t y, char32_t z) { return sizeof(wchar_t)+x+y+z; }",
                     "_Z4sizewDsDi _Z4sizewDsDi", gpu_cxx::source_tail, narrow));
    }
    assert(!lower("int f(char16_t);", "", gpu_cxx::source_tail, false, true));
    assert(lower("thread_local int (*compare)(const void *, const void *, void *);"
                 "thread_local void *context; thread_local unsigned count = 3;"
                 "extern \"C\" int apply(const void *a, const void *b) {"
                 "count = count + 1; return compare(a, b, context); }", "apply compare"));
    assert(lower("typedef int *P; int *duplicate(P); int *duplicate(int *p) { return p; }"
                 "int load(const int *p, const int *q) { return *p+*q; }"
                 "int layers(const int *const *, int **, const int *, int *);"
                 "int info(char16_t *, const wchar_t *, char16_t *);",
                 "_Z9duplicatePi _Z9duplicatePi _Z4loadPKiS0_ _Z6layersPKPKiPPiS0_S3_ _Z4infoPDsPKwS_"));
    assert(lower("extern \"C\" { extern \"C++\" { int consume(void *, const void *, void *) noexcept; }"
                 "int use(void *p) { return consume(p,p,p); } }"
                 "static int part(const void *p, const void *q) { return p == q; }"
                 "extern \"C\" int wrapper(void *p) { return part(p,p); }",
                 "_Z7consumePvPKvS_ use _Z7consumePvPKvS_ _ZL4partPKvS0_ wrapper _ZL4partPKvS0_"));
    assert(lower(R"cpp(extern "C" {
        int sum(int a, int b, int c) noexcept;
        extern inline __attribute__((__gnu_inline__)) int
        __attribute__((__leaf__)) sum(int a, int b, int c) noexcept { return (a+b+c); }
    })cpp", "sum _Z_gnu_inline_sum"));
    const std::string state_wrapper = R"cpp(typedef unsigned long Count;
typedef struct { unsigned code; } State;
extern "C" {
extern Count translate(wchar_t *__restrict dest, const char *__restrict p, Count len, State *__restrict st) noexcept(true);
extern Count initial(const char *__restrict p, Count len, State *__restrict st) noexcept(true);
extern Count length(const char *__restrict p, Count len, State *__restrict st) noexcept(true);
extern inline __attribute__((__gnu_inline__)) Count
__attribute__((__leaf__)) length(const char *__restrict p, Count len, State *__restrict st) noexcept(true) {
    return (st != __null ? translate(__null, p, len, st) : initial(p, len, __null));
}
}
namespace text { using ::length; }
extern "C" Count direct(const char *x, Count size, State *context) { return length(x, size, context); }
extern "C" Count imported(const char *data, Count n, State *active) { return text::length(data, n, active); }
)cpp";
    const std::string state_symbols = "translate initial length _Z_gnu_inline_length translate initial ";
    const std::string optimized_calls = "direct translate initial imported translate initial";
    assert(lower(state_wrapper, state_symbols + "direct length imported length",
                 gpu_cxx::source_tail, false, true));
    assert(lower(state_wrapper, state_symbols + optimized_calls,
                 gpu_cxx::source_tail, false, false, "", 0, 1, "", true));
    assert(!lower(state_wrapper, "", gpu_cxx::source_tail, false, true, "", 0, 1, "", true));
    auto edit_state = [&](const std::string& from, const std::string& to) {
        auto program = state_wrapper;
        size_t at = program.find(from);
        assert(at != std::string::npos);
        return program.replace(at, from.size(), to);
    };
    for (const auto& bad : {
        edit_state("wchar_t *__restrict dest", "const wchar_t *__restrict dest"),
        edit_state("wchar_t *__restrict dest", "unsigned *__restrict dest"),
        edit_state("State *__restrict st", "const State *__restrict st"),
        edit_state("State *__restrict st", "void *__restrict st"),
        edit_state("st != __null", "st == __null"),
        edit_state("st != __null", "p != __null"),
        edit_state("translate(__null, p", "translate(st, p"),
        edit_state("translate(__null, p", "translate(__null, __null"),
        edit_state("len, st)", "len, __null)"),
        edit_state("initial(p, len, __null)", "initial(p, len, st)"),
        edit_state("initial(p, len, __null)", "length(p, len, __null)"),
        edit_state("noexcept(true);", ";"),
        edit_state("noexcept(true);", "noexcept(true) __attribute__((__nonnull__(1)));"),
        edit_state("noexcept(true);\nextern Count length", "noexcept(true) __attribute__((__nonnull__(3)));\nextern Count length"),
        edit_state("length(x, size, context)", "length(x++, size, context)"),
        edit_state("length(x, size, context)", "length(x, context, context)"),
        edit_state("State *context", "void *context"),
        edit_state("Count direct", "int direct")
    }) assert(!lower(bad));
    assert(!lower("typedef struct { unsigned code; } Other;" +
                  edit_state("State *__restrict st", "Other *__restrict st")));
    assert(!lower(state_wrapper + R"cpp(
extern "C" Count translate(wchar_t *, const char *, Count, State *) noexcept __attribute__((__nonnull__(1)));
)cpp"));
    assert(!lower(state_wrapper + R"cpp(
extern "C" Count length(const char *, Count, State *) noexcept __attribute__((__nonnull__(3)));
)cpp"));
    assert(!lower(state_wrapper + R"cpp(
extern "C" Count initial(const char *, Count, State *) noexcept __attribute__((__nonnull__(3)));
)cpp"));
    const std::string guarded = R"cpp(typedef unsigned int Point;
extern "C" {
extern Point expand(int c) noexcept(true);
extern int reduce(Point c) noexcept(true);
extern Point expand_external(int c) noexcept(true) asm("expand");
extern inline __attribute__((__gnu_inline__)) Point
__attribute__((__leaf__)) expand(int b) noexcept(true) {
    return (__builtin_constant_p(b) && b >= '\x20' && b <= '\x7f'
            ? (Point)b : expand_external(b));
}
extern int reduce_external(Point c) noexcept(true) asm("reduce");
extern inline __attribute__((__gnu_inline__)) int
__attribute__((__leaf__)) reduce(Point w) noexcept(true) {
    return (__builtin_constant_p(w) && w >= L'\0' && w <= L'\x7f'
            ? (int)w : reduce_external(w));
}
}
namespace codec { using ::expand; using ::reduce; }
extern "C" Point dynamic_up(int x) { return codec::expand(x); }
extern "C" int dynamic_down(Point x) { return reduce(x); }
extern "C" Point literal_up() { return expand(65); }
extern "C" int literal_down() { return codec::reduce(127); }
extern "C" Point boundary_up() { return expand(128); }
extern "C" int boundary_down() { return reduce(128); }
extern "C" Point below() { return expand(31); }
extern "C" Point edge() { return expand(' '); }
extern "C" int zero() { return reduce(L'\0'); }
)cpp";
    const std::string guard_names =
        "expand reduce expand_external _Z_gnu_inline_expand expand_external "
        "reduce_external _Z_gnu_inline_reduce reduce_external dynamic_up expand dynamic_down reduce ";
    const std::string constant_names =
        "literal_up literal_down boundary_up expand boundary_down reduce below expand edge zero";
    const std::string external_names =
        "literal_up expand literal_down reduce boundary_up expand boundary_down reduce below expand edge expand zero reduce";
    for (bool narrow : {false, true}) {
        for (bool optimize : {false, true, false})
            assert(lower(guarded, guard_names + (optimize ? constant_names : external_names),
                         gpu_cxx::source_tail, narrow, true, "", 0, 1, "", optimize));
    }
    auto edit_guard = [&](const std::string& from, const std::string& to) {
        auto program = guarded;
        size_t at = program.find(from);
        assert(at != std::string::npos);
        return program.replace(at, from.size(), to);
    };
    for (const auto& bad : {
        edit_guard("asm(\"expand\")", "asm(\"different\")"),
        edit_guard("extern Point expand_external", "extern int expand_external"),
        edit_guard("expand_external(int c)", "expand_external(Point c)"),
        edit_guard("expand_external(int c)", "expand_external(int c, ...)"),
        edit_guard("__builtin_constant_p(b)", "__builtin_constant_p(1)"),
        edit_guard("b >=", "b >"),
        edit_guard("b <=", "c <="),
        edit_guard("b <=", "b++ <="),
        edit_guard("'\\x20'", "'\\x80'"),
        edit_guard("b <= '\\x7f'", "b <= '\\x1f'"),
        edit_guard("L'\\x7f'", "'\\x7f'"),
        edit_guard("L'\\0'", "L'AB'"),
        edit_guard("(Point)b", "(int)b"),
        edit_guard("(Point)b", "(Point)1"),
        edit_guard("expand_external(b)", "expand(b)"),
        edit_guard("expand_external(b)", "expand_external(b + 1)"),
        edit_guard("expand(65)", "expand(65 + 1)"),
        edit_guard("expand(65)", "expand(65_suffix)"),
        edit_guard("codec::expand(x)", "codec::expand(x++)"),
        edit_guard("dynamic_down(Point x)", "dynamic_down(int x)")
    }) assert(!lower(bad));
    const std::string throwing = edit_guard("expand_external(int c) noexcept(true)", "expand_external(int c)");
    assert(lower(throwing, guard_names + external_names));
    assert(!lower(throwing, "", gpu_cxx::source_tail, false, true, "", 0, 1, "", true));
    const auto header_end = throwing.find("extern \"C\" Point dynamic_up");
    assert(header_end != std::string::npos);
    const std::string guard_header = throwing.substr(0, header_end);
    assert(lower(guard_header + "extern \"C\" Point ok() { return expand(65); }",
                 guard_names.substr(0, guard_names.find("dynamic_up")) + "ok",
                 gpu_cxx::source_tail, false, true, "", 0, 1, "", true));
    assert(!lower(guard_header + "extern \"C\" Point bad() { return expand(150); }",
                  "", gpu_cxx::source_tail, false, true, "", 0, 1, "", true));
    // Retain private GNU inline bodies and verify direct calls use their
    // forwarded target rather than the original external assembly label.
    assert(lower(R"cpp(extern "C++" {
    extern char *target(char *, int) noexcept asm("route_target");
    extern const char *target(const char *, int) noexcept asm("route_target");
    extern char *choose(char *, int) noexcept asm("route_outer");
    extern const char *choose(const char *, int) noexcept asm("route_outer");
    extern __inline __attribute__((__always_inline__)) __attribute__((__gnu_inline__))
    char *choose(char *s, int c) noexcept { return target(s,c); }
    extern __inline __attribute__((__gnu_inline__, __always_inline__))
    const char *choose(const char *s, int c) noexcept { return target(s,c); }
    extern void *scan(void *, int, unsigned long) noexcept asm("memchr");
    extern const void *scan(const void *, int, unsigned long) noexcept asm("memchr");
    extern __inline __attribute__((__always_inline__, __gnu_inline__))
    const void *scan(const void *s, int c, unsigned long n) noexcept {
        return __builtin_memchr(s,c,n);
    }
}
extern "C" char *select_byte(char *s, int c) { return choose(s,c); }
extern "C" const char *select_const(const char *s, int c) { return choose(s,c); }
extern "C" const void *search(const void *s, int c, unsigned long n) { return scan(s,c,n); }
)cpp",
                 "_Z6targetPci _Z6targetPKci _Z6choosePci _Z6choosePKci "
                 "_ZL6choosePci _Z6targetPci _ZL6choosePKci _Z6targetPKci "
                 "_Z4scanPvim _Z4scanPKvim _ZL4scanPKvim _Z4scanPKvim "
                 "select_byte _Z6targetPci select_const _Z6targetPKci search _Z4scanPKvim"));
    const std::string search_proto =
        "char *find(char *, int) noexcept asm(\"strchr\");"
        "const char *find(const char *, int) noexcept asm(\"strchr\");";
    const std::string always =
        "extern inline __attribute__((__always_inline__, __gnu_inline__)) ";
    const std::string head = always + "char *find(char *s, int c) noexcept ";
    const std::string good = "{ return __builtin_strchr(s, c); }";
    assert(lower(search_proto + head + good, "_Z4findPci _Z4findPKci _ZL4findPci _Z4findPci"));
    for (const char* bad : {
        "{ return __builtin_strchr(c,s); }", "{ return __builtin_strchr(s,c+1); }",
        "{ return __builtin_strchr(s,0); }", "{ return __builtin_strchr(s,c); return s; }",
        "{ return __builtin_strrchr(s,c); }", "{ return __builtin_unknown(s,c); }",
        "{ return find(s,c); }", "{ return s; }", "{ }", ";"
    }) assert(!lower(search_proto + head + bad));
    assert(!lower(search_proto + head + good + head + good));
    assert(!lower(search_proto + "char *before(char *s) { return find(s,1); }" + head + good));
    assert(!lower(search_proto + always + "char *find(char *s, int c) " + good));
    assert(!lower(search_proto + "extern inline char *find(char *s, int c) noexcept " + good));
    assert(!lower("char *find(char *, int) noexcept asm(\"strchr\");" + head + good));
    const std::string pair =
        "extern \"C++\" {"
        "extern void *locate(void *, int, unsigned long) noexcept(true) __asm (\"search_bytes\");"
        "extern const void *locate(const void *, int, unsigned long) noexcept(true)"
        " __asm (\"search_bytes\") __attribute__((__nonnull__(1))); }";
    assert(lower(pair +
                 "extern \"C\" void *mutable_part(void *p, int v, unsigned long n) { return locate(p,v,n); }"
                 "extern \"C\" const void *const_part(const char *p, unsigned long n) { return locate(p,3,n); }",
                 "_Z6locatePvim _Z6locatePKvim mutable_part _Z6locatePvim const_part _Z6locatePKvim"));
    assert(lower("const char *at(const char *) asm(\"read_at\"); char *at(char *) asm(\"read_at\");"
                 "char *at(char *) asm(\"read_at\"); extern \"C\" char *get(char *p) { return at(p); }",
                 "_Z2atPKc _Z2atPc _Z2atPc get _Z2atPc"));
    assert(lower("extern \"C\" { extern int read_code(int); extern int read_code(int) __asm__(\"\" \"code_at\"); }"
                 "int read() { return read_code(0); }", "read_code read_code _Z4readv read_code"));
    for (const char *bad : {
        "void *f(const void *p, unsigned long n) { return locate(p,0,n); }",
        "void *f(void *p, unsigned long n) { return locate(p+1,0,n); }",
        "void *f(void *p, unsigned long n) { return locate(p,p,n); }",
        "void *f(void *p, unsigned long n) { return locate(p,0,n)+1; }",
        "void *f(void *p) { return locate(p,0); }",
        "void *f(void *p, unsigned long n) { return locate(0,0,n); }",
        "void *f(void **p, unsigned long n) { return locate(p,0,n); }",
        "const void *locate(const void *,long,unsigned long) noexcept asm(\"search_bytes\");"
    }) assert(!lower(pair + bad));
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
    std::string args = "char32_t";
    for (unsigned i = 1; i < gpu_cxx::max_params; ++i) args += ",char32_t";
    std::string encoded;
    for (unsigned i = 0; i < gpu_cxx::max_params; ++i) encoded += "Di";
    assert(lower("int wide(" + args + ");", "_Z4wide" + encoded));
    assert(!lower("int wide(" + args + ",int);"));
    assert(!lower("int " + std::string(256, 'a') + "();"));

    // The one-based namespace and overload indices must retain bit 9.
    std::string crowded;
    for (unsigned i = 0; i < 900; ++i)
        crowded += "typedef int Type" + std::to_string(i) + ";";
    assert(lower(crowded + R"cpp(namespace high {
        typedef Type899 ID;
        void sink(ID);
        __attribute__((__always_inline__)) inline void sink() {}
    }
    extern "C" void call(high::ID id) { high::sink(id); high::sink(); }
    )cpp", "_ZN4high4sinkEi _ZN4highL4sinkEv call _ZN4high4sinkEi _ZN4highL4sinkEv"));
    // A temporary name colliding with an earlier typedef must not hide
    // that typedef after the first function ends and the slot is reused.
    std::string temporary;
    for (unsigned i = 0;; ++i) {
        temporary = "arg" + std::to_string(i);
        if ((fnv1a_hash(temporary.data(), temporary.size()) ^ fnv1a_hash("Type0", 5)) %
            gpu_cxx::SymbolIndex::buckets == 0) break;
    }
    assert(lower(crowded + "int one(int " + temporary + ") { return " + temporary + "; }"
                 "Type0 two(Type899 x) { return x; }", "_Z3onei _Z3twoi"));
    assert(lower("void depth(int ********);", "_Z5depthPPPPPPPPi"));
    assert(!lower("void depth(int *********);"));

    // Fill the symbol table with maximum-length signatures, then redeclare
    // the first. A new source name must fail even if its ABI name is short.
    std::string full, names;
    for (unsigned i = 0; i <= gpu_cxx::max_symbols; ++i) {
        std::string id = "fn" + std::to_string(i % gpu_cxx::max_symbols);
        id.resize(255, 'x');
        full += "int " + id + "(" + args + ");";
        if (i) names += " ";
        names += "_Z255" + id + encoded;
    }
    assert(lower(full, names));
    assert(!lower(full + "int extra();"));
    const unsigned used = (gpu_cxx::max_symbols + 1) * (2 + 3 + 255 + encoded.size() + 1);
    assert(!lower(full, "", used - 1));
    for (const char* bad : {
        "int f() asm(\"\");", "int f() asm(\"bad-name\");", "int f() asm(\"3x\");",
        "int f() asm(\"bad\\n\");", "int f() asm(\"a\" \"b\");", "int f() asm(L\"wide\");",
        "int f() asm(\"one\"); int f() asm(\"two\");", "int f() asm(\"one\") { return 0; }",
        "int main() asm(\"other\");", "int f() { return 0; } int f() asm(\"one\");",
        "char *f(char *) asm(\"a\"); const char *f(const char *) asm(\"b\");",
        "char *f(char *) asm(\"a\"); const char *f(char *) asm(\"a\");",
        "char *f(char *); const char *f(const char *) asm(\"a\");",
        "char *f(char *, int) asm(\"a\"); const char *f(const char *, long) asm(\"a\");",
        "char *f(char *) asm(\"a\"); const char *f(const char *);",
        "char *f(char *) asm(\"a\"); char *f(const char *) asm(\"a\");",
        "extern \"C\" { extern int f(int) noexcept(false); }",
        "extern \"C\" int f(int) noexcept { return 1; }",
        "extern \"C\" int f(int) noexcept; int f(int);",
        "extern \"C\" int f(int) __attribute__((unknown));",
        "extern \"C\" int f(int) __attribute__((__nonnull__(2)));",
        "int f(wchar_t); int f(unsigned);", "extern \"C\" int f(wchar_t); int f(unsigned);",
        "int f(char16_t); int f(unsigned short);", "typedef int wchar_t;",
        "struct A; union A;", "struct A { int n; }; struct A { int n; };",
        "struct A { struct A item; };", "struct A { int bits:0; };", "struct A { int bits:33; };",
        "struct A { double bits:8; };", "struct A { char b[2 - 3]; };",
        "struct A { int b[(8 / (4 - 4))]; };", "struct A { int b[8 / 0]; };",
        "struct A { int b[(8 / (2 * sizeof(long)))]; };", "struct A { int b[12 / ()]; };",
        "struct A { int b[8 / (2 * 2]; };", "struct A { int b[8 / 2)]; };",
        "struct A { int b[18446744073709551617ULL]; };", "struct A { int b[64 / (int)]; };",
        "struct A { int b[2 * 32768]; };", "struct A { int b[0 - 3 + 4]; };",
        "struct A { int b[2 * (3 + sizeof(char)) / (4 - 2) - 4]; };",
        "struct A { int b[(((((((((1)))))))))]; };",
        "struct A { char b[9 * sizeof(void)]; };", "struct A { char b[10 * f()]; };",
        "struct A { int g(); };", "struct A { int n = 3; };", "struct { int n; };",
        "typedef void F(void,int);", "typedef int F(int x,int x);", "typedef int F(int,...);",
        "typedef int F(int); int f(F);", "typedef struct A *Pointer; int f(Pointer);",
        "extern \"C\" int open() __attribute__((__malloc__));",
        "extern \"C\" char *open() __attribute__((__malloc__(undeclared,1)));",
        "extern \"C\" { int close(int); char *open() __attribute__((__malloc__(close,1))); }",
        "extern \"C\" char *open() __attribute__((__malloc__(__builtin_free,2)));",
        "extern \"C\" void f(int a[8]) {}", "extern \"C\" void f(int a[0]);",
        "typedef struct { int n __attribute__((__aligned__(__alignof__(double)))); } Bad;",
        "typedef struct { int n __attribute__((packed)); } Bad;", "struct namespace;",
        "typedef int Word; typedef long Word;", "typedef struct { int n; int n; } Repeated;",
        "typedef struct { int n = 1; } Init;", "typedef struct { int fn(); } Class;",
        "typedef struct { int n; } S; int f(S);", "typedef struct { int a[]; } Flex;",
        "thread_local int f();", "thread_local int run = f();", "extern thread_local int x;",
        "thread_local const int x = 1;", "thread_local int (*call)(...);",
        "thread_local int (*call)(int); int f() { return call(); }",
        "thread_local void *p = 1;", "int f() { thread_local int n; return n; }",
        "int f(int); int f(unsigned);", "long f(int); int f(int);",
        "int f(char); int f(signed char);", "int f(long); int f(long long);",
        "int f(); int f(int);", "int f() {return 0;} int f() {return 2;}",
        "int f(); extern \"C\" int f();", "extern \"C\" int f(int); int f(double);",
        "extern \"C\" int _Z1fv(); int f();", "int f(int &);", "int f(int *); int f(const int *);",
        "int f(int *); int f(unsigned *);", "int *f(); char *f();", "int *f(); const int *f();",
        "typedef struct Tag Tag; int f(Tag *);", "int f(int *********);", "int f(const int ********);",
        "static int main(){return 0;}", "int f(); static int f();",
        "extern \"C\" int f(); extern \"C++\" int f();", "extern \"Rust\" int f();", "int f(int[][]);", "int f(void x);",
        "int f(int, void);", "int f(int, ...);", "int f(int = 3);", "int x;",
        "int f() noexcept; int f();", "int f() { return missing(); }", "int f(int); int g(){return f();}",
        "int f(int); int g(){return f(1,2);}", "int f(); int g() { return f; }",
        "int main(int);", "void main();", "int main() { return main(); }",
        "int operator+(int);", "int class();", "namespace ns { int f();",
        "void f(){return 1;}", "void f(); int g(){return f();}", "void f(); void g(){f()+2;}",
        "int f(){return 1_hello;}", "double f(){return 2.0_suffix;}", "int f(){return 1uu;}",
        "template<class T> T f(T);", "int f(){ return 1_suffix; }"
    }) assert(!lower(bad));
    puts("C++ device lowering and symbol lookup passed");
}
