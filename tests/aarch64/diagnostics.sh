#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
reject() {
    local name=$1
    echo "$2" >"$tmp/t.c"
    if "${target[@]}" "-Werror=$name" -O2 -c "$tmp/t.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "expected -Werror=$name to reject $2" >&2
        exit 1
    fi
    grep -F -- "[-Werror=$name]" "$tmp/err"
    test ! -e "$tmp/bad.o"
}
reject implicit-function-declaration 'int f(void) { return undeclared(17); }'
reject implicit-function-declaration 'int f(void) { return late(17); } int late(int v) { return v; }'
reject missing-prototypes 'int f(int v) { return v; }'
reject return-type 'int f(void) { return; }'
reject return-type 'void f(void) { return 2; }'
reject return-type 'int f(int x) { if (x) return 1; }'
reject vla 'int f(int n) { int data[n]; data[0]=1; return data[0]; }'
cat >"$tmp/good.c" <<'SRC'
int choose(int x);
static int neg(int x) { return -x; }
int choose(int x) {
    if (x > 0) return x;
    else return neg(x);
}
int main(void) {
    int a[sizeof(int)];
    a[0] = choose(-11);
    if (a[0]!=11) return 1;
}
SRC
flags=(-Werror=implicit-function-declaration -Werror=missing-prototypes -Werror=return-type -Werror=vla)
"${target[@]}" "${flags[@]}" -O2 -static "$tmp/good.c" -o "$tmp/good"
qemu-aarch64-static "$tmp/good"
echo 'int f(int x) { return x; }' >"$tmp/t.c"
"${target[@]}" "${flags[@]}" -Wno-error=missing-prototypes -c "$tmp/t.c" -o "$tmp/ok.o"
if "${target[@]}" -Wno-error=missing-prototypes "${flags[@]}" -c "$tmp/t.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
    exit 1
fi
grep -F -- '[-Werror=missing-prototypes]' "$tmp/err"
reject date-time 'const char *date = __DATE__;'
reject date-time 'const char *time = __TIME__;'
reject date-time 'const char *stamp = __TIMESTAMP__;'
reject date-time $'#define NOW __TIME__\nconst char *time = NOW;'
cat >"$tmp/clock.c" <<'SRC'
#if 0
const char *unused = __TIME__;
#endif
#define STRINGIFY(x) #x
const char *name = STRINGIFY(__DATE__);
const char *literal = "__TIME__";
#undef __DATE__
#define __DATE__ "fixed"
const char *fixed = __DATE__;
SRC
"${target[@]}" -Werror=date-time -c "$tmp/clock.c" -o "$tmp/clock.o"
cat >"$tmp/redirect.c" <<'SRC'
#define QUOTE(x) #x
#define STR(x) QUOTE(x)
extern int redirected(void) __asm__(STR(__USER_LABEL_PREFIX__) "actual");
int probe(void) { return redirected(); }
SRC
"${target[@]}" -O2 -c "$tmp/redirect.c" -o "$tmp/redirect.o"
aarch64-linux-gnu-nm -u "$tmp/redirect.o" | grep -E ' U actual$'
reject strict-prototypes 'int f();'
reject strict-prototypes 'int f() { return 0; }'
reject empty-body 'void f(int x) { if (x); }'
reject empty-body 'void f(int x) { if (x) return; else ; }'
echo 'int f(void); int f(void) { if (0); else return 2; return 0; }' >"$tmp/t.c"
"${target[@]}" -Werror=strict-prototypes -Werror=empty-body -c "$tmp/t.c" -o "$tmp/ok.o"
