#!/usr/bin/env bash
# Single-lane device routines and an independent GNU AArch64 control.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh >"$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff \
    -I"$tmp" tests/aarch64/local-statics.cpp -o "$tmp/emit"
cd "$tmp"
cc=${AARCH64_GCC:-aarch64-linux-gnu-gcc}
ident=$("$cc" -S -x c /dev/null -o - | sed -n 's/.*\.ident[[:space:]]*"\(.*\)"/\1/p')
test -n "$ident"
compare() {
    "$cc" -O3 -fPIC -ffunction-sections -fdata-sections -c sample.c -o reference.o
    for reverse in 0 1; do
        ./emit "$reverse" "$ident" <sample.c >actual.o
        cmp actual.o reference.o
    done
}

# Early prototype, non-declaration field order and a repeated callback.
cat >sample.c <<'SRC'
typedef int (*cb)(int);
typedef struct { cb u, a, b, c, d; } Entry;
extern int call(int);
extern int other(int);
extern int third(int);
extern const Entry *view(void);
static int one(int x) { return call(x); }
static int two(int x) { return other(x); }
static int three(int x) { return third(x); }
const Entry *view(void) {
    static const Entry registry = { .d=three, .a=two, .c=one, .b=three };
    return &registry;
}
SRC
compare

# No calls in these targets. Keep their original order.
cat >sample.c <<'SRC'
typedef int (*cb)(void);
typedef struct { cb a, b, c; } Entry;
static int one(void) { return 1; }
static int two(void) { return 2; }
static int three(void) { return 3; }
const Entry *view(void) {
    static const Entry registry = { .c=one, .a=two, .b=three };
    return &registry;
}
SRC
compare

# Reused identifiers across storage classes and a two-digit suffix.
cat >sample.c <<'SRC'
const int *one(void) { static const int count = 4; return &count; }
int *two(void) { static int count = 9; return &count; }
int *three(void) { static int count; return &count; }
SRC
for i in {4..12}; do
    echo "int *value$i(void) { static int count = $i; return &count; }" >>sample.c
done
compare

# One complete narrow literal belongs to a single split function.
cat >sample.c <<'SRC'
const char *message(void) { return "one " "literal\n"; }
SRC
compare

# Embedded NULs, named function arrays and shared pools must stay intact.
for code in 'const char *get(void) { return "ab\0cd"; }' \
            'const char *get(void) { return __func__; }' \
            'const char *a(void) { return "one"; } const char *b(void) { return "two"; }'; do
    echo "$code" >sample.c
    ./emit 0 "$ident" <sample.c >actual.o
    readelf -SW actual.o >sections
    grep -q ' \.rodata  *PROGBITS' sections
    if grep -q '\.str1\.' sections; then exit 1; fi
done
