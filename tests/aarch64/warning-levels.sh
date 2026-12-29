#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -Werror=unknown-warning-option)
check() {
    local name=$1
    echo "$2" >"$tmp/t.c"
    "${target[@]}" "-W$name" -c "$tmp/t.c" -o "$tmp/warn.o" 2>"$tmp/err"
    grep -F -- "[-W$name]" "$tmp/err"
    if "${target[@]}" "-Werror=$name" -c "$tmp/t.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "missed -Werror=$name" >&2
        exit 1
    fi
    grep -F -- "[-Werror=$name]" "$tmp/err"
    test ! -e "$tmp/bad.o"
    "${target[@]}" "-Werror=$name" "-Wno-$name" -c "$tmp/t.c" -o "$tmp/quiet.o" 2>"$tmp/err"
    if grep -F -- "$name]" "$tmp/err"; then exit 1; fi
    cmp "$tmp/warn.o" "$tmp/quiet.o"
}
check declaration-after-statement 'int f(int n) { ++n; int v = n; return v; }'
check empty-body 'void f(int n) { if (n); }'
check ignored-qualifiers 'const int f(void) { return 1; }'
check init-self 'int f(void) { int a = a; return a; }'
check logical-op 'int f(int x) { return x && x; }'
check packed-not-aligned 'struct __attribute__((aligned(8))) a { int x; }; struct __attribute__((packed)) b { char x; struct a a; }; struct b test;'
check pointer-arith 'void *f(void *ptr) { return ptr + 2; }'
check shift-overflow 'int f(void) { return 5 << 30; }'
check strict-prototypes 'int f();'
check unused-but-set-parameter 'int f(int n) { n = 2; return 1; }'
check vla 'int f(int n) { int a[n]; a[0]=2; return a[0]; }'
check write-strings 'char *f(void) { char *s = "abc"; return s; }'
echo 'int f(void) { return 1 << 31; }' >"$tmp/t.c"
"${target[@]}" -Werror=shift-overflow=1 -c "$tmp/t.c" -o "$tmp/base.o"
"${target[@]}" -Werror=shift-overflow=2 -Wno-error=shift-overflow -c "$tmp/t.c" -o "$tmp/level.o" 2>"$tmp/err"
grep -F -- '[-Wshift-overflow]' "$tmp/err"
cmp "$tmp/base.o" "$tmp/level.o"
cat >"$tmp/clean.c" <<'SRC'
const char *f(int a, int b) {
    const char *s = "abc";
    a = b + 1;
    if (a && b) {
        unsigned u = 1u << 31;
        return u ? s : "xyz";
    }
    return "abc";
}
SRC
"${target[@]}" -Werror=shift-overflow=2 -Werror=write-strings -Werror=unused-but-set-parameter \
    -Werror=declaration-after-statement -Werror=logical-op -c "$tmp/clean.c" -o "$tmp/clean.o"

# Both predefined names and ordinary string literals are arrays of plain
# char, whose signedness follows the target and the command-line override.
cat >"$tmp/string.c" <<'SRC'
const char *which(int n) {
    if (n) return __func__;
    return "plain";
}
SRC
for option in -funsigned-char -fsigned-char; do
    "${target[@]}" "$option" -Werror=pointer-sign -c "$tmp/string.c" -o "$tmp/string.o"
done

check absolute-value 'extern int abs(int); int f(unsigned v) { return abs(v); }'
check absolute-value 'extern int abs(int); int f(long v) { return abs(v); }'
check absolute-value 'extern double fabs(double); double f(int v) { return fabs(v); }'
check microsoft-enum-forward-reference 'enum tag; enum tag { value }; int use(void) { return value; }'
cat >"$tmp/abs.c" <<'SRC'
enum tag { first, last };
enum tag *entry;
extern int abs(int);
extern long labs(long);
extern double fabs(double);
double magnitude(int x, long y, double z) { return abs(x) + labs(y) + fabs(z); }
SRC
"${target[@]}" -Werror=microsoft-enum-forward-reference -Werror=absolute-value \
    -c "$tmp/abs.c" -o "$tmp/abs.o"
