#!/bin/bash
# CPU-only proof checks and execution of the selected instruction sequences.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -ffunction-sections -Wl,--gc-sections \
    -Icoff -I../../src predicate.cpp -o "$tmp/predicate"
"$tmp/predicate" >"$tmp/membership.S"
cat >"$tmp/check.c" <<'SRC'
#include <stdint.h>
extern struct entry { unsigned (*fn)(unsigned); uint64_t mask; } cases[];
int main(void) {
    for (struct entry *p=cases; p->fn; ++p) {
        for (unsigned x=0; x<256; ++x)
            if (p->fn(x)!=(x<64 && ((p->mask>>x)&1))) return 1;
        if (p->fn(~0u) || p->fn(0x80000000u) || p->fn(0xffffffc0u)) return 2;
    }
}
SRC
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/membership.S" -o "$tmp/check"
qemu-aarch64-static "$tmp/check"
