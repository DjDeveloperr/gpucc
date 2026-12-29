#!/bin/bash
set -euo pipefail
"$(dirname "$0")/dwarf-line.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
cat >"$tmp/first.h" <<'SRC'
#define SCALE 3

int scale(int x) { return x*SCALE; }
SRC
cat >"$tmp/first.c" <<'SRC'
#include "first.h"

int step(int x)
{
    return scale(x)+1;
}
SRC
cat >"$tmp/second.c" <<'SRC'
extern int step(int);

int main(void) { return step(9)!=28; }
SRC
for layout in native llvm gnu; do
    flags=(-g -gdwarf-4 -fcf-protection=none -fuse-ld=lld -ffunction-sections -O2)
    if [[ $layout != native ]]; then flags+=("--elf-layout=$layout" -fpatchable-function-entry=4,2); fi
    for src in first second; do
        "${target[@]}" "${flags[@]}" -c "$tmp/$src.c" -o "$tmp/$src.o"
        if command -v llvm-dwarfdump >/dev/null; then
            llvm-dwarfdump --verify "$tmp/$src.o"
        fi
    done
    aarch64-linux-gnu-gcc -nostdlib -Wl,-e,main -static "$tmp/first.o" "$tmp/second.o" -o "$tmp/debug"
    if command -v llvm-dwarfdump >/dev/null; then
        llvm-dwarfdump --verify "$tmp/debug"
    fi
    aarch64-linux-gnu-readelf --debug-dump=info "$tmp/debug" >"$tmp/info"
    grep 'DW_AT_name.*scale$' "$tmp/info"
    grep 'DW_AT_name.*step$' "$tmp/info"
    grep 'DW_AT_name.*main$' "$tmp/info"
    aarch64-linux-gnu-nm "$tmp/debug" >"$tmp/symbols"
    for entry in scale:first.h:3 step:first.c:4 main:second.c:3; do
        addr=$(awk -v symbol="${entry%%:*}" '$3==symbol {print $1}' "$tmp/symbols")
        test -n "$addr"
        aarch64-linux-gnu-addr2line -e "$tmp/debug" "$addr" | grep -F "/${entry#*:}"
    done
    aarch64-linux-gnu-gcc -static -Wl,--gc-sections "$tmp/first.o" "$tmp/second.o" -o "$tmp/linked"
    qemu-aarch64-static "$tmp/linked"
done
"${target[@]}" -gdwarf-4 -g -g0 -c "$tmp/first.c" -o "$tmp/none.o"
aarch64-linux-gnu-readelf -WS "$tmp/none.o" >"$tmp/sections"
if grep -q '\.debug_' "$tmp/sections"; then exit 1; fi
if command -v ld.lld >/dev/null; then
    echo 'int main(void) { return 0; }' >"$tmp/link.c"
    "${target[@]}" -g -static -fuse-ld=lld "$tmp/link.c" -o "$tmp/lld"
    aarch64-linux-gnu-readelf -p .comment "$tmp/lld" >"$tmp/comments"
    grep 'Linker: LLD' "$tmp/comments"
    qemu-aarch64-static "$tmp/lld"
fi
