#!/usr/bin/env bash
# CPU-only replay and independent Clang object controls.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff \
    tests/aarch64/retained-callback.cpp -o "$tmp/emit"
cd "$tmp"
cat >sample.c <<'C'
int start(void) { return 1; }
static void *keep_fn __attribute__((used,section(".links"))) = start;
static int fallback(void) { return 7; }
int (*slot)(void) = fallback;
static void *keep_ptr __attribute__((used,section(".links"))) = &slot;
C
ident=$(clang --version | sed -n '1p')
for mode in 0 5; do
    sig=-faddrsig
    if ((mode)); then sig=-fno-addrsig; fi
    ./emit "$mode" "$ident" > candidate.o
    clang --target=aarch64-linux-gnu -O2 -fno-pie -mgeneral-regs-only -fno-omit-frame-pointer \
        -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-optimize-sibling-calls "$sig" \
        -mbranch-protection=pac-ret -falign-functions=8 -fpatchable-function-entry=4,2 \
        -c sample.c -o control.o
    cmp candidate.o control.o
done
for variant in 1 2 3 4 6; do ./emit "$variant" "$ident" >/dev/null; done
