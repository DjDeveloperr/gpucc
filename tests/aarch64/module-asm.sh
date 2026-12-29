#!/bin/bash
# Exercise relative references, repeated string sections, assembler-only
# imports, and more than 64 file-scope asm statements in a single TU.
set -euo pipefail
cc=$(realpath "${GPUCC:-./build/gpucc}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
cat >exports.c <<'SRC'
static const char first[] __attribute__((used,section(".meta"),aligned(1))) = "before";
extern int second_value;
asm(".section \"names\",\"aMS\",%progbits,1\n"
    "name_a:\n.asciz \"alpha\"\nspace_a:\n.asciz \"\"\n.previous\n"
    ".section \"records\", \"a\"\n.balign 4\nentry_a:\n"
    ".long first_value- .\n.long name_a- .\n.long space_a- .\n.previous");
asm(".section \"attributes+a\",\"a\"\nflag_a:\n.byte 0x01\n.previous");
static const char last[] __attribute__((used,section(".meta"),aligned(1))) = "after";
asm(".section \"names\",\"aMS\",%progbits,1\n"
    "name_b:\n.asciz \"beta\"\nspace_b:\n.asciz \"module:example\"\n.previous\n"
    ".section \"records\", \"a\"\n.balign 4\nentry_b:\n"
    ".long second_value - .\n.long name_b - .\n.long space_b - .\n.previous");
SRC
for ((i=0;i<70;++i)); do
    printf 'asm(".section \\"attributes+%d\\",\\"a\\"; flag_%d: .byte %d; .previous");\n' "$i" "$i" "$i" >>exports.c
done
cat >read.c <<'SRC'
#include <stdint.h>
#include <string.h>
int first_value, second_value;
extern const int32_t __start_records[], __stop_records[];
static const void *resolve(int index) {
    const int32_t *p = __start_records + index;
    return (const void *)((uintptr_t)p + *p);
}
int main(void) {
    if (__stop_records - __start_records != 6) return 1;
    if (resolve(0) != &first_value || resolve(3) != &second_value) return 2;
    if (strcmp(resolve(1),"alpha") || strcmp(resolve(2),"")) return 3;
    if (strcmp(resolve(4),"beta") || strcmp(resolve(5),"module:example")) return 4;
    return 0;
}
SRC
flags=(--target=aarch64-linux-gnu -O2 -mbranch-protection=pac-ret -fno-unwind-tables -fno-asynchronous-unwind-tables)
clang "${flags[@]}" -c exports.c -o reference.o
ident=$(clang --version | sed -n '1p')
for layout in native llvm; do
    opts=()
    if [[ $layout == llvm ]]; then opts=(--elf-layout=llvm --elf-ident="$ident"); fi
    for i in 1 2 3; do
        "$cc" "${flags[@]}" "${opts[@]}" -c exports.c -o "$i.o"
        cmp 1.o "$i.o"
    done
    aarch64-linux-gnu-gcc -static read.c 1.o -o read
    timeout 10 qemu-aarch64-static ./read
    if [[ $layout == llvm ]]; then cmp reference.o 1.o; fi
done
for stmt in '.byte 256' '.byte 012' '.long missing' '.long value + .' '.balign 3' \
            '.byte 1; test_label: .byte 2' '.byte 1; .previous; nop' '.byte 1 garbage'; do
    printf 'asm(".section \\"data_test\\",\\"a\\"; test_label: %s; .previous");\n' "$stmt" >bad.c
    if "$cc" "${flags[@]}" -c bad.c -o bad.o 2>error.log; then exit 1; fi
    grep -F 'unsupported assembly' error.log
    test ! -e bad.o
done

# A file-scope statement that exceeds the scratch space must fail even
# when other functions in the translation unit can be discarded.
python3 - <<'PY'
with open('oversize.c', 'w') as out:
    print('static int unused(void) { return 3; }', file=out)
    print('asm(' + '"        " '*4096 + '"nop");', file=out)
    print('int live(void) { return 0; }', file=out)
PY
if "$cc" "${flags[@]}" -c oversize.c -o bad.o 2>error.log; then exit 1; fi
grep -F 'unsupported assembly' error.log
test ! -e bad.o
