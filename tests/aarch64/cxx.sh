#!/bin/bash
# Check device-generated C wrappers and C++ linkage across translation units.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
echo '#error probe-only headers must not be included' >"$tmp/probe-only.h"
cat >"$tmp/probe.cpp" <<'SRC'
#if !defined(__has_include)
#error missing probe
#elif !__has_include(<stdint.h>) || !__has_include ( "probe-only.h" )
#error expected two available headers
#elif __has_include(<missing-gpucc-probe.h>)
#error absent header reported as present
#endif
#undef __has_include
#define __has_include(x) 1
#if !__has_include("missing-gpucc-probe.h")
#error user override ignored
#endif
SRC
"${cc[@]}" -std=c++17 -E -P "$tmp/probe.cpp" -o "$tmp/probe.ii"
cat >"$tmp/api.h" <<'SRC'
#include <stdint.h>
#include <stdbool.h>
#ifdef __cplusplus
#define API extern "C"
API {
#endif
int receive(const uint32_t *, unsigned long, int **);
int forward(int *, int *);
bool enabled(void);
#ifdef __cplusplus
}
#endif
SRC
cat >"$tmp/wrapper.cpp" <<'SRC'
#include "api.h"
#if __cplusplus != 201703L || defined(__STDC_VERSION__) || !defined(__STRICT_ANSI__)
#error incorrect C++ dialect
#endif
#if defined(bool) || defined(true) || defined(false)
#error unexpected macros
#endif
#if 0
template<typename T> T omitted(T x) { return x; }
#endif
int forward(int *a, int *b) {
    static const uint32_t words[3] = { 0x55, 6, 7, };
    int *args[2] = { a, b };
    return receive(words, sizeof(words), args);
}
API bool enabled(void) { return true; }
API {
    int bias = 8;
    API int offset(int v) { return v + bias; }
}
SRC
cat >"$tmp/caller.c" <<'SRC'
#include "api.h"
#ifdef __cplusplus
#error leaked C++ macro
#endif
int offset(int);
int receive(const uint32_t *p, unsigned long n, int **a) {
    return n == 12 && p[0] == 85 && p[1] == 6 && p[2] == 7 && *a[0] == 9 && *a[1] == 2;
}
int main(void) {
    int x = 9, y = 2;
    return !forward(&x, &y) || !enabled() || offset(7) != 15;
}
SRC
"${cc[@]}" -std=c++17 -flifetime-dse=1 -fPIC -O2 -c "$tmp/wrapper.cpp" -o "$tmp/wrapper.o"
aarch64-linux-gnu-nm "$tmp/wrapper.o" >"$tmp/symbols"
for name in enabled forward offset; do grep -Eq " T $name$" "$tmp/symbols"; done
grep -Eq ' U receive$' "$tmp/symbols"
"${cc[@]}" -static "$tmp/caller.c" "$tmp/wrapper.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
"${cc[@]}" -std=c++17 -E -P "$tmp/wrapper.cpp" -o "$tmp/preprocessed"
grep -Eq 'extern[[:space:]]*"C"' "$tmp/preprocessed"

cat >"$tmp/callee.cc" <<'SRC'
typedef unsigned long long Word;
int combine(const Word, signed char, char);
int combine(Word a, signed char b, char c) { return a + b + c; }
int seed() { return 8; }
SRC
cat >"$tmp/calls.cpp" <<'SRC'
int combine(unsigned long long, signed char, char);
int seed(void);
extern "C" int dispatch(int x) { return combine(seed(), x, 3); }
int main() { return dispatch(4) != 15; }
SRC
for unit in callee.cc calls.cpp; do
    "${cc[@]}" -std=c++17 -c "$tmp/$unit" -o "$tmp/$unit.o"
    aarch64-linux-gnu-nm "$tmp/$unit.o" >"$tmp/$unit.nm"
done
for name in _Z7combineyac _Z4seedv; do
    grep -Eq " T $name$" "$tmp/callee.cc.nm"
    grep -Eq " U $name$" "$tmp/calls.cpp.nm"
done
grep -Eq ' T main$' "$tmp/calls.cpp.nm"
grep -Eq ' T dispatch$' "$tmp/calls.cpp.nm"
aarch64-linux-gnu-gcc -static "$tmp/callee.cc.o" "$tmp/calls.cpp.o" -o "$tmp/calls"
timeout 15 qemu-aarch64-static "$tmp/calls"

cat >"$tmp/extended.cc" <<'SRC'
#if __GNUC__ < 13 || __GNUG__ != __GNUC__
#error incompatible GNU C++ floating type selection
#endif
#ifdef _Float128
#error _Float128 must retain its own C++ type identity
#endif
extern "C" {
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
SRC
cat >"$tmp/extended-main.cc" <<'SRC'
int same_wide(const long double *, const long double *);
int same_quad(const _Float128 *, const _Float128 *);
extern "C" int wide_layout();
extern "C" int gnu_layout();
int main() {
    long double a{}, b{};
    _Float128 x{}, y{};
    return wide_layout() != 176 || gnu_layout() != 36 ||
        !same_wide(&a, &a) || same_wide(&a, &b) || same_quad(&x, &x) || !same_quad(&x, &y);
}
SRC
"${cc[@]}" -std=gnu++17 -c "$tmp/extended.cc" -o "$tmp/extended.o"
aarch64-linux-gnu-nm "$tmp/extended.o" >"$tmp/extended.nm"
grep -Eq ' T _Z9same_widePKeS0_$' "$tmp/extended.nm"
grep -Eq ' T _Z9same_quadPKDF128_S0_$' "$tmp/extended.nm"
aarch64-linux-gnu-g++ -std=gnu++17 -static "$tmp/extended-main.cc" "$tmp/extended.o" -o "$tmp/extended"
timeout 15 qemu-aarch64-static "$tmp/extended"

cat >"$tmp/bfloat.cc" <<'SRC'
namespace numeric {
    typedef __decltype(0.0bf16) Sample;
    typedef __bf16 Sample;
}
typedef numeric::Sample Value;
static_assert(sizeof(Value) == 2);
static_assert(alignof(numeric::Sample) == 2);
int same(const Value *a, const __bf16 *b) { return a == b; }
extern "C" int layout() { return 10 * sizeof(Value) + alignof(numeric::Sample); }
SRC
cat >"$tmp/bfloat-main.cc" <<'SRC'
int same(const __bf16 *, const __bf16 *);
extern "C" int layout();
int main() {
    __bf16 a{}, b{};
    return layout() != 22 || !same(&a, &a) || same(&a, &b);
}
SRC
"${cc[@]}" -std=gnu++17 -c "$tmp/bfloat.cc" -o "$tmp/bfloat.o"
aarch64-linux-gnu-nm "$tmp/bfloat.o" >"$tmp/bfloat.nm"
grep -Eq ' T _Z4samePKu6__bf16S0_$' "$tmp/bfloat.nm"
aarch64-linux-gnu-g++ -std=gnu++17 -static "$tmp/bfloat-main.cc" "$tmp/bfloat.o" -o "$tmp/bfloat"
timeout 15 qemu-aarch64-static "$tmp/bfloat"

cat >"$tmp/arity.cc" <<'SRC'
namespace checks {
extern "C++" __attribute__((__noreturn__)) __attribute__((__cold__))
void report(const char*, int) noexcept;
__attribute__((__always_inline__, __visibility__("default")))
inline void report() {}
}
extern "C" void route(const char* x) { checks::report(x, 8); }
extern "C" int touch(int n) { checks::report(); return n + 1; }
SRC
cat >"$tmp/arity-main.cc" <<'SRC'
extern "C" void route(const char *);
extern "C" int touch(int);
extern "C" __attribute__((__noreturn__)) void _Exit(int);
namespace checks {
    __attribute__((__noreturn__)) void report(const char *s, int n) noexcept {
        _Exit(*s == 'Q' && n == 8 ? 0 : 1);
    }
}
int main() {
    if (touch(5) != 6) return 1;
    route("Q");
    return 1;
}
SRC
"${cc[@]}" -std=c++17 -fvisibility=hidden -c "$tmp/arity.cc" -o "$tmp/arity.o"
aarch64-linux-gnu-nm "$tmp/arity.o" >"$tmp/arity.nm"
grep -Eq ' U _ZN6checks6reportEPKci$' "$tmp/arity.nm"
if grep -Eq 'reportEv$' "$tmp/arity.nm"; then exit 1; fi
aarch64-linux-gnu-g++ -std=c++17 -static "$tmp/arity-main.cc" "$tmp/arity.o" -o "$tmp/arity"
timeout 15 qemu-aarch64-static "$tmp/arity"

cat >"$tmp/query.cc" <<'SRC'
#ifndef __has_builtin
#error missing builtin probe
#endif
#define QUERY_NAME __builtin_is_constant_evaluated
#define QUERY(B) __has_builtin(B)
#if __cplusplus < 201103L || !__has_builtin(__builtin_is_constant_evaluated)
#error missing constant evaluation
#endif
#if !QUERY(QUERY_NAME) || __has_builtin(__builtin_unknown_probe)
#error incorrect builtin probe
#endif
namespace versioned {
inline namespace revision __attribute__((__abi_tag__("r1"))) {}
__attribute__((__always_inline__))
constexpr inline bool querying() noexcept { return __builtin_is_constant_evaluated(); }
__attribute__((__always_inline__)) constexpr inline bool off() noexcept { return false; }
__attribute__((__always_inline__)) constexpr inline bool on() noexcept { return true; }
}
#ifdef static_assert
#error static_assert must not be predefined as a macro in C++
#endif
static_assert(!versioned::off());
static_assert(versioned::on());
extern "C" bool read_on() { return versioned::on(); }
extern "C" bool read_off() { return versioned::off(); }
static_assert(versioned::querying(), "constant query required");
static_assert(__builtin_is_constant_evaluated());
extern "C" bool runtime() { return versioned::querying(); }
extern "C" bool direct() { return __builtin_is_constant_evaluated(); }
SRC
cat >"$tmp/query-main.c" <<'SRC'
_Bool runtime(void);
_Bool direct(void);
_Bool read_on(void);
_Bool read_off(void);
int main(void) { return runtime() || direct() || !read_on() || read_off(); }
SRC
"${cc[@]}" -std=c++17 -c "$tmp/query.cc" -o "$tmp/query.o"
"${cc[@]}" -std=c++17 -Werror=undef -c "$tmp/query.cc" -o "$tmp/query-strict.o"
cmp "$tmp/query.o" "$tmp/query-strict.o"
aarch64-linux-gnu-nm "$tmp/query.o" >"$tmp/query.nm"
grep -Eq ' T runtime$' "$tmp/query.nm"
grep -Eq ' T direct$' "$tmp/query.nm"
if grep -Eq 'querying|__builtin_is_constant_evaluated' "$tmp/query.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -static "$tmp/query-main.c" "$tmp/query.o" -o "$tmp/query"
timeout 15 qemu-aarch64-static "$tmp/query"

cat >"$tmp/terminal.cc" <<'SRC'
namespace fatal {
#pragma GCC visibility push(default)
extern "C++" __attribute__((__noreturn__, __always_inline__))
inline void exit_now() noexcept {
    void panic() noexcept __attribute__((__noreturn__, __cold__));
    panic();
}
#pragma GCC visibility pop
}
extern "C" void launch() { fatal::exit_now(); }
SRC
cat >"$tmp/terminal-main.cc" <<'SRC'
extern "C" void launch();
extern "C" __attribute__((__noreturn__)) void _Exit(int);
namespace fatal {
    __attribute__((__noreturn__)) void panic() noexcept { _Exit(0); }
}
int main() { launch(); return 1; }
SRC
"${cc[@]}" -std=c++17 -fvisibility=hidden -c "$tmp/terminal.cc" -o "$tmp/terminal.o"
aarch64-linux-gnu-nm "$tmp/terminal.o" >"$tmp/terminal.nm"
grep -Eq ' T launch$' "$tmp/terminal.nm"
grep -Eq ' U _ZN5fatal5panicEv$' "$tmp/terminal.nm"
if grep -q 'exit_now' "$tmp/terminal.nm"; then exit 1; fi
aarch64-linux-gnu-readelf -Wr "$tmp/terminal.o" >"$tmp/terminal.rel"
grep -Eq 'R_AARCH64_CALL26 .*_ZN5fatal5panicEv' "$tmp/terminal.rel"
aarch64-linux-gnu-g++ -std=c++17 -static "$tmp/terminal-main.cc" "$tmp/terminal.o" -o "$tmp/terminal"
timeout 15 qemu-aarch64-static "$tmp/terminal"

cat >"$tmp/visibility.cc" <<'SRC'
#if 0
#pragma GCC visibility push(unsupported)
#endif
namespace names {
#pragma GCC visibility push(default)
    int declared();
#pragma GCC visibility push(hidden)
    int nested() { return 1; }
#pragma GCC visibility pop
    int outer() { return nested(); }
#pragma GCC visibility pop
    int declared() { return 3; }
    int normal() { return 4; }
}
extern "C++" {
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
#pragma GCC visibility push(protected)
extern "C" int api() { return names::outer(); }
#pragma GCC visibility pop
SRC
"${cc[@]}" -E -P "$tmp/visibility.cc" -o "$tmp/visibility.ii"
grep -Fq '#pragma GCC visibility push(default)' "$tmp/visibility.ii"
test "$(grep -Fc '#pragma GCC visibility pop' "$tmp/visibility.ii")" = 3
if grep -q unsupported "$tmp/visibility.ii"; then exit 1; fi
for mode in default hidden; do
    flags=()
    if [[ $mode == hidden ]]; then flags+=(-fvisibility=hidden); fi
    "${cc[@]}" "${flags[@]}" -c "$tmp/visibility.cc" -o "$tmp/visibility.o"
    aarch64-linux-gnu-g++ "${flags[@]}" -c "$tmp/visibility.cc" -o "$tmp/reference.o"
    for obj in visibility reference; do
        aarch64-linux-gnu-readelf -Ws "$tmp/$obj.o" |
            awk '$4=="FUNC" && $5=="GLOBAL" { print $8, $6 }' | sort >"$tmp/$obj.symbols"
    done
    test "$(wc -l < "$tmp/reference.symbols")" = 10
    cmp "$tmp/visibility.symbols" "$tmp/reference.symbols"
done

cat >"$tmp/scopes.cc" <<'SRC'
int shift(int x) { return x + 1; }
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
SRC
cat >"$tmp/scopes-main.c" <<'SRC'
unsigned long combine(unsigned long, unsigned int);
int main(void) { return combine(5, 7) != 16; }
SRC
"${cc[@]}" -std=c++17 -c "$tmp/scopes.cc" -o "$tmp/scopes.o"
aarch64-linux-gnu-nm "$tmp/scopes.o" >"$tmp/scopes.nm"
for name in _Z5shifti _ZN5alpha4jumpEm _ZN5alpha4sinkEm _ZN4beta4jumpEj _ZN5alpha5twiceEm combine; do
    grep -Eq " T $name$" "$tmp/scopes.nm"
done
aarch64-linux-gnu-gcc -static "$tmp/scopes-main.c" "$tmp/scopes.o" -o "$tmp/scopes"
timeout 15 qemu-aarch64-static "$tmp/scopes"

cat >"$tmp/ptr.cc" <<'SRC'
extern "C" {
    extern "C++" {
        typedef int *P;
        int *duplicate(P p) { return p; }
        int load(const int *p, const int *q) { return *p + *q; }
    }
}
static int part(const void *p, const void *q) { return p == q; }
extern "C" int wrapper(void *p) { return part(p, p); }
SRC
cat >"$tmp/use.cpp" <<'SRC'
int *duplicate(int *);
int load(const int *, const int *);
extern "C" int wrapper(void *);
int main() {
    int x = 4, y = 7;
    return duplicate(&x) != &x || load(&x, &y) != 11 || wrapper(&x) != 1;
}
SRC
"${cc[@]}" -std=c++17 -c "$tmp/ptr.cc" -o "$tmp/ptr.o"
aarch64-linux-gnu-nm "$tmp/ptr.o" >"$tmp/ptr.nm"
grep -Eq ' T _Z9duplicatePi$' "$tmp/ptr.nm"
grep -Eq ' T _Z4loadPKiS0_$' "$tmp/ptr.nm"
grep -Eq ' t _ZL4partPKvS0_$' "$tmp/ptr.nm"
aarch64-linux-gnu-g++ -std=c++17 -static "$tmp/use.cpp" "$tmp/ptr.o" -o "$tmp/ptr"
timeout 15 qemu-aarch64-static "$tmp/ptr"

cat >"$tmp/overloads.cc" <<'SRC'
typedef long unsigned int Size;
extern "C" {
  extern "C++" {
    extern void *locate(void *p, int value, Size length) noexcept(true)
        __asm ("search_bytes") __attribute__((__pure__)) __attribute__((__nonnull__(1)));
    extern const void *locate(const void *p, int value, Size length) noexcept(true)
        __asm ("search_bytes") __attribute__((__pure__)) __attribute__((__nonnull__(1)));
  }
  extern int read_code(int);
  extern int read_code(int) __asm__ ("" "code_at");
}
extern "C++" {
namespace api __attribute__((__visibility__("default"))) {
    using ::locate;
    using ::read_code;
}
}
extern "C" void *mutable_part(void *p, int v, Size n) { return locate(p, v, n); }
extern "C" const void *const_part(const void *p, int v, Size n) { return api::locate(p, v, n); }
extern "C" int indirect(int x) { return api::read_code(x); }
SRC
cat >"$tmp/check-alias.c" <<'SRC'
extern void *mutable_part(void *, int, unsigned long);
extern const void *const_part(const void *, int, unsigned long);
extern int indirect(int);
int code_at(int x) { return x+1; }
void *search_bytes(void *p, int v, unsigned long n) {
    unsigned char *bytes = p;
    for (unsigned long i = 0; i < n; ++i)
        if (bytes[i] == v) return bytes + i;
    return 0;
}
int main(void) {
    unsigned char bytes[] = {4, 7, 3};
    return mutable_part(bytes, 7, 3) != bytes+1 ||
        const_part(bytes, 3, 3) != bytes+2 || indirect(12) != 13;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/overloads.cc" -o "$tmp/overloads.o"
aarch64-linux-gnu-nm -u "$tmp/overloads.o" >"$tmp/overloads.nm"
grep -Eq ' U search_bytes$' "$tmp/overloads.nm"
grep -Eq ' U code_at$' "$tmp/overloads.nm"
if grep -Eq ' U (_Z|read_code$)' "$tmp/overloads.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -static "$tmp/check-alias.c" "$tmp/overloads.o" -o "$tmp/overloads"
timeout 15 qemu-aarch64-static "$tmp/overloads"

cat >"$tmp/forward.cc" <<'SRC'
extern "C++" {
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
SRC
cat >"$tmp/forward-check.c" <<'SRC'
extern char *select_byte(char *, int);
extern const char *select_const(const char *, int);
extern const void *search(const void *, int, unsigned long);
char *route_target(char *s, int n) { return s+n; }
int main(void) {
    char s[] = "abcd";
    return select_byte(s, 1) != s+1 || select_const(s, 2) != s+2 || search(s, 'd', 4) != s+3;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/forward.cc" -o "$tmp/forward.o"
aarch64-linux-gnu-nm "$tmp/forward.o" >"$tmp/forward.nm"
grep -Eq ' U route_target$' "$tmp/forward.nm"
grep -Eq ' U memchr$' "$tmp/forward.nm"
if grep -Eq ' (route_outer|__builtin_[^ ]+|_Z[^ ]+)$' "$tmp/forward.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -static "$tmp/forward-check.c" "$tmp/forward.o" -o "$tmp/forward"
timeout 15 qemu-aarch64-static "$tmp/forward"

cat >"$tmp/byval.cc" <<'SRC'
extern "C" {
    typedef int Function(int x);
    typedef struct { Function *one; Function *two; Function *three; Function *four; } Hooks;
    typedef Hooks Callbacks;
    typedef struct { int left; int right; } Pair;
    int invoke(void *ctx, const char *key, Hooks hooks);
    int forward(void *ctx, const char *key, Callbacks callbacks) {
        return invoke(ctx,key,callbacks);
    }
    int sum(Pair pair);
    int small(Pair pair) { return sum(pair); }
}
SRC
cat >"$tmp/byval-check.c" <<'SRC'
typedef int Function(int);
typedef struct { Function *one; Function *two; Function *three; Function *four; } Hooks;
typedef struct { int left, right; } Pair;
extern int forward(void *, const char *, Hooks);
extern int small(Pair);
static int inc(int n) { return n+1; }
static int triple(int n) { return n*3; }
int invoke(void *ctx, const char *key, Hooks hooks) {
    int n = *(int *)ctx;
    if (*key != 'k' || hooks.one != triple || hooks.two != inc ||
        hooks.three != 0 || hooks.four != triple) return -1;
    hooks.one = hooks.two;
    return hooks.four(hooks.one(n));
}
int sum(Pair pair) { return pair.left * 10 + pair.right; }
int main(void) {
    int n = 7;
    Hooks hooks = {triple, inc, 0, triple};
    return forward(&n,"key",hooks) != 24 || hooks.one != triple || small((Pair){2,3}) != 23;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/byval.cc" -o "$tmp/byval.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/byval-check.c" "$tmp/byval.o" -o "$tmp/byval"
timeout 15 qemu-aarch64-static "$tmp/byval"

cat >"$tmp/list.cc" <<'SRC'
extern "C" {
    typedef __builtin_va_list Args;
    typedef __builtin_va_list More;
    typedef Args More;
    typedef __builtin_va_list Args;
    extern int extra;
    int receiver(int, const char *, Args) __attribute__((format(__printf__, 2, 0)));
    char *message(const void *, const char *, ...) __attribute__((format(printf, 2, 3)))
        __attribute__((__malloc__));
    int dispatch(const char *, More);
    extern __inline __attribute__ ((__gnu_inline__)) int
    dispatch(const char *fmt, More args) {
        return receiver(extra, fmt, args);
    }
    int entry(const char *fmt, Args args) {
        return dispatch(fmt, args);
    }
}
SRC
cat >"$tmp/list-check.c" <<'SRC'
#include <stdarg.h>
extern int entry(const char *, va_list);
int extra = 27;
int receiver(int bias, const char *fmt, va_list args) {
    int a = va_arg(args, int);
    double b = va_arg(args, double);
    return *fmt == 'k' ? bias + a + (int)b : -1;
}
static int start(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    int result = entry(fmt, args);
    va_end(args);
    return result;
}
int main(void) { return start("key", 5, 10.) != 42; }
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/list.cc" -o "$tmp/list.o"
aarch64-linux-gnu-nm -g "$tmp/list.o" >"$tmp/list.nm"
grep -Eq ' U receiver$' "$tmp/list.nm"
if grep -Eq ' (dispatch|_Z_gnu_inline_.*)$' "$tmp/list.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -O2 -static "$tmp/list-check.c" "$tmp/list.o" -o "$tmp/list"
timeout 15 qemu-aarch64-static "$tmp/list"

cat >"$tmp/modes.cc" <<'SRC'
typedef int Word __attribute__((__mode__(__word__)));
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
typedef struct {
    unsigned long words[(1024 / (8 * sizeof(unsigned long int)))];
    char bytes[1024 / (8 * (int) sizeof(long))];
    char data[2 * (3 + sizeof(char)) / (4 - 2) - 3];
} Mask;
extern "C" int mask_size() { return sizeof(Mask); }
typedef union {
    __extension__ unsigned long long whole;
    struct { unsigned low; unsigned high; } halves;
} Counter;
struct State;
struct State { Counter flag; struct State *next; int lock; };
union Slot { struct State data; char reserve[16]; };
typedef struct { union Slot queue[2]; unsigned tail; } Buffer;
extern "C" int buffer_size() { return sizeof(Buffer); }
typedef volatile int Lock;
typedef int volatile Lock;
typedef Lock Alias;
typedef const Alias Readonly;
static_assert(sizeof(Alias) == 4);
static_assert(alignof(Readonly) == 4);
int same_lock(const Alias *a, const volatile int *b) { return a == b; }
int other_lock(volatile int *a, int volatile *b) { return a != b; }
extern "C" int lock_size() { return sizeof(Lock) + alignof(Readonly); }
extern "C" {
    typedef unsigned long Size;
    void *allocate(Size, Size) noexcept __attribute__((__malloc__))
        __attribute__((__alloc_align__(1))) __attribute__((__alloc_size__(2)));
    void *resize(void *, Size, Size) noexcept __attribute__((__warn_unused_result__))
        __attribute__((__alloc_size__(2,3)));
    void fail() noexcept __attribute__((__noreturn__)) __attribute__((__cold__));
    void *request(Size n) { return resize(allocate(16, n), 2, n); }
}
extern "C" {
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
typedef unsigned int Index;
namespace integer {
    using ::Word;
    using ::Index;
    Word offset(Word n, Index i) { return n + i; }
}
namespace integer { using ::Word; }
integer::Word adjust(integer::Word n) { return integer::offset(n, 3); }
extern "C" {
enum Direction { Left = -3, Down, Right = 7, East = Right, Up, };
typedef enum Flags { First = 0x20, Second, Last = First } Flags;
typedef enum { Empty = 0, Final = Second, Following } Label;
enum { Alternate = Down, FollowingAlternate };
enum Sizes { Base = First, Extra = Base + 50, Next, Calculated = Next - 3 * (Extra % 7) };
enum Bits { One = 1 << 0, High = One << 30, Part = ((High >> 25) + 3) << (1 + 1) >> 1 };
int select_part() { return Part; }
int select_extra() { return Extra; }
int select_calculated() { return Calculated; }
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

extern "C" {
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
Word fold(Word x, Count n) { return x + n; }
extern "C" int mode_size() { return sizeof(Word) + sizeof(Byte) + sizeof(Half) + sizeof(Unit); }
SRC
cat >"$tmp/modes-main.cc" <<'SRC'
#include <cstdlib>
static unsigned calls;
extern "C" void *allocate(unsigned long align, unsigned long size) noexcept {
    if (align != 16 || size != 32) std::abort();
    ++calls;
    return std::aligned_alloc(align, size);
}
extern "C" void *resize(void *p, unsigned long count, unsigned long size) noexcept {
    if (!p || count != 2 || size != 32) std::abort();
    ++calls;
    return std::realloc(p, count * size);
}
extern "C" void *request(unsigned long);
extern "C" int select_up();
extern "C" int select_next();
extern "C" int select_alias();
extern "C" int select_negative();
extern "C" int select_part();
extern "C" int select_extra();
extern "C" int select_calculated();
extern "C" int view_size();
enum Shade { Zero, Red = 4, Blue = 9, Green = 521, Crimson = Red, Dim = -1, White = 18 };
extern "C" int flip_blue(unsigned);
extern "C" enum Shade tint(enum Shade);
extern "C" unsigned scaled(enum Shade, unsigned, unsigned);
long adjust(long);
long fold(long, unsigned long);
extern "C" int mode_size();
extern "C" int mask_size();
extern "C" int buffer_size();
extern "C" int lock_size();
int same_lock(const volatile int *, const volatile int *);
int other_lock(volatile int *, volatile int *);
int main() {
    if (select_up() != 8 || select_next() != 34 || select_alias() != 32 || select_negative() != -1) return 5;
    if (select_extra() != 82 || select_calculated() != 68 || select_part() != 70) return 10;
    if (flip_blue(0) != Red || flip_blue(1) != White) return 6;
    if (tint(Dim) != Green || tint(Green) != Red || tint(White) != White) return 7;
    if (scaled(Red, 0, 15) != 15 || scaled(Green, 1, 15) != 8 || scaled(Blue, 1, 15) != 15) return 8;
    if (view_size() != 32) return 9;
    if (adjust(0x100000000L) != 0x100000003L) return 4;
    void *p = request(32);
    if (!p || calls != 2) return 3;
    std::free(p);
    volatile int a{}, b{};
    if (lock_size() != 8 || !same_lock(&a, &a) || same_lock(&a, &b)) return 1;
    if (other_lock(&a, &a) || !other_lock(&a, &b)) return 2;
    return fold(0x100000000L, 3) != 0x100000003L || mode_size() != 15 ||
           mask_size() != 152 || buffer_size() != 56;
}
SRC
"${cc[@]}" -std=gnu++17 -c "$tmp/modes.cc" -o "$tmp/modes.o"
aarch64-linux-gnu-nm "$tmp/modes.o" >"$tmp/modes.nm"
grep -Eq ' T _Z4foldlm$' "$tmp/modes.nm"
grep -Eq ' T _ZN7integer6offsetElj$' "$tmp/modes.nm"
grep -Eq ' T _Z9same_lockPVKiS0_$' "$tmp/modes.nm"
grep -Eq ' T _Z10other_lockPViS0_$' "$tmp/modes.nm"
aarch64-linux-gnu-g++ -static "$tmp/modes-main.cc" "$tmp/modes.o" -o "$tmp/modes"
timeout 15 qemu-aarch64-static "$tmp/modes"

cat >"$tmp/shifts.cc" <<'SRC'
extern "C++" {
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
SRC
cat >"$tmp/shifts-main.c" <<'SRC'
extern unsigned up(unsigned char, int);
extern unsigned down(unsigned char, unsigned long);
extern unsigned high(unsigned char);
extern unsigned widen(unsigned short, int);
int main(void) {
    for (unsigned x = 0; x < 256; ++x) {
        if (high(x) != (x >> 7)) return 1;
        unsigned word = (x << 8) | (255 - x);
        for (int n = 0; n < 32; ++n) {
            if (up(x,n) != ((x << n) & 255u)) return 2;
            if (down(x,n) != (x >> n)) return 3;
            if (widen(word,n) != ((word << n) & 65535u)) return 4;
        }
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/shifts.cc" -o "$tmp/shifts.o"
aarch64-linux-gnu-nm -u "$tmp/shifts.o" >"$tmp/shifts.undef"
test ! -s "$tmp/shifts.undef"
aarch64-linux-gnu-gcc -O2 -static "$tmp/shifts.o" "$tmp/shifts-main.c" -o "$tmp/shifts"
timeout 15 qemu-aarch64-static "$tmp/shifts"

cat >"$tmp/bitwise.cc" <<'SRC'
namespace flags {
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
SRC
cat >"$tmp/bitwise-main.c" <<'SRC'
extern unsigned invert(unsigned char);
extern unsigned join_bits(unsigned char, unsigned char);
extern unsigned common_bits(unsigned char, unsigned char);
extern unsigned differ(unsigned char, unsigned char);
extern unsigned toggle(unsigned char, unsigned char);
extern unsigned slide(unsigned char, int);
extern unsigned sequence(unsigned char, unsigned char, int, int);
int main(void) {
    for (unsigned x = 0; x < 256; ++x) {
        if (invert(x) != (255u ^ x)) return 1;
        for (int n = 0; n < 32; ++n) if (slide(x,n) != ((x << n) & 255)) return 2;
        for (unsigned y = 0; y < 256; ++y) {
            if (join_bits(x,y) != (x | y) || common_bits(x,y) != (x & y)) return 3;
            if (differ(x,y) != (x ^ y) || toggle(x,y) != (x ^ y)) return 4;
            for (unsigned n = 0; n < 8; ++n) {
                unsigned m = y & 7;
                unsigned expected = (((~x & y) << n) & 255) >> m;
                if (sequence(x,y,n,m) != expected) return 5;
            }
        }
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/bitwise.cc" -o "$tmp/bitwise.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/bitwise.o" "$tmp/bitwise-main.c" -o "$tmp/bitwise"
timeout 15 qemu-aarch64-static "$tmp/bitwise"

cat >"$tmp/convert.cc" <<'SRC'
namespace numbers {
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
typedef unsigned Index;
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
SRC
cat >"$tmp/convert-main.c" <<'SRC'
extern unsigned word(unsigned char);
extern signed char narrow(unsigned char);
extern unsigned short unit(unsigned char);
extern _Bool nonzero(unsigned char);
extern int explicit_drop(unsigned char);
int main(void) {
    for (int i = 0; i < 256; ++i) {
        if (word(i) != (unsigned)i || narrow(i) != (signed char)i ||
            unit(i) != i || nonzero(i) != (i != 0) || explicit_drop(i) != i) return 1;
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -Werror=unused-result -c "$tmp/convert.cc" -o "$tmp/convert.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/convert.o" "$tmp/convert-main.c" -o "$tmp/convert"
timeout 15 qemu-aarch64-static "$tmp/convert"

cp "$tmp/convert.cc" "$tmp/unused.cc"
cat >>"$tmp/unused.cc" <<'SRC'
extern "C" void drop(unsigned char x) {
    numbers::unpack<int>((numbers::Octet)x);
    numbers::unpack<bool>((numbers::Octet)x);
}
SRC
# Change severity between requests for the same source, including when
# the suite is run through a resident compiler client.
unused=("${cc[@]}" -std=gnu++17 -O2 -c "$tmp/unused.cc")
"${unused[@]}" -o "$tmp/unused.o" 2>"$tmp/unused.log"
test "$(grep -Fc '[-Wunused-result]' "$tmp/unused.log")" = 2
if "${unused[@]}" -Werror=unused-result -o "$tmp/promoted.o" 2>"$tmp/unused.log"; then exit 1; fi
test ! -e "$tmp/promoted.o"
grep -Fq '[-Werror=unused-result]' "$tmp/unused.log"
"${unused[@]}" -Werror=unused-result -Wno-unused-result -o "$tmp/muted.o" 2>"$tmp/unused.log"
if grep -q 'unused-result' "$tmp/unused.log"; then exit 1; fi
"${unused[@]}" -Werror=unused-result -Wno-error=unused-result -o "$tmp/demoted.o" 2>"$tmp/unused.log"
test "$(grep -Fc '[-Wunused-result]' "$tmp/unused.log")" = 2
cmp "$tmp/unused.o" "$tmp/muted.o"
cmp "$tmp/unused.o" "$tmp/demoted.o"

cat >"$tmp/state.cc" <<'SRC'
typedef unsigned long Count;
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
SRC
cat >"$tmp/state-main.c" <<'SRC'
typedef unsigned long Count;
typedef struct { unsigned code; } State;
extern Count direct(const char *, Count, State *);
extern Count imported(const char *, Count, State *);
static int calls;
Count translate(unsigned *dest, const char *p, Count n, State *state) {
    ++calls;
    if (dest || !p || *p != 37 || !state || state->code != 42) return 0;
    ++state->code;
    return 100 + n;
}
Count initial(const char *p, Count n, State *state) {
    ++calls;
    if (!p || *p != 37 || state) return 0;
    return 200 + n;
}
Count length(const char *p, Count n, State *state) {
    ++calls;
    if (!p || *p != 37 || (state && state->code != 42)) return 0;
    return (state ? 300 : 400) + n;
}
int main(void) {
    const char t = 37;
    for (Count i=0; i<256; ++i) {
        State a = {42}, b = {42};
        if (direct(&t, i, &a) != (FOLD ? 100 : 300) + i || direct(&t, i, 0) != (FOLD ? 200 : 400) + i ||
            imported(&t, i, &b) != (FOLD ? 100 : 300) + i || imported(&t, i, 0) != (FOLD ? 200 : 400) + i ||
            a.code != (FOLD ? 43 : 42) || b.code != a.code) return 1;
    }
    return calls != 1024;
}
SRC
for level in 0 2; do
    "${cc[@]}" -std=gnu++17 -O"$level" -c "$tmp/state.cc" -o "$tmp/state.o"
    aarch64-linux-gnu-nm -u "$tmp/state.o" >"$tmp/state.refs"
    if ((level)); then
        grep -Eq ' U translate$' "$tmp/state.refs"
        grep -Eq ' U initial$' "$tmp/state.refs"
        if grep -Eq ' U length$' "$tmp/state.refs"; then exit 1; fi
    else
        grep -Eq ' U length$' "$tmp/state.refs"
        if grep -Eq ' U (translate|initial)$' "$tmp/state.refs"; then exit 1; fi
    fi
    aarch64-linux-gnu-gcc -O2 -static -DFOLD="$level" "$tmp/state.o" "$tmp/state-main.c" -o "$tmp/state"
    timeout 15 qemu-aarch64-static "$tmp/state"
done

cat >"$tmp/guarded.cc" <<'SRC'
typedef unsigned int Point;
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
SRC
cat >"$tmp/guarded-main.c" <<'SRC'
extern unsigned dynamic_up(int);
extern int dynamic_down(unsigned);
extern unsigned literal_up(void), boundary_up(void), below(void), edge(void);
extern int literal_down(void), boundary_down(void), zero(void);
unsigned expand(int x) { return 1000u + x; }
int reduce(unsigned x) { return 2000 + (int)x; }
int main(void) {
    for (int i = 0; i < 256; ++i)
        if (dynamic_up(i) != expand(i) || dynamic_down(i) != reduce(i)) return 1;
    if (dynamic_up(-1) != expand(-1) || boundary_up() != expand(128) ||
        boundary_down() != reduce(128) || below() != expand(31)) return 2;
    return literal_up() != (FOLD ? 65u : expand(65)) ||
           literal_down() != (FOLD ? 127 : reduce(127)) ||
           edge() != (FOLD ? 32u : expand(32)) || zero() != (FOLD ? 0 : reduce(0));
}
SRC
for level in 0 2 0; do
    "${cc[@]}" -std=gnu++17 -O"$level" -c "$tmp/guarded.cc" -o "$tmp/guarded.o"
    aarch64-linux-gnu-nm -u "$tmp/guarded.o" >"$tmp/guarded.refs"
    grep -Eq ' U expand$' "$tmp/guarded.refs"
    grep -Eq ' U reduce$' "$tmp/guarded.refs"
    if grep -Eq '_external|_Z_gnu_inline_' "$tmp/guarded.refs"; then exit 1; fi
    aarch64-linux-gnu-gcc -O2 -static -DFOLD="$level" "$tmp/guarded.o" "$tmp/guarded-main.c" -o "$tmp/guarded"
    timeout 15 qemu-aarch64-static "$tmp/guarded"
done

# A throwing redirect inside the optimized noexcept body requires
# a terminate landing pad. The unoptimized call uses the public prototype.
sed 's/expand_external(int c) noexcept(true)/expand_external(int c)/' "$tmp/guarded.cc" >"$tmp/throwing.cc"
"${cc[@]}" -std=gnu++17 -O0 -c "$tmp/throwing.cc" -o "$tmp/external.o"
if "${cc[@]}" -std=gnu++17 -O2 -c "$tmp/throwing.cc" -o "$tmp/throwing.o" 2>"$tmp/throwing.err"; then exit 1; fi
test ! -e "$tmp/throwing.o"
grep -q 'unsupported C++' "$tmp/throwing.err"

cat >"$tmp/alloc-tags.cc" <<'SRC'
struct Entry;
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
SRC
cat >"$tmp/alloc-tags-main.c" <<'SRC'
#include <stdlib.h>
struct Entry { unsigned code; };
struct Entry *obtain(unsigned);
int finish(struct Entry *);
struct Entry *create(unsigned n) {
    struct Entry *p = malloc(sizeof(*p));
    if (p) p->code = n;
    return p;
}
int dispose(struct Entry *p) {
    int code = (int)p->code;
    free(p);
    return code;
}
int main(void) {
    for (int i = 0; i < 256; ++i) {
        struct Entry *p = obtain(i);
        if (!p || finish(p) != i) return 1;
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/alloc-tags.cc" -o "$tmp/alloc-tags.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/alloc-tags.o" "$tmp/alloc-tags-main.c" -o "$tmp/alloc-tags"
timeout 15 qemu-aarch64-static "$tmp/alloc-tags"

cat >"$tmp/relative.cc" <<'SRC'
extern "C" int transform(int);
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
SRC
cat >"$tmp/relative-main.c" <<'SRC'
extern int via_layer(int), via_import(int);
int transform(int x) { return 3*x; }
int main(void) {
    for (int i = -127; i <= 127; ++i)
        if (via_layer(i) != 3*i+1 || via_import(i) != 3*i) return 1;
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/relative.cc" -o "$tmp/relative.o"
aarch64-linux-gnu-nm "$tmp/relative.o" >"$tmp/relative.nm"
grep -Eq ' T _ZN4base4stepEi$' "$tmp/relative.nm"
grep -Eq ' U transform$' "$tmp/relative.nm"
aarch64-linux-gnu-gcc -O2 -static "$tmp/relative.o" "$tmp/relative-main.c" -o "$tmp/relative"
timeout 15 qemu-aarch64-static "$tmp/relative"

cat >"$tmp/forwards.cc" <<'SRC'
namespace storage {
    class Handle;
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
    struct Handle;
    template<class X> class Pool;
    template<> class Pool<void>;
    template<typename A, class B> struct Linked;
}
namespace storage {
    inline namespace version __attribute__((__abi_tag__("v1"))) {}
    namespace version {
        class Marker;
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
static_assert(sizeof(storage::Handle*) == 8);
static_assert(sizeof(storage::Text*) == 8);
static_assert(alignof(storage::Units*) == 8);
extern "C" unsigned long pointer_size() { return sizeof(storage::Channel*) + alignof(storage::Marker*); }
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/forwards.cc" -o "$tmp/forwards.o"
test "$(aarch64-linux-gnu-nm -g --defined-only "$tmp/forwards.o" | awk '{print $3}')" = pointer_size
echo 'extern unsigned long pointer_size(void); int main(void) { return pointer_size() != 16; }' >"$tmp/forwards-main.c"
aarch64-linux-gnu-gcc -static "$tmp/forwards.o" "$tmp/forwards-main.c" -o "$tmp/forwards"
timeout 15 qemu-aarch64-static "$tmp/forwards"

cat >"$tmp/traits.cc" <<'SRC'
extern "C++" {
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
SRC
cat >"$tmp/traits-main.c" <<'SRC'
extern unsigned message_size(void), word_alignment(void), character_size(void);
int main(void) {
    return message_size() != 10 || word_alignment() != 2 || character_size() != 2;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/traits.cc" -o "$tmp/traits.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/traits.o" "$tmp/traits-main.c" -o "$tmp/traits"
timeout 15 qemu-aarch64-static "$tmp/traits"

cat >"$tmp/scoped.cc" <<'SRC'
extern "C++" {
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
SRC
cat >"$tmp/scoped-main.c" <<'SRC'
typedef struct {
    unsigned char tag;
    unsigned short code;
    int state;
    unsigned long key;
    char tail[2];
} Frame;
extern unsigned frame_size(void), byte_size(void), code_size(void), word_align(void), state_size(void);
int main(void) {
    return frame_size() != sizeof(Frame) || byte_size() != 1 || code_size() != 2 ||
           word_align() != _Alignof(unsigned long) || state_size() != sizeof(int);
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/scoped.cc" -o "$tmp/scoped.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/scoped.o" "$tmp/scoped-main.c" -o "$tmp/scoped"
timeout 15 qemu-aarch64-static "$tmp/scoped"

cat >"$tmp/imports.cc" <<'SRC'
extern "C" {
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
SRC
cat >"$tmp/imports-main.c" <<'SRC'
typedef struct Channel { int status; } Handle;
typedef struct { long offset; int index; } Position;
extern int forward_record(Handle *, Position);
extern int state(const Handle *);
extern unsigned width(void);
int dispatch(Handle *p, Position pos) {
    return p->status + pos.index + (int)(pos.offset >> 32);
}
int main(void) {
    if (width() != sizeof(Position)) return 1;
    for (int i = 0; i < 128; ++i) {
        Handle h = { 7 - i };
        Position pos = { (long)(i + 3) << 32, 2*i };
        if (state(&h) != 7 - i || forward_record(&h, pos) != 10 + 2*i) return 2;
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/imports.cc" -o "$tmp/imports.o"
aarch64-linux-gnu-nm "$tmp/imports.o" >"$tmp/imports.nm"
grep -Eq ' U dispatch$' "$tmp/imports.nm"
aarch64-linux-gnu-gcc -O2 -static "$tmp/imports.o" "$tmp/imports-main.c" -o "$tmp/imports"
timeout 15 qemu-aarch64-static "$tmp/imports"

# Exercise namespace and overload indices above the shared table limit.
printf 'typedef int Prefix%u;\n' {0..679} >"$tmp/pair.cc"
cat >>"$tmp/pair.cc" <<'SRC'
extern "C" {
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
using math::split;
extern "C" Wide unqualified(long long x, long long y) { return split(x, y); }
SRC
cat >"$tmp/pair-main.c" <<'SRC'
typedef struct { int left, right; } Small;
typedef struct { long left, right; } Large;
Small split(int x, int y) { return (Small){x - y, y + 5}; }
Large expand(long x, long y) { return (Large){x + 7, y - x}; }
extern Small compact(int, int);
extern Large full(long, long);
typedef struct { long long whole, fraction; } Wide;
extern Wide combined(long long, long long);
extern Wide original(long long, long long);
extern Wide unqualified(long long, long long);
int main(void) {
    for (int i = -128; i <= 128; ++i) {
        Small s = compact(i, i * 3);
        long x = i * 0x100000003L, y = 3 - x;
        Large l = full(x, y);
        if (s.left != -2*i || s.right != 3*i + 5) return 1;
        if (l.left != x + 7 || l.right != y - x) return 2;
        long long divisor = 2*i + 1;
        Wide a = combined(x, divisor), b = original(x, divisor);
        if (a.whole != x/divisor || a.fraction != x%divisor ||
            b.whole != a.whole || b.fraction != a.fraction) return 3;
        Wide c = unqualified(x, divisor);
        if (c.whole != a.whole || c.fraction != a.fraction) return 4;
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/pair.cc" -o "$tmp/pair.o"
aarch64-linux-gnu-nm "$tmp/pair.o" >"$tmp/pair.nm"
for name in split expand; do grep -Eq " U $name$" "$tmp/pair.nm"; done
aarch64-linux-gnu-gcc -O2 -static "$tmp/pair.o" "$tmp/pair-main.c" -o "$tmp/pair"
timeout 15 qemu-aarch64-static "$tmp/pair"

cat >"$tmp/unary.cc" <<'SRC'
extern "C" int score(int x) noexcept(true) __attribute__((__const__));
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
using ::math::score;
extern "C" long unqualified(long x) { return score(x); }
SRC
cat >"$tmp/unary-main.c" <<'SRC'
int score(int x) { return x + 13; }
extern int small(short);
extern int word(int);
extern long wide(long);
extern long long wider(long long);
extern float single(float);
extern double twice(double);
extern long unqualified(long);
int main(void) {
    for (int i = -256; i <= 256; ++i) {
        long x = (long)i * 0x100000007L;
        long m = x < 0 ? -x : x;
        if (small(i) != i + 13 || word(i) != i + 13 || wide(x) != m || wider(x) != m || unqualified(x) != m)
            return 1;
        if (single(i * 0.25f) != __builtin_fabsf(i * 0.25f) ||
            twice(x * 0.5) != __builtin_fabs(x * 0.5)) return 2;
    }
    if (__builtin_signbit(single(-0.0f)) || __builtin_signbit(twice(-0.0))) return 3;
    union { unsigned i; float f; } f = {0xffc00031u};
    union { unsigned long i; double d; } d = {0xfff8000000000042ul};
    f.f = single(f.f);
    d.d = twice(d.d);
    return f.i != 0x7fc00031u || d.i != 0x7ff8000000000042ul;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/unary.cc" -o "$tmp/unary.o"
aarch64-linux-gnu-nm "$tmp/unary.o" >"$tmp/unary.nm"
grep -Eq ' U score$' "$tmp/unary.nm"
if grep -Eq ' U (__builtin_|llabs|labs|fabs)' "$tmp/unary.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -O2 -static "$tmp/unary.o" "$tmp/unary-main.c" -o "$tmp/unary"
timeout 15 qemu-aarch64-static "$tmp/unary"

cat >"$tmp/compare.cc" <<'SRC'
extern "C" {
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
    return ((void *)0);
}
void *route(const void *key, const void *start, Size n, Size step, Compare test) {
    return probe(key, start, n, step, test);
}
}
SRC
cat >"$tmp/compare-main.c" <<'SRC'
typedef struct { int key, detail, serial; } Row;
typedef int (*Compare)(const void *,const void *);
extern void *route(const void *, const void *, unsigned long, unsigned long, Compare);
static unsigned calls;
static int compare(const void *needle, const void *item) {
    ++calls;
    return *(const int *)needle - ((const Row *)item)->key;
}
static int reverse(const void *needle, const void *item) {
    return -compare(needle, item);
}
int main(void) {
    Row rows[32];
    for (int direction = 0; direction != 2; ++direction) {
        for (int i = 0; i < 32; ++i) rows[i].key = 2 * (direction ? 31 - i : i);
        for (int n = 0; n <= 32; ++n) {
            for (int key = -1; key <= 63; ++key) {
                calls = 0;
                Row *p = route(&key, rows, n, sizeof(Row), direction ? reverse : compare);
                Row *expected = 0;
                for (int i = 0; i < n; ++i) if (rows[i].key == key) expected = rows + i;
                if (p != expected || calls > 6 || ((calls == 0) != (n == 0))) return 1;
            }
        }
    }
    return 0;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/compare.cc" -o "$tmp/compare.o"
aarch64-linux-gnu-nm "$tmp/compare.o" >"$tmp/compare.nm"
grep -Eq ' T route$' "$tmp/compare.nm"
if grep -Eq ' [UT] (probe|_Z_gnu_inline_probe)$' "$tmp/compare.nm"; then exit 1; fi
aarch64-linux-gnu-objdump -d "$tmp/compare.o" >"$tmp/compare.dis"
grep -Eq '[[:space:]]blr[[:space:]]+x[0-9]+' "$tmp/compare.dis"
aarch64-linux-gnu-gcc -O2 -static "$tmp/compare.o" "$tmp/compare-main.c" -o "$tmp/compare"
timeout 15 qemu-aarch64-static "$tmp/compare"

cat >"$tmp/deprecated.cc" <<'SRC'
extern "C" int legacy(int) __attribute__((__deprecated__));
extern "C" int legacy(int);
namespace api { using ::legacy; }
extern "C" int early(int x) { return legacy(x); }
extern "C" int forward(int x) { return api::legacy(legacy(x)); }
extern "C" void discard(int x) { legacy(x); }
int stale(int) __attribute__((deprecated));
int stale(int x) { return x + 1; }
extern "C" int invoke(int x) { return stale(x); }
extern "C" {
    extern int replacement(void) noexcept(true);
    extern int original(void) noexcept(true);
    extern int original(void) noexcept(true) __asm__ ("" "replacement")
        __attribute__((__deprecated__("use " "replacement instead")));
}
namespace legacy_api { using ::original; }
extern "C" int dispatch() { return legacy_api::original(); }
SRC
deprecated=("${cc[@]}" -std=gnu++17 -O2 -c "$tmp/deprecated.cc")
"${deprecated[@]}" -o "$tmp/deprecated.o" 2>"$tmp/deprecated.log"
test "$(grep -Fc '[-Wdeprecated-declarations]' "$tmp/deprecated.log")" = 6
grep -Fq "is deprecated: use replacement instead" "$tmp/deprecated.log"
aarch64-linux-gnu-nm -u "$tmp/deprecated.o" >"$tmp/deprecated.nm"
grep -Eq ' U replacement$' "$tmp/deprecated.nm"
if grep -Eq ' U original$' "$tmp/deprecated.nm"; then exit 1; fi
cat >"$tmp/deprecated-check.c" <<'SRC'
int legacy(int x) { return x; }
int replacement(void) { return 47; }
int dispatch(void);
int main(void) { return dispatch() != 47; }
SRC
aarch64-linux-gnu-gcc -O2 -static "$tmp/deprecated-check.c" "$tmp/deprecated.o" -o "$tmp/deprecated-test"
timeout 15 qemu-aarch64-static "$tmp/deprecated-test"
if "${deprecated[@]}" -Werror=deprecated-declarations -o "$tmp/obsolete.o" 2>"$tmp/deprecated.log"; then
    exit 1
fi
test ! -e "$tmp/obsolete.o"
grep -Fq "is deprecated: use replacement instead" "$tmp/deprecated.log"
test "$(grep -Fc '[-Werror=deprecated-declarations]' "$tmp/deprecated.log")" = 6
"${deprecated[@]}" -Werror=deprecated-declarations -Wno-deprecated-declarations \
    -o "$tmp/quiet.o" 2>"$tmp/deprecated.log"
if grep -q 'deprecated-declarations' "$tmp/deprecated.log"; then exit 1; fi
cmp "$tmp/deprecated.o" "$tmp/quiet.o"
"${deprecated[@]}" -Werror=deprecated-declarations -Wno-error=deprecated-declarations \
    -o "$tmp/warn.o" 2>"$tmp/deprecated.log"
test "$(grep -Fc '[-Wdeprecated-declarations]' "$tmp/deprecated.log")" = 6
cmp "$tmp/deprecated.o" "$tmp/warn.o"

cat >"$tmp/forced-check.c" <<'SRC'
typedef unsigned long Index;
int span(int), offset(int), find_item(Index, void **), remove_item(Index), check_keys(Index, Index);
Index item_key(void);
void skip_item(void);
static int steps;
static const Index key = 0x9abcdef012345678UL;
int lookup_slot(Index id, void **out) { *out = &steps; return id == key ? 21 : -1; }
int retire_slot(Index id) { return id == key ? 15 : -1; }
Index current_slot(void) { return key; }
int advance_slot(void) { return ++steps; }
int main(void) {
    void *out = 0;
    if (span(5) != 42 || span(-3) != -14) return 1;
    if (offset(3) || !offset(0)) return 2;
    if (find_item(key, &out) != 21 || out != &steps) return 3;
    if (remove_item(key) != 15 || remove_item(0) != -1 || item_key() != key) return 4;
    if (!check_keys(key, key) || check_keys(key, 0x12345678UL)) return 5;
    skip_item();
    return steps != 1;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$(dirname "$0")/cxx-forced-inline.cc" -o "$tmp/forced.o"
aarch64-linux-gnu-nm "$tmp/forced.o" >"$tmp/forced.nm"
if grep -Eq 'lane_count|origin|locate|next_slot|matches| U same_slot$' "$tmp/forced.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -static "$tmp/forced-check.c" "$tmp/forced.o" -o "$tmp/forced-test"
timeout 15 qemu-aarch64-static "$tmp/forced-test"

cat >"$tmp/guarded-inline-check.c" <<'SRC'
typedef union { int value; } Gate;
typedef union { int value; } Event;
struct Deadline { long ticks; };
int use_open(int *, void (*)(void)), use_claim(unsigned *, void (*)(void *));
void *use_read(unsigned);
int use_write(unsigned, const void *);
void use_prepare(Gate *);
int use_wait(Gate *, const struct Deadline *);
int use_event(Event *, Gate *, const struct Deadline *);
static int count;
static const void *saved;
static void notify(void) { ++count; }
static void cleanup(void *p) { if (p == &count) count += 2; }
int open_once(int *slot, void (*run)(void)) { *slot = 13; run(); return 17; }
int claim_key(unsigned *key, void (*drop)(void *)) { *key = 21; drop(&count); return 23; }
void *read_key(unsigned key) { return key == 21 ? (void *)saved : 0; }
int write_key(unsigned key, const void *p) { saved = p; return key == 21; }
int init_gate(Gate *g, const void *options) { g->value = options ? -1 : 29; return 37; }
int wait_gate(Gate *g, const struct Deadline *d) { return g->value + d->ticks; }
int await_event(Event *e, Gate *g, const struct Deadline *d) { return e->value - g->value + d->ticks; }
int main(void) {
    Gate g = {0};
    Event e = {11};
    struct Deadline d = {42};
    int slot = 0;
    unsigned key = 0;
    if (use_open(&slot, notify) != 17 || slot != 13 || count != 1) return 1;
    if (use_claim(&key, cleanup) != 23 || key != 21 || count != 3) return 2;
    if (!use_write(key, &g) || use_read(key) != &g || use_read(0)) return 3;
    use_prepare(&g);
    if (g.value != 29 || use_wait(&g, &d) != 71) return 4;
    return use_event(&e, &g, &d) != 24;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$(dirname "$0")/cxx-guarded-inline.cc" -o "$tmp/guarded-inline.o"
aarch64-linux-gnu-nm "$tmp/guarded-inline.o" >"$tmp/guarded-inline.nm"
if grep -Eq "enabled|open_slot|create_key|nested_wait|wait_until" "$tmp/guarded-inline.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -static "$tmp/guarded-inline-check.c" "$tmp/guarded-inline.o" -o "$tmp/guarded-inline-test"
timeout 15 qemu-aarch64-static "$tmp/guarded-inline-test"

cat >"$tmp/worker-check.c" <<'SRC'
typedef unsigned long Ticket;
struct Options { int priority; };
int schedule_task(Ticket *, void *(*)(void *), void *);
int schedule_more(Ticket *, void *(*)(void *), void *);
static int counter;
static void *increment(void *data) {
    if (data != &counter) return 0;
    ++counter;
    return data;
}
int dispatch(Ticket *out, const struct Options *options, void *(*work)(void *), void *data) {
    if (!out || options || work != increment || data != &counter || work(data) != &counter) return -1;
    *out += counter;
    return 31;
}
int main(void) {
    Ticket id = 50;
    if (schedule_task(&id, increment, &counter) != 31 || id != 51 || counter != 1) return 1;
    if (schedule_more(&id, increment, &counter) != 31 || id != 53 || counter != 2) return 2;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$(dirname "$0")/cxx-worker.cc" -o "$tmp/worker.o"
aarch64-linux-gnu-nm "$tmp/worker.o" >"$tmp/worker.nm"
if grep -q 'submit' "$tmp/worker.nm"; then exit 1; fi
grep -Eq ' U dispatch$' "$tmp/worker.nm"
aarch64-linux-gnu-gcc -static "$tmp/worker-check.c" "$tmp/worker.o" -o "$tmp/worker-test"
timeout 15 qemu-aarch64-static "$tmp/worker-test"

cat >"$tmp/callback-check.c" <<'SRC'
typedef int (*Visitor)(const void *, unsigned, void *);
void traverse(void *, unsigned, unsigned, Visitor, void *);
void publish(void (*)(int), int);
static int data[3] = {7, 8, 9}, sum;
static int accumulate(const void *p, unsigned i, void *ctx) {
    if (ctx != &sum || p != &data[i]) return -1;
    return *(const int *)p;
}
void visit(void *base, unsigned count, unsigned step, Visitor op, void *ctx) {
    if (base != data || count != 3 || step != sizeof(int) || op != accumulate) return;
    for (unsigned i = 0; i < count; ++i)
        sum += op((char *)base + i * step, i, ctx);
}
static void add(int n) { sum += n; }
void signal_value(void (*notify)(int), int value) { notify(value); }
int main(void) {
    traverse(data, 3, sizeof(int), accumulate, &sum);
    if (sum != 24) return 1;
    publish(add, 13);
    return sum != 37;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$(dirname "$0")/cxx-callback.cc" -o "$tmp/callback.o"
aarch64-linux-gnu-gcc -static "$tmp/callback-check.c" "$tmp/callback.o" -o "$tmp/callback-test"
timeout 15 qemu-aarch64-static "$tmp/callback-test"

cat >"$tmp/constant-check.c" <<'SRC'
_Bool enabled(void), disabled(void);
unsigned capacity(void);
int stride(void);
int main(void) {
    if (!enabled() || disabled()) return 1;
    if (capacity() != 0xffffffffu) return 2;
    return stride() != 37;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$(dirname "$0")/cxx-constant.cc" -o "$tmp/constant.o"
aarch64-linux-gnu-gcc -static "$tmp/constant-check.c" "$tmp/constant.o" -o "$tmp/constant-test"
timeout 15 qemu-aarch64-static "$tmp/constant-test"

cat >"$tmp/array.cc" <<'SRC'
struct Packet { long words[3]; };
extern "C" int checkpoint(struct Packet records[2], int option)
    noexcept(true) asm("" "save_state") __attribute__((__returns_twice__));
extern "C" int schedule(int, const char *, char *const argv[], char *const envp[], int)
    noexcept(true) __attribute__((__nonnull__(2,3)));
int choose(char *const argv[], char *const envp[]);
int choose(char *const *argv, char *const *envp) { return argv[1] == envp[0]; }
typedef char *P;
int inspect(const char *const data[]) { return data[0] != 0; }
int first(const int a[4]) { return a[0]; }
int accept(const P argv[]) { return argv[0] != 0; }
extern "C" int forward(char *const *a, char *const *b) { return choose(a, b); }
SRC
cat >"$tmp/array-main.cc" <<'SRC'
int choose(char *const *, char *const *);
int inspect(const char *const *);
int first(const int *);
int accept(char *const *);
extern "C" int forward(char *const *, char *const *);
int main() {
    char x = 7, y = 9;
    char *a[] = { &x, &y }, *b[] = { &y, &x };
    const char *c[] = { &x, &y };
    int words[4] = { -53, 0, 0, 0 };
    if (!choose(a, b) || choose(b, b) || !forward(a, b) || forward(b, b)) return 1;
    if (!accept(a) || !inspect(c) || first(words) != -53) return 2;
    a[0] = nullptr;
    c[0] = nullptr;
    return accept(a) || inspect(c);
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/array.cc" -o "$tmp/array.o"
aarch64-linux-gnu-g++ -std=gnu++17 -O2 -static "$tmp/array-main.cc" "$tmp/array.o" -o "$tmp/array"
timeout 15 qemu-aarch64-static "$tmp/array"

cat >"$tmp/parse.cc" <<'SRC'
#include <stddef.h>
extern "C" {
    extern long parse(const char *__restrict src, char **__restrict end, int radix)
        noexcept(true) __attribute__((__nonnull__(1)));
    extern long parse(const char *__restrict src, char **__restrict end, int radix)
        noexcept(true) __asm__("" "parse_backend") __attribute__((__nonnull__(1)))
        __attribute__((__access__(__none__,2)));
    extern int small(const char *) noexcept(true);
    extern long wide(const char *) noexcept(true);
    extern __inline __attribute__((__gnu_inline__)) int
    __attribute__((__leaf__)) small(const char *s) noexcept(true) {
        return (int)parse(s, (char **)NULL, 10);
    }
    extern inline __attribute__((__gnu_inline__)) long
    __attribute__((__leaf__)) wide(const char *s) noexcept(true) {
        return parse(s, (char **)__null, 16);
    }
    int samples(double data[], int n) noexcept __attribute__((__nonnull__(1)));
    double decimal(const char *__restrict input, char **__restrict end)
        noexcept(true) __attribute__((__nonnull__(1)));
    double real_value(const char *) noexcept(true);
    extern inline __attribute__((__gnu_inline__)) double
    __attribute__((__leaf__)) real_value(const char *s) noexcept(true) {
        return decimal(s, (char **)((void *)0));
    }
    double decode_real(const char *s) { return real_value(s); }
    int decode(const char *s) { return small(s); }
    long decode_wide(const char *s) { return wide(s); }
}
SRC
cat >"$tmp/parse-main.c" <<'SRC'
int decode(const char *);
long decode_wide(const char *);
double decode_real(const char *);
double decimal(const char *s, char **out) {
    return out || !s || *s != 'x' ? 0.0 : -13.625;
}
long parse_backend(const char *s, char **out, int radix) {
    if (out || !s || *s != 'x') return 0;
    return radix == 10 ? 0x1fffffff9L : radix == 16 ? 0x123456789L : 0;
}
int main(void) {
    return decode("x") != -7 || decode_wide("x") != 0x123456789L || decode_real("x") != -13.625;
}
SRC
"${cc[@]}" -std=gnu++17 -O2 -c "$tmp/parse.cc" -o "$tmp/parse.o"
aarch64-linux-gnu-nm -g "$tmp/parse.o" >"$tmp/parse.nm"
grep -Eq ' U parse_backend$' "$tmp/parse.nm"
grep -Eq ' U decimal$' "$tmp/parse.nm"
if grep -Eq ' (parse|small|wide|real_value|_Z_gnu_inline_.*)$' "$tmp/parse.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -static "$tmp/parse-main.c" "$tmp/parse.o" -o "$tmp/parse"
timeout 15 qemu-aarch64-static "$tmp/parse"

cat >"$tmp/stream.cc" <<'SRC'
extern "C" {
    struct Stream;
    typedef struct Stream Stream;
    struct Stream { int status; char *cursor; char *end; };
    extern int empty(Stream *);
    extern int full(Stream *, int);
    extern int read_byte(Stream *__restrict);
    extern int write_byte(int, Stream *);
    extern int done(Stream *) noexcept(true);
    extern __inline __attribute__((__gnu_inline__)) int read_byte(Stream *s) {
        return (__builtin_expect(((s)->cursor >= (s)->end), 0)
                ? empty(s) : *(unsigned char *)(s)->cursor++);
    }
    extern __inline __attribute__((__gnu_inline__)) int write_byte(int c, Stream *s) {
        return (__builtin_expect(s->cursor >= s->end, 0)
                ? full(s, (unsigned char)c) : (unsigned char)(*(s)->cursor++ = (c)));
    }
    extern __inline __attribute__((__gnu_inline__)) int
    __attribute__((__leaf__)) done(Stream *s) noexcept(true) {
        return ((s)->status & 16) != 0;
    }
    int receive(Stream *s) { return read_byte(s); }
    int send(int c, Stream *s) { return write_byte(c,s); }
    int closed(Stream *s) { return done(s); }
    int newline() { return '\n'; }
}
SRC
cat >"$tmp/stream-check.c" <<'SRC'
typedef struct Stream { int status; char *cursor; char *end; } Stream;
int empty(Stream *s) { s->status |= 16; return -1; }
int full(Stream *s, int c) { return (s->cursor == s->end && c == 42) ? -2 : -3; }
extern int receive(Stream *);
extern int send(int, Stream *);
extern int closed(Stream *);
extern int newline(void);
int main(void) {
    char bytes[] = {1, 2};
    Stream s = {0, bytes, bytes+2};
    if (send(511,&s) != 255 || send(5,&s) != 5 || send(298,&s) != -2) return 1;
    if (closed(&s) || s.cursor != bytes+2 || newline() != 10) return 2;
    s.cursor = bytes;
    if (receive(&s) != 255 || receive(&s) != 5 || receive(&s) != -1) return 3;
    return !closed(&s) || s.cursor != bytes+2;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/stream.cc" -o "$tmp/stream.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/stream-check.c" "$tmp/stream.o" -o "$tmp/stream"
timeout 15 qemu-aarch64-static "$tmp/stream"

cat >"$tmp/bits.cc" <<'SRC'
extern "C" {
int take_first(unsigned *p) {
    const int index = __builtin_ffs(*p) - 1;
    *p &= *p - 1;
    return index;
}
void take_run(unsigned long *bits, int *index, int *width) {
    if (*bits == 0xffffffffffffffffUL) {
        *index = 0;
        *width = 64;
        *bits = 0;
        return;
    }
    *index = __builtin_ffsl(*bits) - 1;
    *width = __builtin_ffsll(~(*bits >> *index)) - 1;
    *bits &= ~(((1UL << *width) - 1) << *index);
}
unsigned high(unsigned x) { return x ? 32 - __builtin_clz(x) : 0; }
int high64(unsigned long x) { return x ? 64 - __builtin_clzll(x) : 0; }
unsigned signed_width(int n) {
    if (n >= 0) return high(n);
    else return high(~(unsigned)n);
}
typedef unsigned long Word;
Word field(unsigned start, unsigned length) {
    if (length == 64) return ~(Word)0;
    return (((Word)1 << length) - 1) << start;
}
unsigned spread(unsigned x, unsigned step) {
    unsigned out = 0;
    for (unsigned left = (x), index; ((index) = __builtin_ffs(left) - 1, left); left &= left - 1)
        out |= 1u << (index * step);
    return out;
}
Word checksum(Word x) {
    Word y = 0;
    for (Word w = x, n; n = __builtin_ffsl(w), w; w &= w - 1u) { y ^= n; }
    return y;
}
void blend(unsigned *out, const unsigned *x, const unsigned *y, unsigned n) {
    for (unsigned i = 0; i < n; i++) out[i] = x[i] & ~y[i];
}
void toggle_words(Word *x, const Word *mask, unsigned n) {
    for (unsigned i = 0u; i < n; ++i) { x[i] = x[i] ^ mask[i]; }
}
void shift_down(Word *p, unsigned k, unsigned n) {
    if (k == 0) return;
    for (unsigned j = 0; j < n - 1; j++) {
        p[j] = (p[j] >> k) | (p[j+1] << (64 - k));
    }
    p[n-1] = p[n-1] >> k;
}
void shift_up(Word *p, unsigned k, unsigned n) {
    if (k == 0) return;
    for (int j = n - 1; j > 0; j--) {
        p[j] = (p[j] << k) | (p[j-1] >> ((sizeof(Word)*8) - k));
    }
    p[0] = p[0] << k;
}
void discard_low(Word *p, unsigned k, unsigned n) {
    const unsigned skip = k / 64;
    if (k == 0) return;
    if (skip) {
        unsigned j;
        for (j = 0; j < n - skip; j++) p[j] = p[j+skip];
        while (j < n) p[j++] = 0;
        k %= 64;
    }
    shift_down(p, k, n);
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
    shift_up(p, k, n);
}
int low(unsigned x) { return x ? __builtin_ctz(x) : -1; }
int low64(unsigned long x) { return x ? __builtin_ctzl(x) : -1; }
int weight(unsigned x) { return __builtin_popcount(x); }
int weight64(unsigned long x) { return __builtin_popcountll(x); }
}
SRC
cat >"$tmp/bits-check.c" <<'SRC'
extern int take_first(unsigned *);
extern void take_run(unsigned long *, int *, int *);
extern unsigned high(unsigned);
extern int low(unsigned), weight(unsigned);
extern int high64(unsigned long), low64(unsigned long), weight64(unsigned long);
extern unsigned signed_width(int);
extern unsigned long field(unsigned, unsigned);
extern unsigned spread(unsigned, unsigned);
extern unsigned long checksum(unsigned long);
extern void blend(unsigned *, const unsigned *, const unsigned *, unsigned);
extern void toggle_words(unsigned long *, const unsigned long *, unsigned);
extern void discard_low(unsigned long *, unsigned, unsigned);
extern void discard_high(unsigned long *, unsigned, unsigned);
int main(void) {
    for (unsigned k = 0; k < 192; ++k) {
        unsigned __int128 pair = ((unsigned __int128)0x123456789abcdef0UL << 64) | 0xfdb97531UL;
        unsigned long up[2] = {pair, pair >> 64}, down[2] = {pair, pair >> 64};
        discard_high(up, k, 2);
        discard_low(down, k, 2);
        unsigned __int128 left = k < 128 ? pair << k : 0, right = k < 128 ? pair >> k : 0;
        if (up[0] != (unsigned long)left || up[1] != left >> 64 ||
            down[0] != (unsigned long)right || down[1] != right >> 64) return 10;
    }
    unsigned a[20], b[20], expected[20];
    unsigned long v[20], w[20];
    for (unsigned n = 0; n < 20; ++n) {
        for (unsigned j = 0; j < 20; ++j) {
            expected[j] = a[j] = ~0u - j;
            b[j] = 1u << j;
            v[j] = ~0UL - j;
            w[j] = 1UL << (j+32);
        }
        for (unsigned j = 0; j < n; ++j) expected[j+1] = expected[j] & ~b[j];
        blend(a+1, a, b, n);
        toggle_words(v, w, n);
        for (unsigned j = 0; j < 20; ++j)
            if (a[j] != expected[j] || v[j] != ((~0UL - j) ^ (j < n ? w[j] : 0))) return 9;
    }
    unsigned long x = 0;
    for (unsigned i = 0; i < 1024; ++i) {
        if (i > 128) x = x * 6364136223846793005UL + 1;
        else if (i > 64) x = ~0UL << (i - 65);
        else if (i) x = 1UL << (i - 1);
        unsigned u = x, p = u;
        unsigned magnitude = (int)u < 0 ? ~u : u;
        if (signed_width((int)u) != (magnitude ? 32 - __builtin_clz(magnitude) : 0)) return 6;
        unsigned spaced = 0, sum = 0;
        for (unsigned bit = 0; bit < 64; ++bit) {
            if ((x >> bit) & 1) {
                sum ^= bit + 1;
                if (bit < 16) spaced |= 1u << (2 * bit);
            }
        }
        if (spread(u & 65535, 2) != spaced || checksum(x) != sum) return 8;
        if (take_first(&p) != __builtin_ffs(u) - 1 || p != (u & (u - 1))) return 1;
        if (low(u) != __builtin_ffs(u) - 1 || low64(x) != __builtin_ffsl(x) - 1) return 2;
        if (high(u) != (u ? 32 - __builtin_clz(u) : 0) ||
            high64(x) != (x ? 64 - __builtin_clzl(x) : 0)) return 3;
        if (weight(u) != __builtin_popcount(u) || weight64(x) != __builtin_popcountl(x)) return 4;
        if (!x) continue;
        unsigned long bits = x, expected = x;
        int start, count, first = __builtin_ctzl(x), end = first;
        while (end < 64 && ((x >> end) & 1)) expected ^= 1UL << end++;
        take_run(&bits, &start, &count);
        if (start != first || count != end - first || bits != expected) return 5;
        if (field(start, count) != (x ^ expected)) return 7;
    }
    return 0;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/bits.cc" -o "$tmp/bits.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/bits-check.c" "$tmp/bits.o" -o "$tmp/bits-test"
timeout 15 qemu-aarch64-static "$tmp/bits-test"

cat >"$tmp/range.cc" <<'SRC'
extern "C" void toggle(unsigned *p, int bit, int last) {
    while (bit <= last) {
        unsigned off = bit % 32;
        unsigned len = ((32-off) < (last-bit+1u) ? (32-off) : (last-bit+1u));
        p[bit/32] ^= (len == 32 ? ~0u : (1u << (len % 32)) - 1u) << off;
        bit += len;
    }
}
extern "C" bool any(const unsigned *p, int bit, int last) {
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
SRC
cat >"$tmp/range-check.c" <<'SRC'
extern void toggle(unsigned *, int, int);
extern _Bool any(const unsigned *, int, int);
int main(void) {
    for (int a = 0; a <= 96; ++a) for (int b = a-1; b < 96; ++b) {
        unsigned p[3] = {0}, expected[3] = {0};
        for (int i = a; i <= b; ++i) expected[i/32] |= 1u << (i%32);
        toggle(p, a, b);
        for (int i = 0; i < 3; ++i) if (p[i] != expected[i]) return 1;
        if (any(p, a, b) != (a <= b) || any(p, 0, a-1) || any(p, b+1, 95)) return 2;
        toggle(p, a, b);
        if (any(p, 0, 95)) return 3;
    }
    return 0;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/range.cc" -o "$tmp/range.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/range-check.c" "$tmp/range.o" -o "$tmp/range-test"
timeout 15 qemu-aarch64-static "$tmp/range-test"

cat >"$tmp/extract.cc" <<'SRC'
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
SRC
cat >"$tmp/extract-check.c" <<'SRC'
extern unsigned sample(const unsigned *, unsigned, unsigned);
extern unsigned long sample_pair(const unsigned *, unsigned, unsigned);
int main(void) {
    const unsigned p[] = {0x40ff8800, 0xa80ff8cc, 0x880f1111, 0x9abdc109};
    for (unsigned bit = 0; bit < 128; ++bit) {
        unsigned long want = 0;
        for (unsigned n = 1; n <= 64 && bit + n <= 128; ++n) {
            unsigned i = bit + n - 1;
            want |= (unsigned long)((p[i/32] >> (i%32)) & 1) << (n-1);
            if (n <= 32 && sample(p, bit, n) != want) return 1;
            if (sample_pair(p, bit, n) != want) return 2;
        }
    }
    return 0;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/extract.cc" -o "$tmp/extract.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/extract-check.c" "$tmp/extract.o" -o "$tmp/extract-test"
timeout 15 qemu-aarch64-static "$tmp/extract-test"

"${cc[@]}" -std=c++17 -O2 -c "$(dirname "$0")/cxx-scans.cc" -o "$tmp/scans.o"
cat >"$tmp/scans-check.c" <<'SRC'
extern unsigned weight(const unsigned *, unsigned, unsigned);
extern _Bool present(const unsigned *, int);
extern int leading(const unsigned *, int);
extern int trailing(const unsigned *, int);
extern int clipped(const unsigned *, int);
int main(void) {
    unsigned data[4] = {0};
    for (int n = 0; n <= 4; ++n) {
        for (int k = -1; k < n*32; ++k) {
            if (k >= 0) data[k/32] = 1u << (k%32);
            for (int b = 0; b <= n*32; ++b) {
                if (weight(data, b, n) != (k >= 0 && k < b)) return 1;
                if (clipped(data, b) != (k < b ? k+1 : 0)) return 2;
            }
            if (present(data, n) != (k >= 0)) return 3;
            if (leading(data, n) != k+1 || trailing(data, n) != k+1) return 4;
            if (k >= 0) data[k/32] = 0;
        }
    }
    return 0;
}
SRC
aarch64-linux-gnu-gcc -O2 -static "$tmp/scans-check.c" "$tmp/scans.o" -o "$tmp/scans-test"
timeout 15 qemu-aarch64-static "$tmp/scans-test"

cat >"$tmp/dispatch.cc" <<'SRC'
enum Mode { Add = -2, Again = Add, Toggle = 7 };
extern "C" unsigned bump(unsigned x) { return x + 11; }
unsigned invert(unsigned x) { return x ^ 0x80000001u; }
template<Mode M> inline unsigned transform(unsigned n) {
    if (M == Add) return bump(n);
    else return invert(n);
}
extern "C" unsigned add(unsigned x) { return transform<Add>(x); }
extern "C" unsigned alias(unsigned x) { return transform<Again>(x); }
extern "C" unsigned toggle(unsigned x) { return transform<Toggle>(x); }
SRC
cat >"$tmp/dispatch-check.c" <<'SRC'
extern unsigned add(unsigned), alias(unsigned), toggle(unsigned);
int main(void) {
    unsigned x = ~0u;
    for (unsigned i = 0; i < 1024; ++i) {
        if (add(x) != x + 11 || alias(x) != x + 11 || toggle(x) != (x ^ 0x80000001u)) return 1;
        x = x * 1664525u + 1013904223u;
    }
    return 0;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/dispatch.cc" -o "$tmp/dispatch.o"
aarch64-linux-gnu-nm "$tmp/dispatch.o" >"$tmp/dispatch.nm"
grep -Eq ' T _Z6invertj$' "$tmp/dispatch.nm"
if grep -q transform "$tmp/dispatch.nm"; then exit 1; fi
aarch64-linux-gnu-gcc -O2 -static "$tmp/dispatch-check.c" "$tmp/dispatch.o" -o "$tmp/dispatch-test"
timeout 15 qemu-aarch64-static "$tmp/dispatch-test"

cat >"$tmp/null.cc" <<'SRC'
typedef decltype(nullptr) Null;
unsigned width(Null n) { return sizeof(n); }
extern "C" {
static __inline unsigned short flip16(unsigned short x) {
    return __builtin_bswap16(x);
}
}
static inline unsigned flip32(unsigned x) {
    (static_cast<void>(0));
    return __builtin_bswap32(x);
}
__extension__ static __inline unsigned long flip64(unsigned long x) {
    return __builtin_bswap64(x);
}
extern "C" int run() {
    return width(nullptr) == 8 && flip16(0x2134) == 0x3421 &&
        flip32(0x12345678u) == 0x78563412u && flip64(0x1UL) == 0x100000000000000UL;
}
extern "C" void *nothing() { return nullptr; }
SRC
cat >"$tmp/null-check.cpp" <<'SRC'
unsigned width(decltype(nullptr));
extern "C" int run();
extern "C" void *nothing();
int main() { return width(nullptr) != sizeof(nullptr) || !run() || nothing() != nullptr; }
SRC
"${cc[@]}" -std=c++17 -O2 -c "$tmp/null.cc" -o "$tmp/null.o"
aarch64-linux-gnu-nm "$tmp/null.o" >"$tmp/null.nm"
grep -Eq ' T _Z5widthDn$' "$tmp/null.nm"
aarch64-linux-gnu-g++ -std=c++17 -static "$tmp/null-check.cpp" "$tmp/null.o" -o "$tmp/null-test"
timeout 15 qemu-aarch64-static "$tmp/null-test"

cat >"$tmp/external-check.c" <<'SRC'
char *labels[3] = { "oak", "pine", "maple" };
const char *fallback = "cedar";
int counter = -7;
long storage[3] = { 5, -99, 0x100000002L };
long *entries = storage;
const int codes[4] = { 9, 12, 14, -18 };
unsigned short samples[2] = { 65535, 11 };
char **catalog = labels + 2;
char *middle(void), *choose(unsigned), **all_labels(void), *first_entry(void);
const char *default_label(void);
int last_code(void), read_counter(void);
const int *all_codes(void);
unsigned short sample(void);
long read_entry(unsigned);
unsigned long label_bytes(void), item_bytes(void), slot_bytes(void), snapshot_bytes(void);
int main(void) {
    if (middle() != labels[1] || all_labels() != labels || default_label() != fallback) return 1;
    if (first_entry() != catalog[0] || last_code() != codes[3] || all_codes() != codes) return 2;
    if (sample() != samples[0] || read_counter() != counter) return 3;
    if (label_bytes() != sizeof(labels) || item_bytes() != sizeof(labels[0])) return 4;
    if (slot_bytes() != 176 || snapshot_bytes() != 184) return 5;
    for (unsigned i = 0; i < 3; ++i)
        if (choose(i) != labels[i] || read_entry(i) != entries[i]) return 6;
    labels[1] = "ash";
    counter = 44;
    if (middle() != labels[1] || read_counter() != 44) return 7;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$(dirname "$0")/cxx-external.cc" -o "$tmp/external.o"
aarch64-linux-gnu-nm -u "$tmp/external.o" | awk '{print $NF}' | LC_ALL=C sort >"$tmp/external.names"
diff -u <(printf '%s\n' catalog codes counter entries fallback labels samples) "$tmp/external.names"
aarch64-linux-gnu-gcc -O2 -static "$tmp/external-check.c" "$tmp/external.o" -o "$tmp/external-test"
timeout 15 qemu-aarch64-static "$tmp/external-test"

cat >"$tmp/layout-check.c" <<'SRC'
unsigned long frame_size(void), frame_alignment(void), count_size(void), wide_alignment(void);
unsigned long pad_size(void), flags_size(void), hole_alignment(void);
unsigned long chain_bytes(void), api_bytes(void), chain_alignment(void), api_alignment(void);
unsigned long payload_size(void), payload_alignment(void), envelope_size(void), envelope_alignment(void);
unsigned long word_size(void), word_alignment(void);
int main(void) {
    if (frame_size() != 80 || frame_alignment() != 16) return 1;
    if (count_size() != 16 || wide_alignment() != 16) return 2;
    if (pad_size() != 16 || flags_size() != 4 || hole_alignment() != 4) return 3;
    if (chain_bytes() != 32 || api_bytes() != 24 || chain_alignment() != 8 || api_alignment() != 8) return 4;
    if (payload_size() != 24 || payload_alignment() != 16) return 5;
    if (envelope_size() != 48 || envelope_alignment() != 16) return 6;
    if (word_size() != 4 || word_alignment() != 16) return 7;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$(dirname "$0")/cxx-layout.cc" -o "$tmp/layout.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/layout-check.c" "$tmp/layout.o" -o "$tmp/layout-test"
timeout 15 qemu-aarch64-static "$tmp/layout-test"

cat >"$tmp/class-layout-check.c" <<'SRC'
unsigned long reporter_size(void), reporter_align(void), limits_size(void), limits_align(void);
int main(void) {
    if (reporter_size() != 24 || reporter_align() != 8) return 1;
    if (limits_size() != 12 || limits_align() != 4) return 2;
}
SRC
"${cc[@]}" -std=c++17 -O2 -c "$(dirname "$0")/cxx-class-layout.cc" -o "$tmp/class-layout.o"
test -z "$(aarch64-linux-gnu-nm -u "$tmp/class-layout.o")"
aarch64-linux-gnu-gcc -O2 -static "$tmp/class-layout-check.c" "$tmp/class-layout.o" -o "$tmp/class-layout-test"
timeout 15 qemu-aarch64-static "$tmp/class-layout-test"

cat >"$tmp/cursor-check.c" <<'SRC'
unsigned long width(void), alignment(void);
long origin(void), advance(long,long), retreat(long,long), add(long,long), sub(long,long), gap(long,long);
int initial(long), retain(long,int);
_Bool equal(long,long), different(long,long);
int main(void) {
    if (width() != 24 || alignment() != 8 || origin()) return 1;
    for (long x = -32; x <= 32; ++x) {
        for (long y = -32; y <= 32; ++y) {
            if (initial(x) || retain(x,y) != y) return 2;
            if (advance(x,y) != x+y || retreat(x,y) != x-y) return 3;
            if (add(x,y) != x+y || sub(x,y) != x-y || gap(x,y) != x-y) return 4;
            if (equal(x,y) != (x == y) || different(x,y) != (x != y)) return 5;
        }
    }
}
SRC
cursor="$(dirname "$0")/cxx-cursor.cc"
"${cc[@]}" -std=c++17 -O2 -c "$cursor" -o "$tmp/cursor.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/cursor-check.c" "$tmp/cursor.o" -o "$tmp/cursor-test"
timeout 15 qemu-aarch64-static "$tmp/cursor-test"

: >"$tmp/empty.cc"
"${cc[@]}" -c "$tmp/empty.cc" -o "$tmp/empty.o"
aarch64-linux-gnu-readelf -h "$tmp/empty.o" | grep -q AArch64
cat >"$tmp/switch.c" <<'SRC'
#if defined(__cplusplus)
#if __cplusplus != 201703L || defined(__STRICT_ANSI__) || defined(__STDC_VERSION__)
#error wrong GNU C++ dialect
#endif
extern "C" int cpp_mode() { return 1; }
#else
int c_mode(void) { return 0; }
#endif
SRC
"${cc[@]}" -x c++ -std=gnu++17 -c "$tmp/switch.c" -o "$tmp/forced.o"
aarch64-linux-gnu-nm "$tmp/forced.o" | grep ' T cpp_mode$'
"${cc[@]}" -xc++ -x none -c "$tmp/switch.c" -o "$tmp/reset.o"
aarch64-linux-gnu-nm "$tmp/reset.o" | grep ' T c_mode$'

reject() {
    printf '%s\n' "$1" >"$tmp/bad.cxx"
    if "${cc[@]}" -c "$tmp/bad.cxx" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "unexpected C++ success for $1" >&2
        exit 1
    fi
    if grep -Fq '[CUDA ERROR]' "$tmp/err"; then cat "$tmp/err" >&2; exit 1; fi
    grep -q 'unsupported C++17 syntax' "$tmp/err"
    test ! -e "$tmp/bad.o"
}
reject 'char *f(char *) asm("a"); const char *f(const char *) asm("b");'
reject 'extern "C" { int f(); static int f() { return 1; } }'
reject 'extern "C" { void drop(struct First *); struct Other *make() __attribute__((__malloc__(drop,1))); }'
reject 'extern "C" { typedef struct X A; typedef struct X B; void drop(A *); B *make() __attribute__((__malloc__(drop,1))); void bad(char *p) { drop(p); } }'
reject 'int f(); namespace A { using A::f; }'
reject 'namespace A { int f(); } namespace B { typedef int A; using A::f; }'
reject 'extern const char *labels[2]; char *bad() { return labels[0]; }'
reject 'extern int slots[2]; extern int slots[3];'
reject 'typedef unsigned __int128 Word __attribute__((aligned(8)));'
reject 'struct Invalid { int :33; };'
reject 'struct Invalid { void (*reset)(void *); int reset; };'
reject 'struct Invalid { void (*reset)(void, int); };'
reject 'namespace A { class Item; } int bad() { return sizeof(A::Item); }'
reject 'namespace A { class Item; template<class> class Item; }'
reject 'namespace A { template<typename> class Pool; template<class, class> class Pool; }'
reject 'namespace A { template<> class Missing<void>; }'
reject 'namespace A { template<class T, class U = Missing<T>> class X; }'
reject 'namespace A { template<class T> class X; typedef X<int> Y; static_assert(sizeof(Y)==8); }'
reject 'namespace A { template<class T, class T> class Pair; }'
reject "$(sed 's/copy += step/copy -= step/' "$cursor")"
reject "$(sed 's/Delta(left) != Delta(right)/Delta(left) != Delta(left)/' "$cursor")"
reject 'int f() asm("bad-label");'
reject 'int f() __attribute__((deprecated("reason", "extra")));'
reject 'int f() __attribute__((deprecated(L"wide")));'
reject $'#pragma GCC visibility push(default)\nint missing_pop();'
reject $'#pragma GCC visibility pop\nint missing_push();'
reject $'#pragma GCC visibility push(unsupported)\nint bad();\n#pragma GCC visibility pop'
reject 'extern "C++" __attribute__((__noreturn__,__always_inline__)) inline void f() noexcept { void g() noexcept; g(); }'
reject 'static_assert(!__builtin_is_constant_evaluated());'
reject 'namespace outer { inline namespace inner __attribute__((__abi_tag__("r1"))) { int f(); } }'
reject 'void f(int); __attribute__((__always_inline__)) inline void f() { f(1); }'
reject 'typedef __decltype(0.0bf16) T; int f(T *a, T *b) { return *a == *b; }'
reject 'void f(__bf16 a) {}'
reject 'void f(__bf16); void f(short);'
reject 'extern "C" long double parse(); int f() { return parse(); }'
reject 'int compare(long double *a, _Float128 *b) { return a == b; }'
reject 'extern "C" { long parse(const char *, char **, int) noexcept __attribute__((__nonnull__(2))); int f(const char *) noexcept; extern inline __attribute__((__gnu_inline__)) int f(const char *s) noexcept { return (int)parse(s,(char **)__null,10); } }'
reject 'int f(wchar_t); int f(unsigned);'
reject 'thread_local int value = make_value();'
reject 'extern thread_local int value;'
reject 'extern "C" int f(int) noexcept(false);'
reject 'typedef struct { int f(); } Record;'
reject 'int f(long); int f(long long);'
reject 'int f(char); int f(unsigned char);'
reject 'int f(int); long f(int);'
reject 'int f(); extern "C" int f();'
reject 'int f(int *); int f(const int *);'
reject 'int f(int, ...);'
reject 'extern "C" int f(int, const char *, ...) __attribute__((format(__printf__,1,3)));'
reject 'extern "C" int f(const char *, ...) __attribute__((__format__(scanf,1,3)));'
reject 'enum E { A = 4, B = 3 * (A + 2), C = 1 / (B - 18) };'
reject 'enum E { A = 2147483647, B = A + 1 };'
reject 'enum E { A = 1 << 30, B = A << 1 };'
reject 'int f(char *const v[]); int f(char **);'
reject 'extern "C" int f(char *const v[][]);'
reject 'extern "C" int f(int) __attribute__((returns_twice)); int g() { return f(1); }'
reject 'extern "C" int f(int, const void*) __attribute__((__access__(__none__,1)));'
reject 'struct Tag { int value; }; extern "C" int f(struct Tag items[0]);'
reject 'int f(int); int g() { return f(); }'
reject 'int f(int); int g() { return f(1, 2); }'
reject 'extern "Rust" int other();'
reject 'extern "C" { int f();'
reject 'extern "C" int f(int); int f(double x) { return 1; }'
reject 'extern "C" int f(int &x) { return x; }'
reject 'extern "C" int f(int x = 0);'
reject 'extern "C" int f() { return [] { return 1; }(); }'
reject 'extern "C" int f() { return 1_suffix; }'
reject 'extern "C" int f() { return undeclared(); }'
reject 'extern "C" int f() { return 1; } namespace { struct X { X(); }; static X x; }'
reject $'#define BODY template <class T> T wrap(T x) { return x; }\nBODY'
for opts in '-std=c++20' '-std=c11' '-flifetime-dse=2' "-xc++ $tmp/switch.c"; do
    if "${cc[@]}" $opts -c "$tmp/empty.cc" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
    if grep -Fq '[CUDA ERROR]' "$tmp/err"; then cat "$tmp/err" >&2; exit 1; fi
    grep -Eq 'unsupported option|C\+\+ requires' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
