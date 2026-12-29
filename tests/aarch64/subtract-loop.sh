#!/bin/bash
# Compare each selected leaf against the local Clang AArch64 backend.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/groups.c" <<'SRC'
typedef unsigned long U;
static inline unsigned consume(U available, unsigned unit, U *left) {
    unsigned groups = 0;
    while (available >= unit) {
        __asm__("" : "=r"(available) : "0"(available));
        available -= unit;
        groups++;
    }
    *left = available;
    return groups;
}
unsigned split(U length, unsigned block, U *tail) {
    return consume(length, block, tail);
}

#define COUNT(name, type, start, step, cond, qualifier, result) \
unsigned name(U budget, type cost, U *balance) { \
    unsigned score = start; \
    while (budget cond cost) { \
        __asm__ qualifier ("" : "=r"(budget) : "0"(budget)); \
        budget -= cost; \
        score += step; \
    } \
    *balance = result; \
    return score; \
}
COUNT(points, unsigned, 17, 3, >=, , budget)
COUNT(credit, U, 42, 5, >=, , budget)
COUNT(strict, unsigned, 17, 3, >, , budget)
COUNT(changed, U, 42, 5, >=, , cost)
COUNT(ordered, unsigned, 17, 3, >=, volatile, budget)

unsigned clobber(U budget, unsigned cost, U *balance) {
    unsigned n = 0;
    while (budget >= cost) {
        __asm__("" : "=r"(budget) : "0"(budget) : "memory");
        budget -= cost;
        n++;
    }
    *balance = budget;
    return n;
}
SRC
cat >"$tmp/adjust.c" <<'SRC'
typedef unsigned long U;
static inline unsigned measure(U amount, U size, U *tail) {
    unsigned n = 0;
    while (amount >= size) {
        __asm__("" : "=r"(amount) : "0"(amount));
        amount -= size;
        n++;
    }
    *tail = amount;
    return n;
}
unsigned reversed(U a, U b, U *p) {
    return measure(b, a, p);
}
SRC
flags=(--target=aarch64-linux-gnu -O2 -mgeneral-regs-only -fno-PIE
       -fno-asynchronous-unwind-tables -fno-unwind-tables -mbranch-protection=pac-ret
       -fno-optimize-sibling-calls -fstack-protector-strong -fpatchable-function-entry=4,2)
clang "${flags[@]}" -c "$tmp/groups.c" -o "$tmp/clang.o"
"${GPUCC:-./build/gpucc}" --elf-layout=llvm "${flags[@]}" -c "$tmp/groups.c" -o "$tmp/gpu.o"
"${GPUCC:-./build/gpucc}" --elf-layout=llvm "${flags[@]}" -c "$tmp/adjust.c" -o "$tmp/adjust.o"

# Ignore addresses, padding between functions and register alias spelling.
words() {
    aarch64-linux-gnu-objdump -d --disassemble="$2" "$1" |
        awk '/^[[:space:]]*[[:xdigit:]]+:/ && length($2)==8 {print $2}'
}
for fn in split points credit; do
    words "$tmp/clang.o" "$fn" >"$tmp/reference"
    words "$tmp/gpu.o" "$fn" >"$tmp/candidate"
    test -s "$tmp/reference"
    diff -u "$tmp/reference" "$tmp/candidate"
done
if aarch64-linux-gnu-nm "$tmp/gpu.o" | grep -w consume; then exit 1; fi
for fn in strict changed ordered clobber; do
    aarch64-linux-gnu-objdump -d --disassemble="$fn" "$tmp/gpu.o" >"$tmp/asm"
    grep -Eq 'stp[[:space:]]+x29, x30' "$tmp/asm"
done
aarch64-linux-gnu-objdump -dr --disassemble=reversed "$tmp/adjust.o" >"$tmp/asm"
grep -Eq '[[:space:]]bl[[:space:]]' "$tmp/asm"
