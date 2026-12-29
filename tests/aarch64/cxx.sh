#!/bin/bash
# Compile both sides of the C ABI boundary with gpucc.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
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
    grep -q 'unsupported C++17 syntax' "$tmp/err"
    test ! -e "$tmp/bad.o"
}
reject 'int needs_mangling() { return 1; }'
reject 'extern "C++" int other();'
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
    grep -Eq 'unsupported option|C\+\+ requires' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
