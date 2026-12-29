#!/usr/bin/env bash
# Compare individual data sections regardless of symbol and section order.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/objects.c" <<'SRC'
struct gate { unsigned phase; };
struct group { struct gate g; unsigned long slots[3]; };
static struct gate latch = {0};
struct group empty = { .g = {0}, .slots = {0,0,0} };
struct group end_set = { .slots = {0,0,1} };
struct gate weaker __attribute__((aligned(4))) = {0};
struct gate strong __attribute__((aligned(32))) = {0};
union state { unsigned code; char bytes[4]; } pending = {0};
const struct gate immutable = {0};
unsigned long total = 0;
_Thread_local struct gate local = {0};
struct gate *address = &latch;
double minus_zero = -0.0;
unsigned char odd[13] = {0};
unsigned char tail[13] = {[12] = 1};
unsigned pinned __attribute__((section(".keep"))) = 0;
SRC

inspect() {
    aarch64-linux-gnu-readelf -SW "$1" |
        sed -E 's/^ *\[ *[0-9]+\] +//' |
        awk '$1 ~ /^\.(bss|data|rodata|tbss|tdata)\./ || $1 == ".keep" {
            print $1, $2, $5, $7, $NF
        }' | sort
    aarch64-linux-gnu-readelf -Wr "$1" | grep -q R_AARCH64_ABS64
}

for opt in -O3 -Os; do
    flags=("$opt" -fPIC -fvisibility=hidden -fdata-sections -c "$tmp/objects.c")
    aarch64-linux-gnu-gcc "${flags[@]}" -o "$tmp/reference.o"
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu --elf-layout=gnu \
        "${flags[@]}" -o "$tmp/actual.o"
    inspect "$tmp/reference.o" >"$tmp/reference"
    inspect "$tmp/actual.o" >"$tmp/actual"
    diff -u "$tmp/reference" "$tmp/actual"
done
