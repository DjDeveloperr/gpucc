#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -Werror=pointer-arith -O2 -c)
cat >"$tmp/input.c" <<'SRC'
struct entry { int id; unsigned char tag; };
extern struct entry *lookup(int);
extern short narrow(int);
#define select(x) _Generic((x), int: lookup, default: narrow)
unsigned pointer_width(int i) { return sizeof(__typeof__(select(i)(i))); }
unsigned member_width(int i) { return sizeof(__typeof__(select(i)(i)->tag)); }
unsigned short_width(long i) { return sizeof(__typeof__(select(i)(i))); }
unsigned chosen(int i) { return sizeof(__typeof__(__builtin_choose_expr(0, lookup, narrow)(i))); }
int value(int i) {
    __typeof__(select(i)(i)) item = select(i)(i);
    return item->id;
}
SRC
cat >"$tmp/check.c" <<'SRC'
struct entry { int id; unsigned char tag; };
static unsigned calls;
struct entry *lookup(int x) {
    static struct entry entry;
    ++calls;
    entry.id=x+3;
    return &entry;
}
short narrow(int x) { ++calls; return x; }
extern unsigned pointer_width(int), member_width(int), short_width(long), chosen(int);
extern int value(int);
int main(void) {
    if (pointer_width(1)!=8 || short_width(1)!=2 || member_width(3)!=1 || chosen(4)!=2) return 1;
    if (calls || value(42)!=45 || calls!=1) return 2;
}
SRC
"${target[@]}" "$tmp/input.c" -o "$tmp/input.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/input.o" -o "$tmp/test"
timeout 15 qemu-aarch64-static "$tmp/test"
cat >"$tmp/bad.c" <<'SRC'
extern int f(int);
int size(int x) { return sizeof(__typeof__(_Generic(x, int: f))); }
SRC
if "${target[@]}" "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/log"; then exit 1; fi
grep -F '[-Werror=pointer-arith]' "$tmp/log"
test ! -e "$tmp/bad.o"
