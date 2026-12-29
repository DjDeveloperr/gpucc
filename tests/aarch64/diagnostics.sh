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
reject pointer-arith 'void *f(void *p) { return p+2; }'
reject pointer-arith 'void *f(void *p, long n) { return n+p; }'
reject pointer-arith 'void *f(void *p) { p++; return p; }'
reject pointer-arith 'long f(void *p, void *q) { return p-q; }'
reject pointer-arith 'void f(void (*p)(void)) { ++p; }'
reject pointer-arith 'long f(void) { return sizeof(void); }'
echo 'char *f(char *p) { return p+2; }' >"$tmp/t.c"
"${target[@]}" -Werror=pointer-arith -c "$tmp/t.c" -o "$tmp/ok.o"
for option in -Werror -Werror=unimplemented -Werror=return-type; do
    echo 'int main(void) { }' >"$tmp/t.c"
    if "${target[@]}" -ffreestanding "$option" -c "$tmp/t.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        exit 1
    fi
    grep -F -- "$option" "$tmp/err"
    test ! -e "$tmp/bad.o"
done
reject int-conversion 'int *f(int x) { return x; }'
reject int-conversion 'long f(int *p) { return p; }'
reject int-conversion 'void take(int *); void f(void) { take(7); }'
reject int-conversion 'void f(int x) { int *p = x; }'
reject incompatible-pointer-types 'float *f(int *p) { return p; }'
reject incompatible-pointer-types 'void take(int *); void f(short *p) { take(p); }'
reject incompatible-pointer-types 'void f(double *d) { int *p; p = d; }'
reject incompatible-pointer-types 'void f(int **p) { void **v = p; }'
cat >"$tmp/valid.c" <<'C'
extern void sink(int *);
void test(int *p, void *v) {
    int *q = v;
    void *w = p;
    _Bool b = p;
    long n = (long)p;
    int *r = 0;
    sink(0);
    sink((int *)n);
    sink(v);
}
C
"${target[@]}" -Werror=int-conversion -Werror=incompatible-pointer-types -c "$tmp/valid.c" -o "$tmp/valid.o"
reject implicit-int 'f(void) { return 1; }'
reject implicit-int 'static value = 1;'
reject ignored-qualifiers 'const int f(void) { return 42; }'
reject ignored-qualifiers 'int *const f(void) { return 0; }'
echo 'struct { int member; } object; const int *f(void) { return 0; } unsigned g(void) { return 1; }' >"$tmp/t.c"
"${target[@]}" -Werror=implicit-int -Werror=ignored-qualifiers -c "$tmp/t.c" -o "$tmp/ok.o"
driver_reject() {
    local name=$1
    shift
    if "${target[@]}" "$@" "-Werror=$name" -c "$tmp/t.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        exit 1
    fi
    grep -F -- "[-Werror=$name]" "$tmp/err"
    test ! -e "$tmp/bad.o"
}
driver_reject unknown-warning-option -Wno-unknown-gpucc-test
driver_reject unused-command-line-argument -Wl,--as-needed
driver_reject option-ignored -MP
driver_reject ignored-optimization-argument -O0 -mtune=cortex-x3
"${target[@]}" -Werror=option-ignored -MP -MMD -MF "$tmp/t.d" \
    -Werror=unused-command-line-argument -pthread -Werror=unknown-warning-option -Wno-vla \
    -Werror=ignored-optimization-argument -O2 -mtune=cortex-x3 -c "$tmp/t.c" -o "$tmp/ok.o"
test -s "$tmp/t.d"
printf_decl='extern int printf(const char *, ...);'
reject format "$printf_decl"' void f(void) { printf("%s", 12); }'
reject format "$printf_decl"' void f(void) { printf("%ld", 1); }'
reject format "$printf_decl"' void f(void) { printf("%.*f", 2); }'
reject format "$printf_decl"' void f(void) { printf("%%", 2); }'
reject format 'extern int snprintf(char *,unsigned long,const char *,...); int f(char *p) { return snprintf(p,20,"%d",p); }'
echo "$printf_decl"' int f(float x) { return printf("%% %ld %zu %s %.*f", 1L, sizeof(int), "ok", 2, x); }' >"$tmp/t.c"
"${target[@]}" -Werror=format -c "$tmp/t.c" -o "$tmp/ok.o"
reject sizeof-array-div 'long f(void) { int a[4]; return sizeof(a)/sizeof(long); }'
reject implicit-fallthrough 'int f(int n) { switch(n) { case 1: ++n; case 2: return 3; } return 0; }'
cat >"$tmp/cases.c" <<'SRC'
int f(int n) {
    int a[4];
    switch (n) {
    case 1:
    case 2: ++n; __attribute__((fallthrough));
    case 3: return sizeof(a)/sizeof(a[0]);
    case 4: break;
    default: return 0;
    }
    return 1;
}
SRC
"${target[@]}" -Werror=implicit-fallthrough -Werror=sizeof-array-div -c "$tmp/cases.c" -o "$tmp/ok.o"
echo 'ARM64 diagnostics passed'
