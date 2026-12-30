// Build once as a target object and once as a CPU driver for the device header.
// Keep the declarations independent of the encoder's representation.
#ifdef MANGLE_REFERENCE
using Byte = unsigned char;
using Size = __SIZE_TYPE__;
struct Layout {};
struct Table {};
struct uint8x16x4_t { Byte data[64]; };
enum Format { Plain };

extern "C" void export_data(Byte*, unsigned, const Byte*, unsigned, Format) {}
extern "C" void sort_data(void*, Size, Size, int (*)(const void*, const void*, void*), void*) {}
[[gnu::used]] static int compare(const void*, const void*) { return 0; }
[[gnu::used]] static void shift(int&, int&) {}
void overload(decltype(nullptr)) {}
void overload(__bf16) {}
void precision(long double, long double, const long double*, const long double*) {}
#ifndef __clang__
void abi_floats(_Float32, _Float64, _Float128, _Float32x, _Float64x) {}
void binary128(const _Float128*, const _Float128*) {}
#endif
void bfloat(__bf16, __bf16, const __bf16*, const __bf16*) {}
void overload(unsigned) {}
void overload(int) {}
void overload(char, signed char, Byte, short, unsigned short, long, Size,
              long long, unsigned long long, __int128, unsigned __int128,
              float, double, long double, wchar_t, char16_t, char32_t) {}
void qualifiers(const int, const int*, const int* const*, const int* const&,
                volatile const int*, volatile const int*, int&&, int&&) {}
void log_text(const char*, ...) {}
void any(...) {}
void inspect(Format, const Layout*, Layout&, const Layout&, const Layout*, Table*) {}
namespace std {
void __check_name(decltype(nullptr)) {}
[[gnu::used]] static void __check_local(int) {}
}
namespace codec {
struct Mode {};
struct Range {};
[[gnu::used]] static void build(Byte*, Size, const Mode&) {}
void mix(const Mode&, Mode, Range*, const Mode&, Range*, int&, int&) {}
Mode* get_modes() { return nullptr; }
template<unsigned N, bool W> [[gnu::used]] static void line(Byte*, Byte*, Size, const Size*, bool, uint8x16x4_t) {}
template void line<16, true>(Byte*, Byte*, Size, const Size*, bool, uint8x16x4_t);
}
void use(codec::Mode*, const codec::Range&, codec::Mode*) {}
template<unsigned N, bool W> [[gnu::used]] static void transfer(void*, void*, const Layout*, unsigned, Size,
                                                  unsigned, unsigned, unsigned, unsigned) {}
template void transfer<4, false>(void*, void*, const Layout*, unsigned, Size,
                                  unsigned, unsigned, unsigned, unsigned);
template<unsigned N> [[gnu::used]] static void init(Table*, Size, unsigned, unsigned) {}
template void init<4294967295u>(Table*, Size, unsigned, unsigned);
template<bool W> [[gnu::used]] static void copy(Byte*, Byte*, Size, const Table*) {}
template void copy<true>(Byte*, Byte*, Size, const Table*);
template<class T> [[gnu::used]] static void unpack(int, T, Byte*) {}
template void unpack<unsigned>(int, unsigned, Byte*);
template void unpack<Size>(int, Size, Byte*);
template<class T, class U> U* map(T, T, U*, U*, const T&, const T&, codec::Mode*) { return nullptr; }
template int* map<codec::Mode, int>(codec::Mode, codec::Mode, int*, int*,
                                    const codec::Mode&, const codec::Mode&, codec::Mode*);
void many(int*, short*, char*, long*, bool*, unsigned*, float*, double*, Size*, Byte*,
          Format*, Layout*, Table*, Table*, Layout*) {}
// Exercise the last substitution slot and a multi-digit base-36 reference.
void deep(bool********, char********, signed char********, Byte********,
          short********, unsigned short********, int********, unsigned********,
          long********, Size********, long long********, unsigned long long********,
          unsigned long long********) {}

#else
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#define __device__
#include "../../src/gpu_a64_mangle.cuh"
#undef __device__

using namespace a64_mangle;
using K = Kind;
using L = Layer;
using A = ArgKind;

template<unsigned N> constexpr Text text(const char (&s)[N]) { return {s, N - 1}; }

static Dialect dialect;

static void check(const Function& fn) {
    char out[1024];
    unsigned len;
    assert(mangle(fn, out, sizeof out, len, dialect) == Status::Ok);
    assert(len && len == std::strlen(out));
    std::puts(out);
    char buf[sizeof out + 1];
    for (unsigned cap = 0; cap <= len + 1; ++cap) {
        std::memset(buf, '@', sizeof buf);
        unsigned written = ~0u;
        Status status = mangle(fn, buf, cap, written, dialect);
        assert(buf[cap] == '@');
        if (cap > len) {
            assert(status == Status::Ok && written == len && !std::strcmp(buf, out));
        } else {
            assert(status == Status::NoSpace && written == 0 && (!cap || !buf[0]));
        }
    }
}

template<unsigned N>
static void test(Name name, const Type (&params)[N], Linkage linkage = Linkage::External,
                 const TemplateArg* args = nullptr, unsigned count = 0, Type result = {K::Void}) {
    check({name, params, N, linkage, false, args, count, result});
}

static void reject(Function fn, Status expected = Status::Invalid) {
    char buf[4096] = "stale";
    unsigned len = 99;
    assert(mangle(fn, buf, sizeof buf, len) == expected);
    assert(!len && !buf[0]);
}

static void negative_tests() {
    const Name name{text("invalid")};
    reject({});
    reject({{text("bad:name")}});
    reject({{text("1abc")}});
    reject({{text("func"), text("std")}, nullptr, 0, Linkage::C});
    reject({{{nullptr, 4}}});
    reject({{{"x", 256}}}, Status::Limit);
    reject({name, nullptr, 1});
    reject({name, nullptr, 65}, Status::Limit);
    reject({name, nullptr, 0, Linkage::External, false, nullptr, 9}, Status::Limit);
    const Type invalid[] = {
        {}, {K::Void}, {K::Void, {L::Const, L::LRef}}, {K::Named},
        {K::TemplateParam}, {K::Int, {L::LRef, L::Pointer}}, {K::Int, {L::End, L::Pointer}},
        {K::Int, {L::Const, L::Volatile}}, {Kind(255)}, {K::Int, {Layer(255)}}
    };
    for (const auto& t : invalid) reject({name, &t, 1});
    TemplateArg arg{A::Bool, 2};
    Function fn{name, nullptr, 0, Linkage::External, false, &arg, 1, {K::Void}};
    reject(fn);
    arg.value = 1;
    fn.linkage = Linkage::C;
    reject(fn);
    fn.linkage = Linkage::External;
    fn.result = {K::TemplateParam};
    reject(fn);
    fn.result = {};
    reject(fn);
}

static void substitution_limit() {
    Type deep[13];
    for (unsigned i = 0; i < 13; ++i) {
        deep[i] = {Kind(unsigned(K::Bool) + i)};
        for (auto& l : deep[i].layers) l = L::Pointer;
    }
    const Name name{text("deep")};
    reject({name, deep, 13}, Status::Limit);
    deep[12] = deep[11];
    test(name, deep);
    unsigned len = 42;
    assert(mangle({name}, nullptr, 10, len) == Status::Invalid && !len);
}

int main(int argc, char** argv) {
    assert(argc == 2);
    dialect = std::strcmp(argv[1], "clang") == 0 ? Dialect::Clang : Dialect::GCC;
    const Linkage local = Linkage::Internal;
    const Text codec = text("codec");
    const Name layout{text("Layout")}, table{text("Table")}, mode{text("Mode"), codec};
    const Type u{K::UInt}, size{K::ULong}, bytes{K::UChar, {L::Pointer}};
    const Type ptr{K::Void, {L::Pointer}}, cptr{K::Void, {L::Const, L::Pointer}};
    const Type ref{K::Int, {L::LRef}}, format{K::Named, {}, {text("Format")}};
    const Type layout_ptr{K::Named, {L::Const, L::Pointer}, layout};
    const Type table_ptr{K::Named, {L::Pointer}, table};
    const Type mode_ref{K::Named, {L::Const, L::LRef}, mode};
    const Type mode_ptr{K::Named, {L::Pointer}, mode};
    const Type range_ptr{K::Named, {L::Pointer}, {text("Range"), codec}};
    // C language linkage needs only the identifier, including for callback APIs.
    check({{text("export_data")}, nullptr, 0, Linkage::C});
    check({{text("sort_data")}, nullptr, 0, Linkage::C});
    test({text("compare")}, {cptr, cptr}, local);
    test({text("shift")}, {ref, ref}, local);
    test({text("__check_name"), text("std")}, {{K::NullPtr}});
    test({text("__check_local"), text("std")}, {{K::Int}}, local);
    test({text("overload")}, {{K::NullPtr}});
    test({text("overload")}, {{K::BFloat16}});
    const Type extended{K::LongDouble, {L::Const, L::Pointer}};
    test({text("precision")}, {{K::LongDouble}, {K::LongDouble}, extended, extended});
    if (dialect == Dialect::GCC) {
        test({text("abi_floats")}, {{K::Float32}, {K::Float64}, {K::Float128}, {K::Float32x}, {K::Float64x}});
        const Type quad{K::Float128, {L::Const, L::Pointer}};
        test({text("binary128")}, {quad, quad});
    }
    const Type bfptr{K::BFloat16, {L::Const, L::Pointer}};
    test({text("bfloat")}, {{K::BFloat16}, {K::BFloat16}, bfptr, bfptr});
    test({text("overload")}, {u});
    test({text("overload")}, {{K::Int}});
    test({text("overload")}, {{K::Char}, {K::SChar}, {K::UChar}, {K::Short}, {K::UShort},
        {K::Long}, size, {K::LongLong}, {K::ULongLong}, {K::Int128}, {K::UInt128},
        {K::Float}, {K::Double}, {K::LongDouble}, {K::WChar}, {K::Char16}, {K::Char32}});
    const Type cvp{K::Int, {L::ConstVolatile, L::Pointer}}, rr{K::Int, {L::RRef}};
    test({text("qualifiers")}, {{K::Int, {L::Const}}, {K::Int, {L::Const, L::Pointer}},
        {K::Int, {L::Const, L::Pointer, L::Const, L::Pointer}},
        {K::Int, {L::Const, L::Pointer, L::Const, L::LRef}}, cvp, cvp, rr, rr});
    const Type string{K::Char, {L::Const, L::Pointer}};
    check({{text("log_text")}, &string, 1, Linkage::External, true});
    check({{text("any")}, nullptr, 0, Linkage::External, true});
    test({text("inspect")}, {format, layout_ptr, {K::Named, {L::LRef}, layout},
        {K::Named, {L::Const, L::LRef}, layout}, layout_ptr, table_ptr});
    test({text("build"), codec}, {bytes, size, mode_ref}, local);
    test({text("mix"), codec}, {mode_ref, {K::Named, {}, mode}, range_ptr, mode_ref,
                                range_ptr, ref, ref});
    check({{text("get_modes"), codec}});
    test({text("use")}, {mode_ptr, {K::Named, {L::Const, L::LRef}, range_ptr.name}, mode_ptr});
    const TemplateArg line[] = {{A::UInt, 16}, {A::Bool, 1}};
    test({text("line"), codec}, {bytes, bytes, size, {K::ULong, {L::Const, L::Pointer}},
        {K::Bool}, {K::Named, {}, {text("uint8x16x4_t")}}}, local, line, 2);
    const TemplateArg transfer[] = {{A::UInt, 4}, {A::Bool, 0}};
    test({text("transfer")}, {ptr, ptr, layout_ptr, u, size, u, u, u, u}, local, transfer, 2);
    const TemplateArg max{A::UInt, ~0u};
    test({text("init")}, {table_ptr, size, u, u}, local, &max, 1);
    test({text("copy")}, {bytes, bytes, size, {K::Named, {L::Const, L::Pointer}, table}},
         local, line + 1, 1);
    const Type t{K::TemplateParam}, tp{K::TemplateParam, {L::Pointer}, {}, 1};
    for (Type k : {u, size}) {
        TemplateArg arg{A::Type, 0, k};
        test({text("unpack")}, {{K::Int}, t, bytes}, local, &arg, 1);
    }
    const TemplateArg map_args[] = {{A::Type, 0, {K::Named, {}, mode}}, {A::Type, 0, {K::Int}}};
    const Type tr{K::TemplateParam, {L::Const, L::LRef}};
    test({text("map")}, {t, t, tp, tp, tr, tr, mode_ptr}, Linkage::External, map_args, 2, tp);
    test({text("many")}, {{K::Int, {L::Pointer}}, {K::Short, {L::Pointer}},
        {K::Char, {L::Pointer}}, {K::Long, {L::Pointer}}, {K::Bool, {L::Pointer}},
        {K::UInt, {L::Pointer}}, {K::Float, {L::Pointer}}, {K::Double, {L::Pointer}},
        {K::ULong, {L::Pointer}}, bytes, {K::Named, {L::Pointer}, format.name},
        {K::Named, {L::Pointer}, layout}, table_ptr, table_ptr, {K::Named, {L::Pointer}, layout}});
    negative_tests();
    substitution_limit();
    return 0;
}
#endif
