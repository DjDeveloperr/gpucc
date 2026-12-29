#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/internal.c" <<'SRC'
static int helper(int);
static int second(int);
extern int external(int);
int helper(int x) { return x+2; }
extern int second(int x) { return x+4; }
int external(int x) { return x+8; }
int run(int x) { return helper(x)+second(x)+external(x); }
SRC
cat >"$tmp/check.c" <<'SRC'
extern int run(int), external(int);
int helper(int x) { return x; }
int second(int x) { return x; }
int main(void) { return run(3)!=23 || external(1)!=9; }
SRC
for layout in gnu llvm; do
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -fPIC -ffunction-sections \
        --elf-layout="$layout" -c "$tmp/internal.c" -o "$tmp/internal.o"
    aarch64-linux-gnu-nm "$tmp/internal.o" >"$tmp/symbols"
    grep ' t helper$' "$tmp/symbols"
    grep ' t second$' "$tmp/symbols"
    grep ' T external$' "$tmp/symbols"
    aarch64-linux-gnu-gcc -static "$tmp/internal.o" "$tmp/check.c" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
done
