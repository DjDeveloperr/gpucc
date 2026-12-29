#!/bin/bash
# Exercise assembly directly from sources with an external binary dependency.
set -euo pipefail
cc=$(realpath "${GPUCC:-./build/gpucc}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir resources
printf '\0\377\0\n\007' >'resources/payload one.bin'
printf '\021\022\023' >payload.bin
cat >resources/layout.h <<'SRC'
#ifndef __ASSEMBLER__
#error assembly preprocessing required
#endif
#define BOUNDARY 32
SRC
cat >blob.S <<'SRC'
#include "layout.h"
.section .rodata,"a"
.balign BOUNDARY
.global resource_begin
resource_begin:
.incbin "resources/payload one.bin"
.global resource_end
resource_end:
.balign BOUNDARY
SRC
cat >many.S <<'SRC'
.section .rodata, "a"
.balign 128
.globl data_begin
data_begin:
.byte 15
.incbin "payload.bin"
.zero 5
.balign 8
.global data_end
data_end:
.incbin "resources/payload one.bin"
SRC
flags=(--target=aarch64-linux-gnu -Iresources -fintegrated-as)
for unit in blob many; do
    clang "${flags[@]}" -c "$unit.S" -o reference.o
    for i in 1 2 3; do
        "$cc" "${flags[@]}" --elf-layout=llvm -MMD -MP -MF deps.d -c "$unit.S" -o "$i.o"
        cmp "$i.o" reference.o
    done
    grep -F 'resources/payload\ one.bin' deps.d
    if [[ $unit == blob ]]; then grep -F layout.h deps.d; fi
done
# Never reuse the last object when the external payload changes.
printf '\036' >>payload.bin
"$cc" "${flags[@]}" -c many.S -o updated.o
if cmp -s updated.o reference.o; then exit 1; fi
clang "${flags[@]}" -c many.S -o reference.o
cmp updated.o reference.o
"$cc" "${flags[@]}" -E -P blob.S -o blob.i
grep -E '\.balign[[:space:]]+32' blob.i
for stmt in '.incbin "missing"' '.incbin "payload.bin",1' '.balign 3' '.balign 0' \
            '.global missing' 'undeclared:' '.byte 040' '.byte 256' '.zero 9999999999' \
            '.byte 12 junk' '.text' 'ret'; do
    printf '.section .rodata,"a"\n.byte 1\n%s\n' "$stmt" >bad.S
    if "$cc" "${flags[@]}" -c bad.S -o bad.o 2>error.log; then exit 1; fi
    grep -E 'invalid data assembly|missing, empty or oversized' error.log
    test ! -e bad.o
done
