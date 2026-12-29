#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
cc=${GPUCC:-./build/gpucc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "$cc" --target=aarch64-linux-gnu )
"${target[@]}" -c tests/aarch64/scalar.c -o "$tmp/scalar.o"
aarch64-linux-gnu-readelf -h "$tmp/scalar.o" | grep 'Machine:.*AArch64'
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/check.c "$tmp/scalar.o" -o "$tmp/check"
qemu-aarch64-static "$tmp/check"
echo 'int main(void) { return (char)255 != -1; }' > "$tmp/link.c"
"${target[@]}" -fsigned-char -static "$tmp/link.c" -o "$tmp/link"
qemu-aarch64-static "$tmp/link"
for code in 'long double f(int x, ...) { __builtin_va_list ap; __builtin_va_start(ap, x); return __builtin_va_arg(ap, long double); }' \
            '__asm__("nop");' \
            'void f(void) { __asm__ volatile("invalid_insn"); }' \
            'void f(long p) { asm("bl fn" :: "r"(p) : "x30","memory"); }' \
            'void f(long p) { register long v asm("x19")=p; asm("bl fn" :: "r"(v) : "memory"); }' \
            'void f(long p) { register long v asm("x19")=p; asm("bl .Lmissing" :: "r"(v) : "x30","memory"); }' \
            'void f(long p) { register long v asm("x19")=p; asm("bl fn; nop" :: "r"(v) : "x30","memory"); }' \
            'void f(long p) { register long v asm("x19")=p; asm("bl fn" :: "r"(v) : "x19","x30","memory"); }' \
            'union S { float i; }; int f(union S s) { return s.i; }' \
            'long double f(long double d) { return d; }'; do
    echo "$code" > "$tmp/bad.c"
    if "${target[@]}" -c "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "unexpected success: $code" >&2
        exit 1
    fi
    grep 'gpucc: AArch64: unsupported' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
# Declarations common in AArch64 math headers must not become BSS symbols.
for src in a b; do
    cat >"$tmp/$src.c" <<'SRC'
typedef __Float32x4_t __f32x4_t;
typedef __Float64x2_t __f64x2_t;
typedef __SVFloat32_t __sv_f32_t;
typedef __SVFloat64_t __sv_f64_t;
typedef __SVBool_t __sv_bool_t;
typedef _Float128 _Float128_t;
SRC
done
echo 'int answer(void) { return 42; }' >> "$tmp/a.c"
echo 'extern int answer(void); int main(void) { return answer() != 42; }' >> "$tmp/b.c"
"${target[@]}" -static "$tmp/a.c" "$tmp/b.c" -o "$tmp/multi"
qemu-aarch64-static "$tmp/multi"
echo 'float f(float a) { return a+1; }' > "$tmp/fp.c"
if "${target[@]}" -mgeneral-regs-only -c "$tmp/fp.c" -o "$tmp/fp.o" 2>"$tmp/err"; then
    exit 1
fi
grep 'floating point with -mgeneral-regs-only' "$tmp/err"
test ! -e "$tmp/fp.o"
"${target[@]}" -c tests/aarch64/mixed.c -o "$tmp/mixed.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/mixed-check.c "$tmp/mixed.o" -o "$tmp/mixed"
qemu-aarch64-static "$tmp/mixed"
"${target[@]}" -mgeneral-regs-only -c tests/aarch64/overflow.c -o "$tmp/overflow.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/overflow-check.c "$tmp/overflow.o" -o "$tmp/overflow"
qemu-aarch64-static "$tmp/overflow"
"${target[@]}" -O2 -fno-PIE -mgeneral-regs-only -fno-strict-overflow \
    -c tests/aarch64/wrap-conditions.c -o "$tmp/wrap-conditions.o"
aarch64-linux-gnu-gcc -static "$tmp/wrap-conditions.o" -o "$tmp/wrap-conditions"
qemu-aarch64-static "$tmp/wrap-conditions"
"${target[@]}" -mgeneral-regs-only -falign-functions=8 -mbranch-protection=pac-ret \
    -fpatchable-function-entry=4,2 -fvisibility=hidden -c tests/aarch64/flags.c -o "$tmp/flags.o"
aarch64-linux-gnu-readelf -n "$tmp/flags.o" | grep 'AArch64 feature: PAC'
aarch64-linux-gnu-readelf -Ws "$tmp/flags.o" >"$tmp/syms"
grep 'GLOBAL.*HIDDEN.*leaf$' "$tmp/syms"
grep 'GLOBAL.*HIDDEN.*variable$' "$tmp/syms"
grep 'GLOBAL.*DEFAULT.*UND.*callback$' "$tmp/syms"
aarch64-linux-gnu-readelf -Wr "$tmp/flags.o" >"$tmp/relocs"
test "$(grep -Ec 'R_AARCH64_ABS64.*\.(init\.)?text \+' "$tmp/relocs")" = 3
aarch64-linux-gnu-objdump -d "$tmp/flags.o" >"$tmp/asm"
test "$(grep -c 'paciasp' "$tmp/asm")" = 1
test "$(grep -c 'autiasp' "$tmp/asm")" = 1
aarch64-linux-gnu-gcc -static tests/aarch64/flags-check.c "$tmp/flags.o" -o "$tmp/flags"
qemu-aarch64-static -cpu max "$tmp/flags"
"${target[@]}" -fvisibility=hidden -ffunction-sections -fdata-sections -c \
    tests/aarch64/sections.c -o "$tmp/sections.o"
aarch64-linux-gnu-readelf -WS "$tmp/sections.o" >"$tmp/section-names"
for name in .text.exported .text.unused .data.value .data.pointer .rela.data.pointer .rodata.lookup .bss.zero .init.text; do
    grep -F " $name " "$tmp/section-names"
done
aarch64-linux-gnu-readelf -Ws "$tmp/sections.o" | grep 'GLOBAL.*DEFAULT.*exported$'
aarch64-linux-gnu-gcc -Wl,--gc-sections -static tests/aarch64/sections-check.c "$tmp/sections.o" -o "$tmp/sections"
qemu-aarch64-static "$tmp/sections"
aarch64-linux-gnu-nm "$tmp/sections" >"$tmp/nm"
! grep -E ' [tT] unused$' "$tmp/nm"
for opt in -funknown-codegen -mfake-target -O9 -std=c++23 -flto=6 -ffat-lto-objects -mbranch-protection=invalid -mbig-endian; do
    if "${target[@]}" "$opt" -c tests/aarch64/sections.c -o "$tmp/reject.o" 2>"$tmp/err"; then
        exit 1
    fi
    grep 'unsupported option' "$tmp/err"
    test ! -e "$tmp/reject.o"
done
# The executable must be able to interpose a default-visibility definition
# inside the DSO, even with hidden visibility for the other symbols.
cat >"$tmp/pic.c" <<'SRC'
#if __PIC__ == 2 && __pic__ == 2
__attribute__((visibility("default"))) int replaceable = 3;
int private_value = 11;
__attribute__((visibility("default"))) int sum(void) {
    return replaceable + private_value;
}
#endif
SRC
cat >"$tmp/interpose.c" <<'SRC'
extern int sum(void);
int replaceable = 8;
int main(void) { return sum() != 19; }
SRC
"${target[@]}" -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections \
    -c "$tmp/pic.c" -o "$tmp/pic.o"
aarch64-linux-gnu-readelf -Wr "$tmp/pic.o" | grep 'R_AARCH64_ADR_GOT_PAGE.*replaceable'
aarch64-linux-gnu-gcc -shared -Wl,-z,defs "$tmp/pic.o" -o "$tmp/libpic.so"
aarch64-linux-gnu-gcc "$tmp/interpose.c" -L"$tmp" -lpic -Wl,-rpath,"$tmp" -o "$tmp/interpose"
qemu-aarch64-static -L "$(aarch64-linux-gnu-gcc -print-sysroot)" "$tmp/interpose"
"${target[@]}" -ftrivial-auto-var-init=zero -mgeneral-regs-only \
    -c tests/aarch64/auto-zero.c -o "$tmp/auto-zero.o"
aarch64-linux-gnu-gcc -static tests/aarch64/auto-zero-check.c "$tmp/auto-zero.o" -o "$tmp/auto-zero"
qemu-aarch64-static "$tmp/auto-zero"
guard=(-fstack-protector-strong -mstack-protector-guard=sysreg
       -mstack-protector-guard-reg=sp_el0 -mstack-protector-guard-offset=1360)
"${target[@]}" "${guard[@]}" -O3 -mgeneral-regs-only -fno-pie -mbranch-protection=pac-ret \
    -c tests/aarch64/guard.c -o "$tmp/guard.o"
aarch64-linux-gnu-objdump -dr "$tmp/guard.o" >"$tmp/guard.asm"
test "$(grep -ic 'mrs.*sp_el0' "$tmp/guard.asm")" = 2
test "$(grep -c 'R_AARCH64_CALL26.*__stack_chk_fail' "$tmp/guard.asm")" = 1
test "$(grep -Ec 'ldr.*\[x9, #(1360|0x550)\]' "$tmp/guard.asm")" = 2
"${target[@]}" "${guard[@]}" -fno-stack-protector -c tests/aarch64/guard.c -o "$tmp/unguarded.o"
aarch64-linux-gnu-nm "$tmp/unguarded.o" >"$tmp/nm"
if grep __stack_chk_fail "$tmp/nm"; then exit 1; fi
if command -v qemu-system-aarch64 >/dev/null; then
    aarch64-linux-gnu-gcc -nostdlib -static -Wl,-Ttext=0x40080000 -Wl,--build-id=none \
        tests/aarch64/guard-boot.S "$tmp/guard.o" -o "$tmp/guard.elf"
    timeout 10 qemu-system-aarch64 -machine virt -cpu cortex-a72 -nographic -nodefaults \
        -no-reboot -semihosting-config enable=on,target=native -kernel "$tmp/guard.elf" \
        >"$tmp/boot.log" 2>&1
    grep GUARD_OK "$tmp/boot.log"
fi
for width in -fshort-wchar -fno-short-wchar; do
    "${target[@]}" -fshort-wchar "$width" -c tests/aarch64/wchar.c -o "$tmp/wchar.o"
    aarch64-linux-gnu-gcc "$width" -static tests/aarch64/wchar-check.c "$tmp/wchar.o" -o "$tmp/wchar"
    qemu-aarch64-static "$tmp/wchar"
done
"${target[@]}" -fPIC -ffunction-sections -c tests/aarch64/cache.c -o "$tmp/cache.o"
aarch64-linux-gnu-objdump -dr "$tmp/cache.o" >"$tmp/cache.asm"
for insn in 'mrs.*ctr_el0' 'dc.*cvac,' 'dc.*civac,' 'dsb.*sy' ldarb ldarh stlrb stlrh; do
    grep -i "$insn" "$tmp/cache.asm"
done
aarch64-linux-gnu-gcc -static tests/aarch64/cache-check.c "$tmp/cache.o" -o "$tmp/cache"
qemu-aarch64-static "$tmp/cache"
# The same canonical path still resolves headers even when __FILE__ is remapped.
mkdir -p "$tmp/source"
echo 'const char *header_name = __FILE__;' >"$tmp/source/name.h"
cat >"$tmp/source/pi.c" <<'SRC'
#include "name.h"
#if __PIC__ == 1 && __pie__ == 1 && __STDC_HOSTED__ == 0
const char *source_name = __FILE__;
int local_value = 7;
extern int other_value;
int sum_pi(void) { return local_value + other_value; }
#endif
SRC
cat >"$tmp/pi-check.c" <<'SRC'
#include <string.h>
extern const char *source_name, *header_name;
extern int sum_pi(void);
int other_value = 11;
int main(void) {
    return strcmp(source_name, "pi.c") || strcmp(header_name, "name.h") || sum_pi() != 18;
}
SRC
"${target[@]}" -fno-PIE -fpie -ffreestanding "-fmacro-prefix-map=$tmp/source/=" \
    -c "$tmp/source/pi.c" -o "$tmp/pi.o"
aarch64-linux-gnu-readelf -Wr "$tmp/pi.o" >"$tmp/pi.reloc"
grep 'R_AARCH64_ADR_PREL_PG_HI21.*local_value' "$tmp/pi.reloc"
grep 'R_AARCH64_ADR_GOT_PAGE.*other_value' "$tmp/pi.reloc"
aarch64-linux-gnu-gcc -fpie -pie "$tmp/pi-check.c" "$tmp/pi.o" -o "$tmp/pi"
qemu-aarch64-static -L "$(aarch64-linux-gnu-gcc -print-sysroot)" "$tmp/pi"
"${target[@]}" -O2 -Os -fpie -mcmodel=tiny -ffreestanding "-fmacro-prefix-map=$tmp/source/=" \
    -c "$tmp/source/pi.c" -o "$tmp/tiny.o"
aarch64-linux-gnu-readelf -Wr "$tmp/tiny.o" >"$tmp/tiny.reloc"
grep 'R_AARCH64_ADR_PREL_LO21.*local_value' "$tmp/tiny.reloc"
grep 'R_AARCH64_GOT_LD_PREL19.*other_value' "$tmp/tiny.reloc"
aarch64-linux-gnu-gcc -fpie -pie "$tmp/pi-check.c" "$tmp/tiny.o" -o "$tmp/tiny"
qemu-aarch64-static -L "$(aarch64-linux-gnu-gcc -print-sysroot)" "$tmp/tiny"
for opt in -O2 -O3 -Os; do
    "${target[@]}" "$opt" -c tests/aarch64/scalar.c -o "$tmp/optimized.o"
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/check.c "$tmp/optimized.o" -o "$tmp/optimized"
    qemu-aarch64-static "$tmp/optimized"
done
cat >"$tmp/padding.c" <<'SRC'
union word { unsigned char b; unsigned long w; };
union word global_pad = { .b = 19 };
unsigned long get_word(unsigned char x) {
    union word u = { .b = x };
    return u.w + global_pad.w;
}
SRC
cat >"$tmp/padding-check.c" <<'SRC'
unsigned long get_word(unsigned char);
int main(void) {
    for (int i = 0; i < 256; ++i)
        if (get_word(i) != i + 19ul) return 1;
    return 0;
}
SRC
"${target[@]}" -O3 -fzero-init-padding-bits=unions -fPIC -ffixed-x18 -fno-common \
    -fno-omit-frame-pointer -fno-asynchronous-unwind-tables -fno-unwind-tables \
    -c "$tmp/padding.c" -o "$tmp/padding.o"
aarch64-linux-gnu-gcc -static "$tmp/padding-check.c" "$tmp/padding.o" -o "$tmp/padding"
qemu-aarch64-static "$tmp/padding"
aarch64-linux-gnu-objdump -d "$tmp/padding.o" >"$tmp/padding.asm"
if grep -E '\b[wx]18\b' "$tmp/padding.asm"; then exit 1; fi
for mode in -fno-math-errno -fmath-errno; do
    "${target[@]}" -O3 -fno-math-errno -fno-trapping-math "$mode" -fms-anonymous-structs \
        -c tests/aarch64/math.c -o "$tmp/math.o"
    extra=()
    if [[ "$mode" == -fno-math-errno ]]; then
        extra=(-DNO_ERRNO)
        aarch64-linux-gnu-objdump -dr "$tmp/math.o" >"$tmp/math.asm"
        grep 'fsqrt.*s0' "$tmp/math.asm"
        grep 'fsqrt.*d0' "$tmp/math.asm"
        if grep 'R_AARCH64_CALL26.*sqrt' "$tmp/math.asm"; then exit 1; fi
    fi
    aarch64-linux-gnu-gcc -O2 -static "${extra[@]}" tests/aarch64/math-check.c "$tmp/math.o" \
        -lm -o "$tmp/math"
    qemu-aarch64-static "$tmp/math"
done
"${target[@]}" -O3 -fno-math-errno -fno-trapping-math -c tests/aarch64/scalar-fp.c -o "$tmp/scalar-fp.o"
test -z "$(aarch64-linux-gnu-nm -u "$tmp/scalar-fp.o")"
aarch64-linux-gnu-objdump -d "$tmp/scalar-fp.o" >"$tmp/scalar-fp.asm"
for op in frintp frintm frintz frintx fminnm fmaxnm fmadd ucvtf scvtf fcvtzu fcvtzs; do
    grep -qw "$op" "$tmp/scalar-fp.asm"
done
aarch64-linux-gnu-gcc -static -O2 tests/aarch64/scalar-fp-check.c "$tmp/scalar-fp.o" -lm -o "$tmp/scalar-fp"
qemu-aarch64-static "$tmp/scalar-fp"
"${target[@]}" -O3 -fno-builtin -c tests/aarch64/scalar-fp.c -o "$tmp/no-builtins.o"
aarch64-linux-gnu-nm -u "$tmp/no-builtins.o" >"$tmp/no-builtins.nm"
for sym in ceil floor rint trunc fma fmin fmax copysign ldexp; do
    grep -qw "$sym" "$tmp/no-builtins.nm"
    grep -qw "${sym}f" "$tmp/no-builtins.nm"
done
aarch64-linux-gnu-objdump -d "$tmp/no-builtins.o" >"$tmp/no-builtins.asm"
grep -qw fmadd "$tmp/no-builtins.asm" # explicit builtins still lower
cat >"$tmp/fp-policy.c" <<'SRC'
extern double ceil(double) __asm__("other_ceil");
extern double ldexp(double, int);
double renamed(double x) { return ceil(x); }
double scale(double x, int n) { return ldexp(x, n); }
double floor(double x) { return x + 1; }
double defined_here(double x) { return floor(x); }
SRC
"${target[@]}" -O3 -fno-math-errno -c "$tmp/fp-policy.c" -o "$tmp/fp-policy.o"
aarch64-linux-gnu-nm -u "$tmp/fp-policy.o" >"$tmp/fp-policy.nm"
grep -qw other_ceil "$tmp/fp-policy.nm"
grep -qw ldexp "$tmp/fp-policy.nm"
if aarch64-linux-gnu-objdump -d "$tmp/fp-policy.o" | grep -E 'frint[mp]'; then exit 1; fi
"${target[@]}" -O2 -mstrict-align -c tests/aarch64/unaligned.c -o "$tmp/unaligned.o"
aarch64-linux-gnu-objdump -dr "$tmp/unaligned.o" >"$tmp/unaligned.asm"
grep -q 'ldrb' "$tmp/unaligned.asm"
grep -q 'strb' "$tmp/unaligned.asm"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/unaligned-check.c "$tmp/unaligned.o" -o "$tmp/unaligned"
qemu-aarch64-static "$tmp/unaligned"
"${target[@]}" -O3 -fPIC -c tests/aarch64/aggregate.c -o "$tmp/aggregate.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/aggregate-check.c "$tmp/aggregate.o" -o "$tmp/aggregate"
qemu-aarch64-static "$tmp/aggregate"
cat >"$tmp/fill.c" <<'SRC'
void *fill(void *dst, int value, unsigned long n) {
    return __builtin_memset(dst, value, n);
}
void *copy(void *dst, const void *src, unsigned long n) {
    return __builtin_memcpy(dst, src, n);
}
SRC
cat >"$tmp/fill-check.c" <<'SRC'
extern void *fill(void *, int, unsigned long);
extern void *copy(void *, const void *, unsigned long);
int main(void) {
    unsigned char buf[514] = {0}, dst[515] = {0};
    for (int n = 0; n <= 512; ++n) {
        if (fill(buf + 1, 0x1ff, n) != buf + 1 || buf[0] || buf[n+1]) return 1;
        for (int j = 1; j <= n; ++j) if (buf[j] != 255) return 2;
        if (copy(dst + 2, buf + 1, n) != dst + 2 || dst[1] || dst[n+2]) return 3;
        for (int j = 2; j < n + 2; ++j) if (dst[j] != 255) return 4;
    }
}
SRC
"${target[@]}" -Os -fpie -ffreestanding -mllvm -max-store-memset=4294967294 \
    -c "$tmp/fill.c" -o "$tmp/fill.o"
aarch64-linux-gnu-nm -u "$tmp/fill.o" >"$tmp/fill.undefined"
test ! -s "$tmp/fill.undefined"
aarch64-linux-gnu-gcc -static "$tmp/fill-check.c" "$tmp/fill.o" -o "$tmp/fill"
qemu-aarch64-static "$tmp/fill"
"${target[@]}" -fno-pie -mgeneral-regs-only -c tests/aarch64/export.c -o "$tmp/export.o"
aarch64-linux-gnu-objcopy --dump-section .export_symbol="$tmp/exports" "$tmp/export.o"
# GPL + NUL + SUBSYSTEM + NUL, padding, two addresses and the empty record.
printf 'GPL\0SUBSYSTEM\0' >"$tmp/expected"
truncate -s 40 "$tmp/expected"
cmp "$tmp/expected" "$tmp/exports"
aarch64-linux-gnu-readelf -Wr "$tmp/export.o" >"$tmp/export.reloc"
grep '0000000000000010 .*R_AARCH64_ABS64.*first + 0' "$tmp/export.reloc"
grep '0000000000000020 .*R_AARCH64_ABS64.*second + 0' "$tmp/export.reloc"
cat >"$tmp/const-check.c" <<'SRC'
extern const int *mutable_slots[];
extern const int aligned;
extern int lookup(void);
int main(void) {
    int other = 2;
    if (((unsigned long)&aligned & 63) || lookup() != 60) return 1;
    mutable_slots[0] = &other;
    return lookup() != 49;
}
SRC
for mode in -fno-pic -fPIC; do
    for layout in -fno-data-sections -fdata-sections; do
        "${target[@]}" "$mode" "$layout" -c tests/aarch64/const.c -o "$tmp/const.o"
        aarch64-linux-gnu-nm "$tmp/const.o" >"$tmp/const.nm"
        grep ' R table$' "$tmp/const.nm"
        grep ' R blank$' "$tmp/const.nm"
        grep ' D mutable_slots$' "$tmp/const.nm"
        if [[ $mode == -fPIC ]]; then
            aarch64-linux-gnu-readelf -Wr "$tmp/const.o" >"$tmp/const.rel"
            grep '\.rela\.data\.rel\.ro' "$tmp/const.rel"
        else
            grep ' R fixed_slots$' "$tmp/const.nm"
            grep ' R fixed$' "$tmp/const.nm"
        fi
        aarch64-linux-gnu-gcc -static "$tmp/const-check.c" "$tmp/const.o" -o "$tmp/const"
        qemu-aarch64-static "$tmp/const"
    done
done
for flags in "-fno-pie" "-fPIC -mstack-protector-guard=global" "-fPIC -mcmodel=tiny"; do
    read -ra mode <<< "$flags"
    "${target[@]}" "${mode[@]}" -fstack-protector-strong -O2 -c tests/aarch64/guard.c -o "$tmp/global.o"
    aarch64-linux-gnu-readelf -Wr "$tmp/global.o" >"$tmp/global.reloc"
    grep __stack_chk_guard "$tmp/global.reloc"
    test "$(grep -c 'R_AARCH64_CALL26.*__stack_chk_fail' "$tmp/global.reloc")" = 1
    aarch64-linux-gnu-gcc -nostdlib -static tests/aarch64/guard-global.S "$tmp/global.o" -o "$tmp/global"
    qemu-aarch64-static "$tmp/global"
done
for flags in "-O2 -DINTEGER_ONLY -mgeneral-regs-only" "-O3 -fPIC"; do
    read -ra mode <<< "$flags"
    "${target[@]}" "${mode[@]}" -c tests/aarch64/variadic.c -o "$tmp/variadic.o"
    aarch64-linux-gnu-gcc -static "${mode[@]}" tests/aarch64/variadic-check.c "$tmp/variadic.o" -o "$tmp/variadic"
    qemu-aarch64-static "$tmp/variadic"
done
cat >"$tmp/flex-check.c" <<'SRC'
extern int fetch(int);
int main(void) { return fetch(0) != 48 || fetch(1) != 54 || fetch(2) != 60; }
SRC
for layout in -fno-data-sections -fdata-sections; do
    "${target[@]}" -fstrict-flex-arrays=3 "$layout" -c tests/aarch64/flex.c -o "$tmp/flex.o"
    aarch64-linux-gnu-readelf -Ws "$tmp/flex.o" >"$tmp/flex.sym"
    grep -E ' 16 OBJECT .* flex$' "$tmp/flex.sym"
    grep -E ' 4 OBJECT .* zero$' "$tmp/flex.sym"
    grep -E ' 8 OBJECT .* one$' "$tmp/flex.sym"
    aarch64-linux-gnu-gcc -static "$tmp/flex-check.c" "$tmp/flex.o" -o "$tmp/flex"
    qemu-aarch64-static "$tmp/flex"
done
"${target[@]}" -O2 -fexperimental-late-parse-attributes -fstrict-flex-arrays=3 \
    -c tests/aarch64/counted.c -o "$tmp/counted.o"
aarch64-linux-gnu-gcc -static tests/aarch64/counted-check.c "$tmp/counted.o" -o "$tmp/counted"
qemu-aarch64-static "$tmp/counted"
for flags in "-fno-pie" "-fPIC -ffunction-sections -mbranch-protection=pac-ret -fpatchable-function-entry=4,2"; do
    read -ra mode <<< "$flags"
    "${target[@]}" "${mode[@]}" -O2 -fasynchronous-unwind-tables -c tests/aarch64/unwind.c -o "$tmp/unwind.o"
    aarch64-linux-gnu-readelf -wf "$tmp/unwind.o" >"$tmp/unwind.frames"
    test "$(grep -c ' FDE cie=' "$tmp/unwind.frames")" = 3
    grep -E 'DW_CFA_def_cfa_register: r?29' "$tmp/unwind.frames"
    if [[ $flags == *pac-ret* ]]; then
        test "$(grep -c 'DW_CFA_AARCH64_negate_ra_state' "$tmp/unwind.frames")" = 4
    fi
    aarch64-linux-gnu-gcc -fasynchronous-unwind-tables -static tests/aarch64/unwind-check.c \
        "$tmp/unwind.o" -o "$tmp/unwind"
    qemu-aarch64-static "$tmp/unwind"
done
"${target[@]}" -fasynchronous-unwind-tables -fno-asynchronous-unwind-tables \
    -c tests/aarch64/unwind.c -o "$tmp/plain.o"
aarch64-linux-gnu-readelf -WS "$tmp/plain.o" >"$tmp/plain.sections"
if grep -q '\.eh_frame' "$tmp/plain.sections"; then exit 1; fi
"${target[@]}" -O2 -mgeneral-regs-only -c tests/aarch64/sysreg.c -o "$tmp/sysreg.o"
aarch64-linux-gnu-gcc -static tests/aarch64/sysreg-check.c "$tmp/sysreg.o" -o "$tmp/sysreg"
qemu-aarch64-static "$tmp/sysreg"
"${target[@]}" -O2 -fPIC -fasynchronous-unwind-tables -c tests/aarch64/fixed-call.c -o "$tmp/fixed-call.o"
aarch64-linux-gnu-readelf -wf "$tmp/fixed-call.o" >"$tmp/fixed-call.frames"
grep -E 'DW_CFA_offset: r?19 .*cfa-' "$tmp/fixed-call.frames"
grep -E 'DW_CFA_offset: r?23 .*cfa-' "$tmp/fixed-call.frames"
aarch64-linux-gnu-gcc -static tests/aarch64/fixed-call-check.c "$tmp/fixed-call.o" -o "$tmp/fixed-call"
qemu-aarch64-static "$tmp/fixed-call"
mkdir -p "$tmp/deps/system" "$tmp/deps/user"
cat >"$tmp/deps/unit.c" <<'SRC'
#include "outer.h"
#include <system.h>
#if 0
#include "unused.h"
#endif
#if _REENTRANT
int answer(void) { return FORCED + INNER + SYSTEM; }
#endif
SRC
echo '#define FORCED 1' >"$tmp/deps/user/forced.h"
echo '#include "with space.h"' >"$tmp/deps/user/outer.h"
echo '#define INNER 2' >"$tmp/deps/user/with space.h"
echo '#define SYSTEM 3' >"$tmp/deps/system/system.h"
touch "$tmp/deps/user/unused.h"
deps=(-pthread -I"$tmp/deps/user" -isystem "$tmp/deps/system" -include "$tmp/deps/user/forced.h"
      -c "$tmp/deps/unit.c" -o "$tmp/deps/unit.o")
"${target[@]}" "${deps[@]}" -Wp,-MMD,"$tmp/deps/kernel.d"
grep -F "$tmp/deps/unit.o: $tmp/deps/unit.c" "$tmp/deps/kernel.d"
grep -F 'with\ space.h' "$tmp/deps/kernel.d"
grep -F 'forced.h' "$tmp/deps/kernel.d"
if grep -E 'unused.h|system.h' "$tmp/deps/kernel.d"; then exit 1; fi
"${target[@]}" "${deps[@]}" -MD -MQ 'target $file.o' -MF "$tmp/deps/mesa.d" -MP
grep -F 'target\ $$file.o:' "$tmp/deps/mesa.d"
grep -F 'system.h:' "$tmp/deps/mesa.d"
if grep -F 'unused.h' "$tmp/deps/mesa.d"; then exit 1; fi
aarch64-linux-gnu-nm "$tmp/deps/unit.o" | grep ' T answer$'
cat >"$tmp/as85.c" <<'SRC'
void barrier85(void) {
    asm volatile("sb" : : : "memory");
    asm volatile("bti c");
    asm volatile("bti j");
    asm volatile("bti jc");
    asm volatile("ssbb");
    asm volatile("pssbb");
    asm volatile("csdb");
    asm volatile("isb");
}
SRC
"${target[@]}" -Wa,-march=armv8.5-a -c "$tmp/as85.c" -o "$tmp/as85.o"
aarch64-linux-gnu-objdump -d "$tmp/as85.o" >"$tmp/as85.dump"
for word in d50330ff d503245f d503249f d50324df d503309f d503349f d503229f d5033fdf; do
    grep "$word" "$tmp/as85.dump"
done
if "${target[@]}" -Wa,-march=armv8.5-a -Wa,-march=armv8-a -c "$tmp/as85.c" -o "$tmp/old.o"; then exit 1; fi
test ! -e "$tmp/old.o"
# GNU-compatible glibc math headers should select scalar classification builtins.
cat >"$tmp/classify.c" <<'SRC'
#include <math.h>
int classify(float a, double b) { return !!isnan(a) + 2*!!isnan(b); }
SRC
cat >"$tmp/classify-check.c" <<'SRC'
extern int classify(float, double);
int main(void) {
    float f = __builtin_nanf("");
    double d = __builtin_nan("");
    return classify(3.0f, -0.0) || classify(f, 3.25) != 1 ||
           classify(0.0f, d) != 2 || classify(f, d) != 3;
}
SRC
"${target[@]}" -O3 -std=c11 -D_GNU_SOURCE -fPIC -c "$tmp/classify.c" -o "$tmp/classify.o"
aarch64-linux-gnu-gcc -static "$tmp/classify-check.c" "$tmp/classify.o" -o "$tmp/classify"
qemu-aarch64-static "$tmp/classify"
if "${target[@]}" -nostdinc -include "$tmp/absent.h" -c "$tmp/link.c" -o "$tmp/absent.o" 2>"$tmp/err"; then
    exit 1
fi
grep 'cannot open forced include' "$tmp/err"
test ! -e "$tmp/absent.o"
for flags in "-fno-pie" "-ffunction-sections -fpatchable-function-entry=4,2 -fasynchronous-unwind-tables"; do
    read -ra mode <<< "$flags"
    "${target[@]}" -O2 "${mode[@]}" -c tests/aarch64/bug.c -o "$tmp/bug.o"
    aarch64-linux-gnu-readelf -Wr "$tmp/bug.o" >"$tmp/bug.reloc"
    grep "'.rela__bug_table'.*6 entries" "$tmp/bug.reloc"
    aarch64-linux-gnu-gcc -static tests/aarch64/bug-check.c "$tmp/bug.o" -o "$tmp/bug"
    qemu-aarch64-static "$tmp/bug"
done
# Exercise section indices across 255, 512 and 1024, including relocation sources.
{
    echo 'int value = 42;'
    for ((i=0; i<1050; ++i)); do
        echo "int *ptr$i = &value;"
    done
    echo 'int last(void) { return *ptr254 + *ptr511 + *ptr1049; }'
} >"$tmp/many.c"
"${target[@]}" -fPIC -ffunction-sections -fdata-sections -c "$tmp/many.c" -o "$tmp/many.o"
aarch64-linux-gnu-readelf -Wr "$tmp/many.o" >"$tmp/many.reloc"
test "$(grep -c 'R_AARCH64_ABS64.*value ' "$tmp/many.reloc")" = 1050
grep "'.rela.data.ptr1049'" "$tmp/many.reloc"
echo 'extern int last(void); int main(void) { return last() != 126; }' >"$tmp/last.c"
aarch64-linux-gnu-gcc -static -Wl,--gc-sections "$tmp/last.c" "$tmp/many.o" -o "$tmp/last"
qemu-aarch64-static "$tmp/last"
for layout in llvm gnu; do
    "${target[@]}" --elf-layout="$layout" -fPIC -ffunction-sections -fdata-sections \
        -c "$tmp/many.c" -o "$tmp/$layout.o"
    aarch64-linux-gnu-readelf -Wr "$tmp/$layout.o" >"$tmp/$layout.reloc"
    test "$(grep -c 'R_AARCH64_ABS64.*value ' "$tmp/$layout.reloc")" = 1050
    aarch64-linux-gnu-gcc -static -Wl,--gc-sections "$tmp/last.c" "$tmp/$layout.o" -o "$tmp/last"
    qemu-aarch64-static "$tmp/last"
done
"${target[@]}" -O3 -fPIC -c tests/aarch64/pairs.c -o "$tmp/pairs.o"
aarch64-linux-gnu-gcc -static tests/aarch64/pairs-check.c "$tmp/pairs.o" -o "$tmp/pairs"
timeout 10 qemu-aarch64-static "$tmp/pairs"
for bad in 's/v1/v3/' 's/b.pl again/b.pl other/' 's/ldnp q0/ldnp q2/'; do
    sed "$bad" tests/aarch64/pairs.c >"$tmp/invalid.c"
    if "${target[@]}" -c "$tmp/invalid.c" -o "$tmp/invalid.o"; then exit 1; fi
    test ! -e "$tmp/invalid.o"
done
for expr in '1 << 16' '1 |' '(1 << 2' '1 << 2) | 1' '1 + 1'; do
    sed "s/RECORD(\"400\", \"0\")/RECORD(\"400\", \"$expr\")/" tests/aarch64/bug.c >"$tmp/invalid-bug.c"
    if "${target[@]}" -c "$tmp/invalid-bug.c" -o "$tmp/invalid-bug.o"; then exit 1; fi
    test ! -e "$tmp/invalid-bug.o"
done
# Kernel macro bodies follow Clang's end-of-call convention. Userspace uses
# GCC's opening line. Tokens spelled in arguments retain their source lines.
for mode in kernel user; do
    opts=()
    if [[ $mode == kernel ]]; then
        opts=(-D__KERNEL__)
        reference=(clang --target=aarch64-linux-gnu)
    else
        reference=(aarch64-linux-gnu-gcc)
    fi
    "${reference[@]}" "${opts[@]}" -c tests/aarch64/macro-lines.c -o "$tmp/ref.o"
    "${target[@]}" "${opts[@]}" -c tests/aarch64/macro-lines.c -o "$tmp/gpu.o"
    for obj in ref gpu; do
        aarch64-linux-gnu-objcopy -O binary -j .data "$tmp/$obj.o" "$tmp/$obj.bin"
    done
    test -s "$tmp/ref.bin"
    cmp "$tmp/ref.bin" "$tmp/gpu.bin"
done
# ARMv8 PMULL, unaligned vector loads, register and stack arguments.
"${target[@]}" -O2 -march=armv8-a+crypto -c tests/aarch64/neon.c -o "$tmp/neon.o"
aarch64-linux-gnu-objdump -dr "$tmp/neon.o" >"$tmp/neon.asm"
grep -E '[[:space:]]pmull[[:space:]]' "$tmp/neon.asm"
if grep -E 'R_AARCH64_CALL26.*memcpy' "$tmp/neon.asm"; then exit 1; fi
aarch64-linux-gnu-gcc -O2 -static -march=armv8-a+crypto tests/aarch64/neon-check.c "$tmp/neon.o" -o "$tmp/neon"
qemu-aarch64-static -cpu max "$tmp/neon"
if "${target[@]}" -march=armv8-a+crypto -march=armv8-a -c tests/aarch64/neon.c -o "$tmp/off.o"; then exit 1; fi
test ! -e "$tmp/off.o"
# Active directives must stop emission, including errors in forced headers.
cat >"$tmp/conditional.c" <<'SRC'
#if BAD
#error invalid configuration
#include "absent.h"
#endif
int good(void) { return 1; }
SRC
"${target[@]}" -c "$tmp/conditional.c" -o "$tmp/good.o"
if "${target[@]}" -DBAD -c "$tmp/conditional.c" -o "$tmp/bad-pp.o" 2>"$tmp/error"; then exit 1; fi
grep 'active #error.*invalid configuration' "$tmp/error"
test ! -e "$tmp/bad-pp.o"
echo '#include "missing-header.h"' >"$tmp/missing.c"
if "${target[@]}" -c "$tmp/missing.c" -o "$tmp/missing.o" 2>"$tmp/error"; then exit 1; fi
grep 'unresolved include.*missing-header.h' "$tmp/error"
test ! -e "$tmp/missing.o"
echo '#error bad forced header' >"$tmp/forced-error.h"
if "${target[@]}" -include "$tmp/forced-error.h" -c "$tmp/conditional.c" -o "$tmp/forced.o" 2>"$tmp/error"; then exit 1; fi
grep 'active #error.*bad forced header' "$tmp/error"
test ! -e "$tmp/forced.o"
cat >"$tmp/standard.c" <<'SRC'
#if __STDC_VERSION__ != EXPECTED
#error wrong C standard
#endif
#if defined(__STRICT_ANSI__) != STRICT
#error wrong dialect
#endif
int version(void) { return __STDC_VERSION__; }
SRC
for std in c11 gnu11 c17 gnu17; do
    strict=0
    version=201112L
    if [[ $std == c* ]]; then strict=1; fi
    if [[ $std == *17 ]]; then version=201710L; fi
    "${target[@]}" -std=c17 -std="$std" -DEXPECTED="$version" -DSTRICT="$strict" \
        -c "$tmp/standard.c" -o "$tmp/standard.o"
done
"${target[@]}" -O2 -mgeneral-regs-only -c tests/aarch64/prefetch.c -o "$tmp/prefetch.o"
aarch64-linux-gnu-objdump -d "$tmp/prefetch.o" >"$tmp/prefetch.asm"
for hint in pldl1keep pstl1keep pldl1strm pstl3keep pldl2keep; do
    grep -E "prfm[[:space:]]+$hint," "$tmp/prefetch.asm"
done
aarch64-linux-gnu-gcc -static "$tmp/prefetch.o" -o "$tmp/prefetch"
qemu-aarch64-static "$tmp/prefetch"
for args in 'p, 2' 'p, 0, 4'; do
    echo "void bad(char *p) { __builtin_prefetch($args); }" >"$tmp/hint.c"
    if "${target[@]}" -c "$tmp/hint.c" -o "$tmp/hint.o"; then exit 1; fi
    test ! -e "$tmp/hint.o"
done
# Preprocess on the GPU, including forced inputs. No internal TU terminator
# may leak into the text stream. The result should compile independently.
echo '#define SEED 11' > "$tmp/seed.h"
cat > "$tmp/input.c" <<'SRC'
#define EXPAND(x) ((x) + SEED)
#if ACTIVE
int main(void) { return EXPAND(3) != 14; }
#else
#error bad configuration
#endif
SRC
pp=(-E -P -include "$tmp/seed.h" -DACTIVE=1 "$tmp/input.c")
"${target[@]}" "${pp[@]}" -o "$tmp/preprocessed.c"
"${target[@]}" "${pp[@]}" >"$tmp/stdout.c"
cmp "$tmp/stdout.c" "$tmp/preprocessed.c"
if grep -E 'SEED|EXPAND|#error' "$tmp/preprocessed.c"; then exit 1; fi
tr -d '\000' <"$tmp/preprocessed.c" | cmp - "$tmp/preprocessed.c"
aarch64-linux-gnu-gcc -Werror -static "$tmp/preprocessed.c" -o "$tmp/preprocessed"
qemu-aarch64-static "$tmp/preprocessed"
if "${target[@]}" -E -P "$tmp/input.c" -o "$tmp/invalid.i"; then exit 1; fi
test ! -e "$tmp/invalid.i"
# __COUNTER__ starts in the forced header and continues through includes,
# pasted identifiers, repeated arguments and disabled conditionals.
cat >"$tmp/first.h" <<'SRC'
enum { first = __COUNTER__ };
#define CAT_(a, b) a##b
#define CAT(a, b) CAT_(a, b)
#define NEXT CAT(unique_, __COUNTER__)
#define TWICE(x) ((x) + (x))
SRC
echo 'int NEXT;' >"$tmp/counter.h"
cat >"$tmp/counter.c" <<'SRC'
#include "counter.h"
#if 0
int NEXT;
#endif
enum { second = TWICE(__COUNTER__) };
#include "counter.h"
int NEXT; int NEXT;
#define DIVIDER
int main(void) { return first != 0 || second != 4 || __COUNTER__ != 6; }
SRC
"${target[@]}" -include "$tmp/first.h" -E -P -MMD -MT counter.o -MF "$tmp/pp.d" "$tmp/counter.c" -o "$tmp/counter.i"
grep -F 'counter.o:' "$tmp/pp.d" | grep -F 'first.h' | grep -F 'counter.h'
aarch64-linux-gnu-gcc -static "$tmp/counter.i" -o "$tmp/count"
qemu-aarch64-static "$tmp/count"
cp "$tmp/counter.c" "$tmp/counter2.c"
mkdir "$tmp/counts"
"${target[@]}" -include "$tmp/first.h" -c "$tmp/counter.c" "$tmp/counter2.c" --outdir "$tmp/counts"
for obj in "$tmp/counts"/counter{,2}.o; do
    aarch64-linux-gnu-nm "$obj" | awk '/ unique_/ { print $NF }' >"$tmp/syms"
    printf 'unique_%s\n' 1 3 4 5 | cmp - "$tmp/syms"
    aarch64-linux-gnu-gcc -static "$obj" -o "$tmp/count"
    qemu-aarch64-static "$tmp/count"
done
# Compare the entire ELF, including padding, string table and symbol order.
# Supply producer metadata explicitly only for the compatibility test.
echo 'const unsigned char table[] = {1, 2, 3, 4, 5};' >"$tmp/table.c"
ident=$(clang --version | sed -n '1p')
clang --target=aarch64-linux-gnu -mbranch-protection=pac-ret -c "$tmp/table.c" -o "$tmp/clang.o"
"${target[@]}" --elf-layout=llvm --elf-ident="$ident" -mbranch-protection=pac-ret -c "$tmp/table.c" -o "$tmp/llvm.o"
cmp "$tmp/clang.o" "$tmp/llvm.o"
"${target[@]}" --elf-layout=llvm -fno-addrsig -c "$tmp/table.c" -o "$tmp/no-sig.o"
aarch64-linux-gnu-readelf -p .comment "$tmp/no-sig.o" | grep gpucc
if aarch64-linux-gnu-readelf -SW "$tmp/no-sig.o" | grep -F .llvm_addrsig; then exit 1; fi
"${target[@]}" --elf-layout=gnu -c "$tmp/table.c" -o "$tmp/gnu.o"
aarch64-linux-gnu-readelf -sW "$tmp/gnu.o" | grep 'FILE.*table.c'
aarch64-linux-gnu-readelf -SW "$tmp/gnu.o" | grep '.ARM.attributes'
for obj in llvm gnu; do
    echo 'extern const unsigned char table[]; int main(void) { return table[2] != 3; }' >"$tmp/get.c"
    aarch64-linux-gnu-gcc -static "$tmp/get.c" "$tmp/$obj.o" -o "$tmp/get"
    qemu-aarch64-static "$tmp/get"
done
# Recursive include limits must fail before an incomplete object is written.
echo '#include "recursive.h"' >"$tmp/recursive.h"
echo '#include "recursive.h"' >"$tmp/recursive.c"
if "${target[@]}" -c "$tmp/recursive.c" -o "$tmp/recursive.o" 2>"$tmp/err"; then exit 1; fi
grep 'include depth or count exceeded' "$tmp/err"
test ! -e "$tmp/recursive.o"
# A chain of argument substitutions must release unused scratch space
# even when the argument has been marked safe to skip on rescan.
{
    printf '#define BASE "%08192d"\n' 0
    echo '#define PASS0(x) x'
    for level in {1..9}; do
        echo "#define PASS$level(x) PASS$((level-1))(x)"
    done
    echo '_Static_assert(sizeof(PASS9(BASE)) == 8193, "truncated substitution");'
} >"$tmp/deep.c"
"${target[@]}" -E -P "$tmp/deep.c" -o "$tmp/deep.i"
aarch64-linux-gnu-gcc -fsyntax-only "$tmp/deep.i"
# Wrappers can forward a pointer or FP argument, optionally with an extra
# constant. Conversions, offsets and pointer loads require ordinary calls.
cat >"$tmp/sibling.c" <<'SRC'
extern float convert(double, _Bool);
float normal(double d) { return convert(d, 0); }
float alternate(double d) { return convert(d, 1); }
struct pair { unsigned first, second; };
extern int observe(unsigned *);
extern int combine(unsigned *, const void *);
int forward(struct pair *p) { return observe(&p->first); }
int forward_null(struct pair *p) { return combine(&p->first, ((void *)0)); }
int direct(unsigned *p) { return observe(p); }
SRC
cat >"$tmp/ordinary.c" <<'SRC'
extern float convert(double, _Bool);
float adjust(double d) { return convert(d + 2., 0); }
double promote(double d) { return convert(d, 1); }
struct pair { unsigned first, second; };
extern int observe(unsigned *);
extern int combine(unsigned *, const void *);
int next(struct pair *p) { return observe(&p->second); }
int returning(struct pair *p) { return combine(&p->first, p) + 1; }
long wider(unsigned *p) { return observe(p); }
int load(unsigned **p) { return observe(*p); }
SRC
cat >"$tmp/caller.c" <<'SRC'
extern float normal(double), alternate(double), adjust(double);
extern double promote(double);
struct pair { unsigned first, second; };
extern int forward(struct pair *), forward_null(struct pair *), direct(unsigned *);
extern int next(struct pair *), returning(struct pair *), load(unsigned **);
extern long wider(unsigned *);
int observe(unsigned *p) { return -(int)*p; }
int combine(unsigned *p, const void *q) { return *p + (q ? 17 : 43); }
float convert(double d, _Bool b) { return (float)(b ? -d : d); }
int main(void) {
    struct pair item = {13, 27};
    unsigned *q = &item.second;
    if (forward(&item) != -13 || direct(q) != -27 || forward_null(&item) != 56 ||
        next(&item) != -27 || returning(&item) != 31 || wider(q) != -27 || load(&q) != -27)
        return 2;
    for (int i = -256; i <= 256; ++i) {
        double x = i * 0.25;
        if (normal(x) != x || alternate(x) != -x || adjust(x) != x + 2 || promote(x) != -x) return 1;
    }
    return 0;
}
SRC
opts=(--elf-layout=gnu -O3 -ffunction-sections -fPIC -fvisibility=hidden)
"${target[@]}" "${opts[@]}" -c "$tmp/sibling.c" -o "$tmp/sibling.o"
test "$(aarch64-linux-gnu-readelf -Wr "$tmp/sibling.o" | grep -c R_AARCH64_JUMP26)" = 5
aarch64-linux-gnu-readelf --debug-dump=frames "$tmp/sibling.o" | grep 'FDE.*0000000000000008'
"${target[@]}" "${opts[@]}" -fno-optimize-sibling-calls -c "$tmp/sibling.c" -o "$tmp/call.o"
"${target[@]}" "${opts[@]}" -c "$tmp/ordinary.c" -o "$tmp/ordinary.o"
test "$(aarch64-linux-gnu-readelf -Wr "$tmp/call.o" | grep -c R_AARCH64_CALL26)" = 5
test "$(aarch64-linux-gnu-readelf -Wr "$tmp/ordinary.o" | grep -c R_AARCH64_CALL26)" = 6
for obj in sibling call; do
    aarch64-linux-gnu-gcc -O2 -static "$tmp/caller.c" "$tmp/ordinary.o" "$tmp/$obj.o" -o "$tmp/caller"
    qemu-aarch64-static "$tmp/caller"
done
# Preserve externally observable constants, including data-only TUs
# where no function reachability pass runs.
cat >"$tmp/retain.c" <<'SRC'
static const int unwanted = 33;
static const char *const ignored_names[] = { "one", "two" };
static const int explicitly_used __attribute__((used)) = 34;
static const volatile int device_status = 35;
static int *const volatile device_address;
static const int address_taken = 36;
const int *saved_address = &address_taken;
static const char *const saved_names[] = { "three", "four" };
const char *const *names = saved_names;
static const char *const ignored_tail[] = { "five", "six" };
const char *message = "saved";
SRC
cat >"$tmp/retain-fn.c" <<'SRC'
static const int unused_table[] = { 9, 10 };
static const int lookup[] = { 11, 12 };
int read_value(unsigned i) { return lookup[i]; }
const char *label(void) { return "active"; }
SRC
cat >"$tmp/retain-main.c" <<'SRC'
#include <string.h>
extern const int *saved_address;
extern const char *const *names;
extern const char *message;
extern int read_value(unsigned);
extern const char *label(void);
int main(void) {
    return *saved_address != 36 || strcmp(message, "saved") || strcmp(names[1], "four") ||
           read_value(1) != 12 || strcmp(label(), "active");
}
SRC
for opt in -fdata-sections -fno-data-sections; do
    for src in retain retain-fn; do
        "${target[@]}" -O2 "$opt" -c "$tmp/$src.c" -o "$tmp/$src.o"
    done
    aarch64-linux-gnu-nm "$tmp/retain.o" "$tmp/retain-fn.o" >"$tmp/objects"
    if grep -E ' (unwanted|unused_table|ignored_names|ignored_tail)$' "$tmp/objects"; then exit 1; fi
    for symbol in explicitly_used device_status device_address address_taken lookup saved_names; do
        grep " $symbol$" "$tmp/objects"
    done
    aarch64-linux-gnu-gcc -static "$tmp/retain-main.c" "$tmp/retain.o" "$tmp/retain-fn.o" -o "$tmp/retain"
    qemu-aarch64-static "$tmp/retain"
done
echo 'static const char *const labels[] = { "orphan_string", "unused" };' >"$tmp/orphan.c"
"${target[@]}" -O2 -c "$tmp/orphan.c" -o "$tmp/orphan.o"
if aarch64-linux-gnu-nm "$tmp/orphan.o" | grep ' labels$'; then exit 1; fi
if strings "$tmp/orphan.o" | grep -F orphan_string; then exit 1; fi
cat >"$tmp/volatile.c" <<'SRC'
extern float convert(double, _Bool);
float observe(volatile double x) { return convert(x, 0); }
float copy(double x) { volatile double v = x; return convert(v, 1); }
SRC
"${target[@]}" -O3 -c "$tmp/volatile.c" -o "$tmp/volatile.o"
test "$(aarch64-linux-gnu-readelf -Wr "$tmp/volatile.o" | grep -c R_AARCH64_CALL26)" = 2
for i in {0..40}; do
    echo "#include \"nested$((i+1)).h\"" >"$tmp/nested$i.h"
done
echo 'int deep_include = 17;' >"$tmp/nested41.h"
echo '#include "nested0.h"' >"$tmp/include.c"
"${target[@]}" -c "$tmp/include.c" -o "$tmp/include.o"
aarch64-linux-gnu-nm "$tmp/include.o" | grep ' D deep_include$'
"${target[@]}" -O2 -falign-functions=8 -funwind-tables -c tests/aarch64/leaf.c -o "$tmp/leaf.o"
aarch64-linux-gnu-objdump -d "$tmp/leaf.o" >"$tmp/leaf.s"
test "$(grep -c 'madd' "$tmp/leaf.s")" -ge 4
aarch64-linux-gnu-gcc -static -O2 tests/aarch64/leaf-check.c "$tmp/leaf.o" -o "$tmp/leaf"
qemu-aarch64-static "$tmp/leaf"
"${target[@]}" -O3 -fPIC -ffunction-sections -c tests/aarch64/fields.c -o "$tmp/fields.o"
for fn in key_diff reverse_index indirect_diff nested_diff different_link same_link accept volume; do
    aarch64-linux-gnu-objdump -d --disassemble="$fn" "$tmp/fields.o" >"$tmp/field.s"
    grep -qw ret "$tmp/field.s"
    if grep -qw sp "$tmp/field.s"; then exit 1; fi
done
aarch64-linux-gnu-gcc -static -O2 tests/aarch64/fields-check.c "$tmp/fields.o" -o "$tmp/fields"
qemu-aarch64-static "$tmp/fields"
"${target[@]}" -O3 -fPIC -pthread -c tests/aarch64/rmw.c -o "$tmp/rmw.o"
aarch64-linux-gnu-objdump -dr "$tmp/rmw.o" >"$tmp/rmw.s"
for op in ldaxrb ldaxrh ldaxr ldxr stlxrb stlxrh stlxr stxr clrex dmb; do
    grep -qw "$op" "$tmp/rmw.s"
done
test -z "$(aarch64-linux-gnu-nm -u "$tmp/rmw.o")"
aarch64-linux-gnu-gcc -static -O2 -pthread tests/aarch64/rmw-check.c "$tmp/rmw.o" -o "$tmp/rmw"
timeout 30 qemu-aarch64-static -cpu cortex-a53 "$tmp/rmw"
for opt in -fmath-errno -fno-math-errno; do
    "${target[@]}" -O3 "$opt" -c tests/aarch64/round.c -o "$tmp/round.o"
    aarch64-linux-gnu-objdump -dr "$tmp/round.o" >"$tmp/round.s"
    if [[ $opt == -fno-math-errno ]]; then
        test "$(grep -c frintx "$tmp/round.s")" = 3
        test -z "$(aarch64-linux-gnu-nm -u "$tmp/round.o")"
    else
        grep -q 'R_AARCH64_CALL26.*lrintf' "$tmp/round.s"
    fi
    aarch64-linux-gnu-gcc -static -O2 -fno-builtin tests/aarch64/round-check.c "$tmp/round.o" -lm -o "$tmp/round"
    qemu-aarch64-static "$tmp/round"
done
"${target[@]}" -O2 -march=armv8.2-a -mtune=cortex-x3 -c tests/aarch64/rmw.c -o "$tmp/lse.o"
aarch64-linux-gnu-objdump -dr "$tmp/lse.o" >"$tmp/lse.s"
for op in casalb casalh casal ldadd ldsetal ldclrl ldeora swpl; do
    grep -qw "$op" "$tmp/lse.s"
done
if grep -Eq 'ldaxr|stlxr' "$tmp/lse.s"; then exit 1; fi
aarch64-linux-gnu-readelf -WS "$tmp/lse.o" | grep -E ' \.text +PROGBITS .* 32$'
aarch64-linux-gnu-gcc -static -O2 -pthread tests/aarch64/rmw-check.c "$tmp/lse.o" -o "$tmp/lse"
timeout 30 qemu-aarch64-static -cpu max "$tmp/lse"
tests/aarch64/atomic-order.sh
tests/aarch64/atomic-pointer.sh
tests/aarch64/exclusive-asm.sh
"${target[@]}" -O2 -march=armv8.2-a -falign-functions=16 -mtune=cortex-x3 \
    -c tests/aarch64/crc32.c -o "$tmp/crc32.o"
aarch64-linux-gnu-readelf -WS "$tmp/crc32.o" | grep -E ' \.text +PROGBITS .* 16$'
aarch64-linux-gnu-gcc -static -O2 tests/aarch64/crc32-check.c "$tmp/crc32.o" -o "$tmp/crc32"
qemu-aarch64-static -cpu max "$tmp/crc32"
echo 'unsigned f(unsigned x) { return __builtin_aarch64_crc32w(123,x); }' >"$tmp/need-crc.c"
if "${target[@]}" -march=armv8.2-a -march=armv8-a -c "$tmp/need-crc.c" -o "$tmp/need-crc.o" 2>"$tmp/err"; then
    exit 1
fi
test ! -e "$tmp/need-crc.o"
# Ordinary strict-alignment loads can be expanded into bytes. Relaxed
# atomic loads and stores still require one naturally aligned access.
cat >"$tmp/relaxed.c" <<'SRC'
long fetch_long(long *p) { return __atomic_load_n(p, __ATOMIC_RELAXED); }
void put_long(long *p, long v) { __atomic_store_n(p, v, __ATOMIC_RELAXED); }
long fetch_short(short *p) { return __atomic_load_n(p, __ATOMIC_RELAXED); }
void put_short(short *p, long v) { __atomic_store_n(p, v, __ATOMIC_RELAXED); }
SRC
"${target[@]}" -O2 -mstrict-align -c "$tmp/relaxed.c" -o "$tmp/relaxed.o"
aarch64-linux-gnu-objdump -d "$tmp/relaxed.o" >"$tmp/relaxed.s"
for op in 'ldr.*x8, \[x8\]' 'str.*x8, \[x3\]' 'ldrh.*w8, \[x8\]' 'strh.*w8, \[x3\]'; do
    grep -E "$op" "$tmp/relaxed.s"
done
cat >"$tmp/relaxed-main.c" <<'SRC'
extern long fetch_long(long *), fetch_short(short *);
extern void put_long(long *,long), put_short(short *,long);
int main(void) {
    long x = 0;
    short s = 0;
    put_long(&x, -1234567890123L);
    put_short(&s, -1031);
    return fetch_long(&x) != -1234567890123L || fetch_short(&s) != -1031;
}
SRC
aarch64-linux-gnu-gcc -static "$tmp/relaxed-main.c" "$tmp/relaxed.o" -o "$tmp/relaxed"
qemu-aarch64-static "$tmp/relaxed"
"${target[@]}" -O2 -mgeneral-regs-only -mstrict-align -c tests/aarch64/system.c -o "$tmp/system.o"
aarch64-linux-gnu-objdump -d "$tmp/system.o" >"$tmp/system.s"
for op in ldarb ldarh ldar stlrb stlrh stlr sp_el0 tpidr_el0 yield; do
    grep -iw "$op" "$tmp/system.s"
done
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/system-check.c "$tmp/system.o" -o "$tmp/system"
qemu-aarch64-static "$tmp/system"
for bad in 's/sp_el0/invalid_reg/' 's/ldarb/ldaxrb/' 's/"rZ"/"w"/' \
           's/(13) << 12/(16) << 12/' 's/0xd5200000/0xd5000000/'; do
    sed "$bad" tests/aarch64/system.c >"$tmp/invalid.c"
    if "${target[@]}" -O2 -c "$tmp/invalid.c" -o "$tmp/invalid-system.o"; then exit 1; fi
    test ! -e "$tmp/invalid-system.o"
done
"${target[@]}" -O3 -fno-math-errno -fno-trapping-math -c tests/aarch64/classify.c -o "$tmp/classify.o"
test -z "$(aarch64-linux-gnu-nm -u "$tmp/classify.o")"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/classify-check.c "$tmp/classify.o" -o "$tmp/classify"
qemu-aarch64-static "$tmp/classify"

for source in count count-control; do
    "${target[@]}" -O2 -mgeneral-regs-only -Werror=return-type \
        -c "tests/aarch64/$source.c" -o "$tmp/$source.o"
done
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/count-check.c \
    "$tmp/count.o" "$tmp/count-control.o" -o "$tmp/count"
qemu-aarch64-static "$tmp/count"

"${target[@]}" -O2 -c tests/aarch64/callback.c -o "$tmp/callback.o"
aarch64-linux-gnu-gcc -O2 -static tests/aarch64/callback-check.c \
    "$tmp/callback.o" -o "$tmp/callback"
qemu-aarch64-static "$tmp/callback"
