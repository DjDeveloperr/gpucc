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
touch empty.bin
cat >packed.S <<'SRC'
.section ".init.rodata","a",%progbits
.align 8
.globl packed_data
packed_data:
table_start:
part_start:
.incbin "resources/payload one.bin"
part_end:
.incbin "empty.bin"
table_end:
.align 8
.globl total
total:
.quad table_end - table_start
.align 8
.globl partial
partial:
.quad part_end - part_start
SRC
cat >split.S <<'SRC'
.section .init.image,"a"
begin:
.incbin "resources/payload one.bin"
end:
.section .init.image.info,"a"
.globl image_size, negative_size
image_size:
.quad end - begin
negative_size:
.long begin - end
SRC
cat >page.S <<'SRC'
.macro only_when_used arg
    .word \arg
.endm
.irp n,0,1,2
.equ .Lindex_\n, \n
.endr
.macro optional_flags, feat=0
.endm
.globl page_start, page_end
.section .rodata
.balign (1 << 14)
page_start:
.incbin "resources/payload one.bin"
.balign (1 << 14)
page_end:
.previous
optional_flags
SRC
flags=(--target=aarch64-linux-gnu -Iresources -fintegrated-as)
for unit in packed split page blob many; do
    clang "${flags[@]}" -c "$unit.S" -o reference.o
    for i in 1 2 3; do
        "$cc" "${flags[@]}" --elf-layout=llvm -MMD -MP -MF deps.d -c "$unit.S" -o "$i.o"
        cmp "$i.o" reference.o
    done
    grep -F 'resources/payload\ one.bin' deps.d
    if [[ $unit == packed ]]; then grep -F empty.bin deps.d; fi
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
            '.global missing' '.align 17' '.quad x - y' $'again:\nagain:' $'a:\n.section .init.x,"a"\nb:\n.quad b-a' '.byte 040' '.byte 256' '.zero 9999999999' \
            '.byte 12 junk' '.text' 'ret'; do
    printf '.section .rodata,"a"\n.byte 1\n%s\n' "$stmt" >bad.S
    if "$cc" "${flags[@]}" -c bad.S -o bad.o 2>error.log; then exit 1; fi
    grep -E 'invalid data assembly|missing or oversized' error.log
    test ! -e bad.o
done
# A nonempty macro cannot be silently discarded after the data.
sed '/.macro optional_flags/a\    nop' page.S >bad.S
if "$cc" "${flags[@]}" -c bad.S -o bad.o 2>error.log; then exit 1; fi
grep 'invalid data assembly' error.log
test ! -e bad.o
