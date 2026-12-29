#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu --no-default-config -O2
        -Werror=unused-command-line-argument)
cat >"$tmp/div.c" <<'SRC'
#ifdef __NO_TRAPPING_MATH__
#error unexpected nontrapping mode
#endif
double quotient(double x, double y, int active) {
    if (active) return x / y;
    return x;
}
SRC
cat >"$tmp/check.c" <<'SRC'
#include <assert.h>
#include <fenv.h>
#include <math.h>
extern double quotient(double, double, int);
int main(void) {
    assert(!feclearexcept(FE_ALL_EXCEPT));
    assert(quotient(1, 0, 0) == 1);
    assert(!fetestexcept(FE_ALL_EXCEPT));
    assert(isinf(quotient(1, 0, 1)));
    assert(fetestexcept(FE_DIVBYZERO));
    assert(!feclearexcept(FE_ALL_EXCEPT));
    assert(isnan(quotient(0, 0, 1)));
    assert(fetestexcept(FE_INVALID));
}
SRC
"${target[@]}" -fno-trapping-math -ffp-exception-behavior=maytrap -c "$tmp/div.c" -o "$tmp/div.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/div.o" -lm -o "$tmp/check"
timeout 10 qemu-aarch64-static "$tmp/check"
cat >"$tmp/mode.c" <<'SRC'
#if __NO_TRAPPING_MATH__ == 1
int nontrapping_enabled;
#else
int wrong_mode;
#endif
SRC
"${target[@]}" -ffp-exception-behavior=maytrap -fno-trapping-math -E -P "$tmp/mode.c" >"$tmp/mode.i"
grep -F 'nontrapping_enabled' "$tmp/mode.i"
if "${target[@]}" -ffp-exception-behavior=unknown -c "$tmp/div.c" -o "$tmp/bad.o"; then exit 1; fi
test ! -e "$tmp/bad.o"
