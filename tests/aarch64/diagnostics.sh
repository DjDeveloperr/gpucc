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
reject return-type 'int f(int x) { while (1) { if (x) break; return 1; } }'
reject return-type 'int f(int x) { for (; 1 ;) { if (x) break; return 1; } }'
reject return-type 'int f(int x) { do { if (x) break; return 1; } while (1); }'
reject return-type 'int f(int x) { while (1 && x) return 1; }'
reject return-type 'int f(void) { while (0) return 1; }'
reject return-type 'enum { forever=0 }; int f(void) { while (forever) return 1; }'
reject return-type 'enum { forever=1 }; int f(int forever) { while (forever) return 1; }'
reject return-type 'enum { forever=1 }; int f(int x) { while (forever) { if (x) break; return 1; } }'
cat >"$tmp/loops.c" <<'SRC'
enum { forever=1 };
int e(int n) { while (forever) { switch (n--) { case 0: return n; default: break; } } }
int g(int n) { enum { more=2 }; for (; more ;) { if (!n--) return n; } }
int a(int n) { while (1) { if (n-- > 0) continue; return n; } }
int b(int n) { for (int i=0; 1; ++i) { if (i==n) return i+3; } }
int c(int n) { do { if (!n--) return n; } while (1); }
int d(int n) { while (1) { if (!n--) break; } return n; }
int main(void) {
    return a(9)!=-1 || b(7)!=10 || c(3)!=-1 || d(6)!=-1 || e(5)!=-1 || g(4)!=-1;
}
SRC
"${target[@]}" -O2 -Werror=return-type -static "$tmp/loops.c" -o "$tmp/loops"
timeout 10 qemu-aarch64-static "$tmp/loops"
reject implicit-fallthrough 'int f(int x,int y) { switch(x) { case 1: switch(y) { case 2: return 1; } default: return 2; } }'
reject implicit-fallthrough 'int f(int x,int y) { switch(x) { case 1: switch(y) { case 2: break; default: return 1; } default: return 2; } }'
cat >"$tmp/exhaustive.c" <<'SRC'
int mixed(int x) {
    if (x) ++x;
    else if (1) return 9;
    return x;
}
int select_value(int x,int y) {
    switch (x) {
    case 1:
        if (y < 0)
            switch (y) { case -1: return 1; default: return 2; }
        else if (y == 0)
            return 3;
        else
            switch (y) { case 1: return 4; default: return 5; }
    default:
        return 0;
    }
}
int main(void) {
    return mixed(3)!=4 || mixed(0)!=9 || select_value(1,-1)!=1 || select_value(1,-2)!=2 || select_value(1,0)!=3 ||
           select_value(1,1)!=4 || select_value(1,2)!=5 || select_value(0,2)!=0;
}
SRC
"${target[@]}" -O2 -Werror=return-type -Werror=implicit-fallthrough -static \
    "$tmp/exhaustive.c" -o "$tmp/exhaustive"
qemu-aarch64-static "$tmp/exhaustive"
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
reject missing-declarations 'int f(int v) { return v; }'
reject format-security 'extern int printf(const char *, ...); int f(const char *s) { return printf(s); }'
cat >"$tmp/w.c" <<'SRC'
extern int printf(const char *, ...);
int warn(const char *s, int x) {
    volatile char buf[4096];
    buf[0] = 7;
    switch (x) {
        case 1: ++x;
        case 2: return printf(s);
        default: return printf("%s", x) + buf[0];
    }
}
SRC
warn=(-Wframe-larger-than=2048 -Wformat-security -Wimplicit-fallthrough -Wformat
      -Wmissing-prototypes -Wmissing-declarations -Wmissing-include-dirs)
"${target[@]}" -O2 -c "$tmp/w.c" -o "$tmp/plain.o"
"${target[@]}" -O2 -Werror=unknown-warning-option -I"$tmp/missing" "${warn[@]}" \
    -c "$tmp/w.c" -o "$tmp/warn.o" 2>"$tmp/warnings"
cmp "$tmp/plain.o" "$tmp/warn.o"
for option in "${warn[@]}"; do
    grep -F -- "[$option]" "$tmp/warnings"
done
size=$(sed -n 's/.*stack frame of \([0-9]*\) bytes.*/\1/p' "$tmp/warnings")
test "$size" -ge 4112
"${target[@]}" -O2 -Wframe-larger-than="$size" -Werror=format-security -Wno-format-security \
    -Wno-error=missing-prototypes -c "$tmp/w.c" -o "$tmp/equal.o" 2>"$tmp/quiet"
if grep -F -- '[-W' "$tmp/quiet"; then exit 1; fi
"${target[@]}" -O2 -Werror=frame-larger-than="$((size-1))" -Wno-error=frame-larger-than \
    -c "$tmp/w.c" -o "$tmp/demote.o" 2>"$tmp/demote"
grep -F -- "[-Wframe-larger-than=$((size-1))]" "$tmp/demote"
for opt in -Werror=frame-larger-than=2048 -Werror=missing-include-dirs \
           -Wframe-larger-than=-1 -Wframe-larger-than=4294967296 -Wframe-larger-than=; do
    if "${target[@]}" -O2 "$opt" -I"$tmp/missing" -c "$tmp/w.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        exit 1
    fi
    grep -F -- "$opt" "$tmp/err"
    test ! -e "$tmp/bad.o"
done
cat >"$tmp/dispatch.c" <<'SRC'
#include <math.h>
int dispatch(float x, int n) {
    switch (n) {
    case 1: return !!signbit(x);
    case 2: return !!__builtin_signbitl((double)x);
    default: do { __builtin_unreachable(); } while (0);
    }
}
SRC
"${target[@]}" -O2 -Werror=implicit-function-declaration -Werror=return-type \
    -c "$tmp/dispatch.c" -o "$tmp/dispatch.o"
test -z "$(aarch64-linux-gnu-nm -u "$tmp/dispatch.o")"
reject return-type 'int f(int n) { if (n) __builtin_unreachable(); }'
reject undef $'#if ABSENT_FLAG\nint fallback;\n#endif'
reject undef $'#if 0\n#elif !MISSING\nint fallback;\n#endif'
reject undef $'#define FLAG 1\n#undef FLAG\n#if FLAG\n#endif'
cat >"$tmp/conditions.c" <<'SRC'
#define YES 1
#define NO 0
#if defined(ABSENT) && ABSENT
#error short circuit failed
#endif
#if YES || OTHER
int present;
#elif INACTIVE
#error skipped elif
#endif
#if NO
#if HIDDEN
#endif
#endif
#ifndef OPTIONAL
int fallback;
#endif
SRC
"${target[@]}" -Werror=undef -c "$tmp/conditions.c" -o "$tmp/conditions.o"
echo '#if OTHER' >"$tmp/options.h"
echo '#endif' >>"$tmp/options.h"
"${target[@]}" -Wundef -include "$tmp/options.h" -E -P "$tmp/conditions.c" >"$tmp/out" 2>"$tmp/err"
grep -F -- '[-Wundef]' "$tmp/err" | grep -F -- 'options.h:1:'
grep -F 'int present;' "$tmp/out"
"${target[@]}" -Werror=undef -Wno-undef -include "$tmp/options.h" -c "$tmp/conditions.c" -o "$tmp/disabled.o"
cmp "$tmp/conditions.o" "$tmp/disabled.o"
reject old-style-definition 'int f() { return 0; }'
reject unused-function 'static int gone(void) { return 0; } int f(void) { return 1; }'
reject unused-function 'static int gone(void) { return 1; } struct ops { int (*gone)(void); }; int f(struct ops *p) { return p->gone(); }'
cat >"$tmp/header.c" <<'SRC'
static int read_value(int v) { return v + 1; }
static int callback(int v) { return v * 2; }
static int handler(int v) { return v - 1; }
extern int register_handler(int, int (*)(int), int);
static inline int subscribe(int x) { return register_handler(x, handler, 1); }
static inline int wrapper(int x) { return read_value(x); }
static inline int (*get_callback(void))(int) { return &callback; }
int exported(void) { return 4; }
SRC
"${target[@]}" -O2 -Werror=unused-function -c "$tmp/header.c" -o "$tmp/header.o"
"${target[@]}" -O2 -Wno-unused-function -c "$tmp/header.c" -o "$tmp/quiet.o"
cmp "$tmp/header.o" "$tmp/quiet.o"
reject misleading-indentation $'int f(int x) {\n if (x)\n    ++x;\n    ++x;\n return x;\n}'
reject misleading-indentation $'int f(int x) {\n while (x)\n\t--x;\n        ++x;\n return x;\n}'
cat >"$tmp/indent.c" <<'SRC'
static int helper(int x) { return x + 1; }
int f(int x) {
    if (x)
        x = helper(x);
    else
        x = 2;
    for (int i=0; i<x; ++i) {
        --x;
    }
    return x;
}
SRC
"${target[@]}" -Werror=old-style-definition -Werror=unused-function -Werror=misleading-indentation \
    -O2 -c "$tmp/indent.c" -o "$tmp/indent.o"
driver_reject option-ignored -fdiagnostics-color=invalid
for mode in always never auto; do
    "${target[@]}" -Werror=option-ignored -fdiagnostics-color=always "-fdiagnostics-color=$mode" \
        -Wmissing-prototypes -c "$tmp/indent.c" -o "$tmp/$mode.o" 2>"$tmp/$mode.log"
    grep -F '[-Wmissing-prototypes]' "$tmp/$mode.log"
done
grep -F $'\033[1;35mwarning\033[0m' "$tmp/always.log"
if grep -F $'\033' "$tmp/never.log" "$tmp/auto.log"; then exit 1; fi
cmp "$tmp/always.o" "$tmp/never.o"
cat >"$tmp/inline.c" <<'SRC'
static inline int leaf(int n) {
    asm volatile("" :: "i"(n));
    return undeclared(n);
}
static inline int wrapper(int n) {
    asm volatile("" :: "i"(n));
    return leaf(n);
}
int caller(void) { return wrapper(2); }
SRC
for mode in show hide; do
    flags=(-fdiagnostics-show-inlining-chain)
    if [[ $mode == hide ]]; then flags+=(-fno-diagnostics-show-inlining-chain); fi
    if "${target[@]}" -fno-PIE -O2 -Werror=implicit-function-declaration -Werror=option-ignored \
        "${flags[@]}" -c "$tmp/inline.c" -o "$tmp/bad.o" 2>"$tmp/$mode.log"; then exit 1; fi
    grep -F '[-Werror=implicit-function-declaration]' "$tmp/$mode.log"
done
grep -F 'in leaf (TU' "$tmp/show.log"
grep -F 'inlined into wrapper' "$tmp/show.log"
grep -F 'inlined into caller' "$tmp/show.log"
grep -F 'in caller (TU' "$tmp/hide.log"
if grep -F 'inlined into' "$tmp/hide.log"; then exit 1; fi
reject type-limits 'int f(unsigned x) { return x<0; }'
reject tautological-constant-out-of-range-compare 'int f(unsigned char c) { return c==256; }'
reject shift-negative-value 'int f(int n) { return -1 << n; }'
reject unterminated-string-initialization 'int f(void) { char b[3]="abc"; return b[0]; }'
echo 'int f(unsigned char c, int x) { char b[4]="abc"; return (1 << x) + (c==255) + (c<1) + b[0]; }' >"$tmp/range.c"
"${target[@]}" -Werror=type-limits -Werror=tautological-constant-out-of-range-compare \
    -Werror=shift-negative-value -Werror=unterminated-string-initialization \
    -c "$tmp/range.c" -o "$tmp/range.o"
reject format-overflow 'int sprintf(char*,const char*,...); int f(void) { char b[4]; return sprintf(b, "ABCD"); }'
reject format-truncation 'int snprintf(char*,unsigned long,const char*,...); int f(char *b) { return snprintf(b,4,"%04u",1); }'
reject nonnull-compare '__attribute__((nonnull(1))) int f(int *p, int *q) { return p==0; }'
reject maybe-uninitialized 'int f(int x) { int v; if (x) v=1; return v; }'
reject override-init 'int f(void) { int v[4]={[2]=1,[2]=2}; return v[2]; }'
reject override-init 'struct S { int x, y; }; int f(void) { struct S s={.x=1,.x=2}; return s.x; }'
reject c2x-extensions 'struct S { int x; }; int f(void) { struct S s={}; return s.x; }'
cat >"$tmp/bounds.c" <<'SRC'
int snprintf(char*,unsigned long,const char*,...);
int sprintf(char*,const char*,...);
__attribute__((nonnull(1))) int f(int *p, int *q) {
    char b[4];
    int v[4]={[0]=1,[2]=2};
    int x;
    if (*p) x=1;
    else x=2;
    return sprintf(b,"A%%B") + snprintf(b,4,"%03u",1) + snprintf(b,0,"long") + (q==0) + v[2] + x;
}
SRC
"${target[@]}" -Werror=format-overflow -Werror=format-truncation -Werror=nonnull-compare \
    -Werror=maybe-uninitialized -Werror=override-init -Werror=c2x-extensions -Werror=unknown-warning-option \
    -c "$tmp/bounds.c" -o "$tmp/bounds.o"
reject missing-field-initializers 'struct S { int x, y; }; int f(void) { struct S s={1}; return s.y; }'
reject pointer-to-enum-cast 'enum E { A }; enum E f(void *p) { return (enum E)p; }'
reject sign-compare 'int f(int x, unsigned y) { return x<y; }'
reject unknown-pragmas $'#pragma vendor_test\nint f(void) { return 0; }'
cat >"$tmp/groups.c" <<'SRC'
#pragma vendor_test
struct S { int x, y; };
int f(int x, unsigned y) {
    int unused=1;
    struct S s={x};
    return s.x < y;
}
SRC
"${target[@]}" -O2 -c "$tmp/groups.c" -o "$tmp/plain.o"
"${target[@]}" -O2 -Werror=unknown-warning-option -Werror -Wno-error -Wall -Wextra -Wunused -c "$tmp/groups.c" \
    -o "$tmp/groups.o" 2>"$tmp/warn"
for name in unused-variable unknown-pragmas missing-field-initializers sign-compare; do
    grep -F -- "[-W$name]" "$tmp/warn"
done
cmp "$tmp/plain.o" "$tmp/groups.o"
"${target[@]}" -O2 -Wno-unused -Wno-unknown-pragmas -Werror=all -Wno-sign-compare \
    -Wno-missing-field-initializers -Werror=extra -c "$tmp/groups.c" -o "$tmp/groups.o"
cmp "$tmp/plain.o" "$tmp/groups.o"
cat >"$tmp/allowed.c" <<'SRC'
#if 0
#pragma vendor_test
#endif
#pragma GCC diagnostic push
struct S { int x, y; };
int f(long x, unsigned y) {
    struct S a={0}, b={.x=1};
    return x < y || y < 1 || a.x || b.y;
}
#pragma GCC diagnostic pop
SRC
"${target[@]}" -Werror=unknown-pragmas -Werror=sign-compare -Werror=missing-field-initializers \
    -c "$tmp/allowed.c" -o "$tmp/allowed.o"
echo 'int from_header(void);' >"$tmp/foreign.h"
echo 'foreign PCH' >"$tmp/foreign.h.gch"
echo '#include "foreign.h"' >"$tmp/pch.c"
if "${target[@]}" -Werror=invalid-pch -c "$tmp/pch.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
grep -F '[-Werror=invalid-pch]' "$tmp/err"
test ! -e "$tmp/bad.o"
"${target[@]}" -Wall -Werror=invalid-pch -Wno-error=invalid-pch -c "$tmp/pch.c" \
    -o "$tmp/pch.o" 2>"$tmp/warn"
grep -F '[-Winvalid-pch]' "$tmp/warn"
reject enum-conversion 'enum A { A0 }; enum B { B0 }; enum A f(enum B b) { return b; }'
reject pointer-sign 'unsigned int *f(int *p) { return p; }'
reject cast-function-type 'typedef int (*callback)(double); callback f(int (*p)(int)) { return (callback)p; }'
reject cast-function-type 'typedef void (*callback)(int); callback f(int (*p)(int)) { return (callback)p; }'
cat >"$tmp/conversions.c" <<'SRC'
enum A { A0 }; enum B { B0 };
enum A f(enum B b) { return (enum A)b; }
enum A g(enum A a) { return a; }
unsigned int *convert(int *p) { return (unsigned int *)p; }
typedef void (*any)(void);
typedef unsigned (*callback)(void *);
any generic(int (*p)(double)) { return (any)p; }
callback typed(int (*p)(int *)) { return (callback)p; }
SRC
"${target[@]}" -Werror=unknown-warning-option -Werror=enum-conversion -Werror=pointer-sign \
    -Werror=cast-function-type -c "$tmp/conversions.c" -o "$tmp/conversions.o"
reject unused-variable 'int f(void) { int i=42; return 0; }'
reject unused-variable 'int f(int x) { if (x) { int i; } return 0; }'
reject unused-but-set-variable 'int f(void) { int x; x=3; return 0; }'
reject unused-parameter 'int f(int x, int y) { return y; }'
cat >"$tmp/uses.c" <<'SRC'
int f(int x, int y) {
    int first = x;
    int second;
    second = y;
    if (first) {
        int result = first + second;
        return result;
    }
    return 0;
}
int g(int x __attribute__((unused))) { return 1; }
SRC
"${target[@]}" -Werror=unused-variable -Werror=unused-but-set-variable -Werror=unused-parameter \
    -Werror=unknown-warning-option -c "$tmp/uses.c" -o "$tmp/uses.o"
cat >"$tmp/attribute.c" <<'SRC'
#if __has_attribute(__copy__)
#error unexpected support
#endif
#if !__has_attribute(__aligned__) || !__has_attribute(section)
#error missing support
#endif
#define __has_attribute(x) 0
#if __has_attribute(weak)
#error explicit override lost
#endif
int x;
SRC
"${target[@]}" -Werror=undef -c "$tmp/attribute.c" -o "$tmp/attribute.o"
reject enum-enum-conversion 'enum A { A0 }; enum B { B0 }; int f(enum A a,enum B b) { return a | b; }'
reject enum-compare-conditional 'enum A { A0 }; enum B { B0 }; int f(enum A a,enum B b,int c) { return c ? a : b; }'
reject address-of-packed-member 'struct __attribute__((packed)) S { char c; int x; }; int *f(struct S *s) { return &s->x; }'
reject frame-address 'void *f(void) { return __builtin_return_address(1); }'
reject default-const-init-unsafe 'int f(void) { const int v; return 0; }'
reject gnu 'int f(int x) { return x ?: 3; }'
reject microsoft-anon-tag 'struct A { int a; }; struct B { struct A; };'
reject unused-const-variable 'static const int gone = 42;'
echo 'static const int from_header = 42;' >"$tmp/constant.h"
echo '#include "constant.h"' >"$tmp/header-constant.c"
"${target[@]}" -Werror=unused-const-variable=1 -Wall -c "$tmp/header-constant.c" -o "$tmp/constant.o"
if "${target[@]}" -Werror=unused-const-variable=2 -c "$tmp/header-constant.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
    exit 1
fi
grep -F -- '[-Werror=unused-const-variable]' "$tmp/err"
test ! -e "$tmp/bad.o"
reject unaligned-access 'struct A { int a; }; struct __attribute__((packed)) B { char c; struct A a; };'
reject trigraphs 'const char *s = "??=";'
reject format-overflow-non-kprintf 'int sprintf(char*,const char*,...); int f(void *p) { char b[2]; return sprintf(b,"%pK",p); }'
reject format-truncation-non-kprintf 'int snprintf(char*,unsigned long,const char*,...); int f(char *p) { return snprintf(p,2,"%pI4",p); }'
reject missing-format-attribute 'int vprintf(const char*,__builtin_va_list); int f(const char *s,...) { __builtin_va_list v; __builtin_va_start(v,s); return vprintf(s,v); }'
reject psabi 'struct S { float x; int :0; float y; }; float f(struct S s) { return s.y; }'
cat >"$tmp/specific.c" <<'SRC'
struct A { int a; };
struct B { struct A named; };
static const int used = 7;
struct P { char c; int i; };
int *address(struct P *p) { return &p->i; }
void *caller(void) { return __builtin_frame_address(0); }
int read_value(void) { const int v = 4; return v + used; }
enum X { A }; enum Y { B };
int mask(enum X a, enum Y b) { return a | b; }
int sprintf(char*,const char*,...);
int f(void *p) { char b[2]; return sprintf(b,"%pK",p); }
SRC
"${target[@]}" -Werror=unknown-warning-option -Werror=frame-address -Werror=unused-const-variable \
    -Werror=gnu -Werror=microsoft-anon-tag -Werror=unaligned-access -Werror=default-const-init-unsafe \
    -Werror=address-of-packed-member -Wno-enum-enum-conversion -Werror=enum-conversion \
    -Wno-format-overflow-non-kprintf -Werror=format-overflow -Werror=trigraphs \
    -Werror=psabi -Werror=missing-format-attribute -c "$tmp/specific.c" -o "$tmp/specific.o"
echo 'const char *p="??!";' >"$tmp/tri.h"
echo '#include "tri.h"' >"$tmp/tri.c"
if "${target[@]}" -Werror=trigraphs -E -P "$tmp/tri.c" >"$tmp/tri.out" 2>"$tmp/err"; then exit 1; fi
grep -F '[-Werror=trigraphs]' "$tmp/err"
"${target[@]}" -Werror=trigraphs -Wno-trigraphs -E -P "$tmp/tri.c" | grep -F '??!'
echo 'ARM64 diagnostics passed'
