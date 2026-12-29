#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/data.c" <<'SRC'
typedef unsigned short word;
struct segment { const word *words; unsigned size; };
struct row { const struct segment *parts; const word *index; };
static const word shared[] = { 123, 456 };
const struct row rows[] = {
    [3] = { .parts = (const struct segment []){{shared,2}, {0,1}},
            .index = (const word []){5, 6, 7} },
    [0] = { (const struct segment []){{(const word[]){99,101},2}},
            (const word [4]){[3]=42} },
    [1] = { (const struct segment []){{shared,2}},
            ((const word []){7,11,13}) + 1 },
    [2] = { (const struct segment []){{0,77}},
            (const word []){[2]=2026} },
};
word *edit = (word[]){17,23};
word *other = (word[]){17,23};
const struct segment *single = &(const struct segment){shared,2};
SRC
cat >"$tmp/check.c" <<'SRC'
typedef unsigned short word;
struct segment { const word *words; unsigned size; };
struct row { const struct segment *parts; const word *index; };
extern const struct row rows[];
extern word *edit, *other;
extern const struct segment *single;
int main(void) {
    if (rows[0].parts->words[1]!=101 || rows[0].index[1] || rows[0].index[3]!=42) return 1;
    if (rows[1].parts->size!=2 || rows[1].index[0]!=11 || rows[1].index[1]!=13) return 2;
    if (rows[2].parts->size!=77 || rows[2].index[2]!=2026 || rows[2].index[0]) return 3;
    if (rows[3].parts[0].words[1]!=456 || rows[3].parts[1].words || rows[3].index[2]!=7) return 4;
    if (single->words!=rows[1].parts->words || single->size!=2) return 5;
    if (other==edit || *edit!=17 || edit[1]!=23) return 6;
    edit[1]=88;
    return other[1]!=23;
}
SRC
for layout in gnu llvm default; do
    flags=()
    if [[ $layout != default ]]; then flags=(--elf-layout="$layout" -fdata-sections); fi
    for run in 1 2 3; do
        "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O3 -fPIC "${flags[@]}" \
            -c "$tmp/data.c" -o "$tmp/$run.o"
        cmp "$tmp/1.o" "$tmp/$run.o"
    done
    aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/1.o" -o "$tmp/test"
    timeout 15 qemu-aarch64-static "$tmp/test"
done
