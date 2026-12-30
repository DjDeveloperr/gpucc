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
# Exercise both sides of the parallel table scan, including transitions
# to scalar statements and relocations that straddle source ranges.
cat >tables.S <<'SRC'
.section .rodata,"a"
.globl offsets
.balign 4
offsets:
.long 0xff123456
.incbin "resources/payload one.bin", 1, 3
.balign 4
.short 65535
.short 0
SRC
# Blank and whitespace-only lines are also produced at expansion chunk
# boundaries. Falling back to a separate scalar operation after each would
# exhaust the operation limit, even though these rows form one table.
printf '.long start_point - . + (%s)\n\n \t\n' {0..2047} >>tables.S
printf '.short %s\n' {63..0} >>tables.S
cat >>tables.S <<'SRC'
.long second_point - .
.size offsets, . - offsets
.globl tail
tail:
.incbin "resources/payload one.bin", 4, 1
.size tail, . - tail
.section .init.fixups,"a"
.balign 4
.long start_point - . + 4
.long second_point - . + 12
SRC
flags=(--target=aarch64-linux-gnu -Iresources -fintegrated-as)
for unit in packed split page blob tables many; do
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
            '.short 65536' '.long 0x100000000' '.long ext - . + (3' '.long ext - . + 2147483648' \
            '.incbin "payload.bin",4,1' '.incbin "payload.bin",5,0' '.incbin "payload.bin",1,4' \
            '.incbin "payload.bin",0,2,1' '.size x, . - x' $'x:\n.size x, . - y' \
            '.byte 12 junk' '.text' 'ret'; do
    printf '.section .rodata,"a"\n.byte 1\n%s\n' "$stmt" >bad.S
    if "$cc" "${flags[@]}" -c bad.S -o bad.o 2>error.log; then exit 1; fi
    grep -E 'invalid data assembly|invalid \.incbin range|missing or oversized' error.log
    test ! -e bad.o
done
# A malformed row within a long series must stop the entire translation.
sed 's/ + (411)$/ + (411) garbage/' tables.S >bad.S
if "$cc" "${flags[@]}" -c bad.S -o bad.o 2>error.log; then exit 1; fi
grep 'invalid data assembly' error.log
test ! -e bad.o
# A nonempty macro cannot be silently discarded after the data.
sed '/.macro optional_flags/a\    nop' page.S >bad.S
if "$cc" "${flags[@]}" -c bad.S -o bad.o 2>error.log; then exit 1; fi
grep 'invalid data assembly' error.log
test ! -e bad.o
