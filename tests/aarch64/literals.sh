#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu
        -O3 -fPIC -fdata-sections -c)
cat >"$tmp/data.c" <<'SRC'
const char *labels[] = { "second", "a mutable pointer" };
const char *const words[] = {
    [4] = "more than eight", [0] = "first", [3] = "", [2] = "second", [1] = "second",
};
SRC
cat >"$tmp/mixed.c" <<'SRC'
struct item { const char *name; const int **values; };
extern const int one, two;
static const int *items[] = { &one, &two };
const struct item pairs[] = { { "this", items + 1 }, { "that", items }, { "this", items } };
SRC
cat >"$tmp/code.c" <<'SRC'
const char *const descriptor = "object";
const char *label(void) { return "direct"; }
extern const char *observe(const char *);
const char *forward(void) { return observe("forwarded"); }
SRC
cat >"$tmp/embedded.c" <<'SRC'
const char *embedded_code(void) { return "A\0B"; }
const char *const embedded[] = { "abc\0xyz", "plain" };
SRC
cat >"$tmp/interior.c" <<'SRC'
const char *const suffix[] = { "different" + 3, "ordinary" };
SRC
cat >"$tmp/check.c" <<'SRC'
#include <string.h>
struct item { const char *name; const int **values; };
const int one = 1, two = 2;
extern const struct item pairs[];
extern const char *labels[];
extern const char *const descriptor;
extern const char *label(void), *forward(void), *embedded_code(void);
const char *observe(const char *s) { return s; }
extern const char *const words[], *const embedded[], *const suffix[];
int main(void) {
    if (strcmp(descriptor, "object") || strcmp(label(), "direct") ||
        strcmp(forward(), "forwarded") || memcmp(embedded_code(), "A\0B", 4)) return 7;
    if (strcmp(pairs[0].name, "this") || strcmp(pairs[1].name, "that") ||
        strcmp(pairs[2].name, "this") || *pairs[0].values != &two ||
        *pairs[1].values != &one || pairs[1].values != pairs[2].values) return 5;
    *pairs[1].values = &two;
    if (*pairs[2].values != &two) return 6;
    if (strcmp(labels[0], "second") || strcmp(labels[1], "a mutable pointer")) return 4;
    labels[0] = "changed";
    if (strcmp(words[0], "first") || strcmp(words[1], "second") ||
        strcmp(words[2], "second") || words[3][0] || strcmp(words[4], "more than eight")) return 1;
    if (memcmp(embedded[0], "abc\0xyz", 8) || strcmp(embedded[1], "plain")) return 2;
    if (strcmp(suffix[0], "ferent") || strcmp(suffix[1], "ordinary")) return 3;
}
SRC
for layout in gnu llvm; do
    for unit in data mixed code embedded interior; do
        "${target[@]}" --elf-layout="$layout" "$tmp/$unit.c" -o "$tmp/$unit.o"
        aarch64-linux-gnu-readelf -SW "$tmp/$unit.o" >"$tmp/sections"
        if [[ $unit == data && $layout == gnu ]]; then
            grep -F '.rodata.str1.8' "$tmp/sections"
            grep -F '.data.rel.local.labels' "$tmp/sections"
        elif [[ $unit == mixed && $layout == gnu ]]; then
            grep -F '.rodata.str1.8' "$tmp/sections"
            grep -F '.data.rel.items' "$tmp/sections"
        elif [[ $unit == data || $unit == mixed || ( $unit == code && $layout == llvm ) ]]; then
            grep -F '.rodata.str1.1' "$tmp/sections"
        elif grep -F '.rodata.str1.' "$tmp/sections"; then exit 1; fi
    done
    aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/"*.o -o "$tmp/test"
    timeout 15 qemu-aarch64-static "$tmp/test"
done
