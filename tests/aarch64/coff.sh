#!/usr/bin/env bash
# No GPU by default. Pass the gpucc executable to exercise end-to-end emission.
set -euo pipefail
cd "$(dirname "$0")/../.."
src=tests/aarch64/coff
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=--target=aarch64-w64-mingw32
opts=("$target" -O3 -ffreestanding -fno-addrsig -c)
clang "${opts[@]}" "$src/fixture.c" -o "$tmp/ref.obj"
echo 'int foreign_counter; double scale(double x) { return x; } int callee(void) { return 17; }' |
    clang "${opts[@]}" -x c - -o "$tmp/link.obj"
"${CXX:-c++}" -std=c++17 -Isrc -I"$src" "$src/writer.cpp" -o "$tmp/writer"
"$tmp/writer" "$tmp/unit.obj"

inspect() {
    local obj=$tmp/$1.obj
    llvm-readobj -h "$obj" | grep 'Machine: IMAGE_FILE_MACHINE_ARM64 '
    llvm-nm -P "$obj" | grep -v '^@feat.00 ' | sort
    llvm-readobj -r "$obj" | sed -n '/IMAGE_REL_/s/ ([0-9]*)$//p'
    llvm-readobj --unwind "$obj" | sed -n '/^UnwindInformation/,$p'
    # Compare resolved branch targets, pointer data and base relocations too.
    lld-link /threads:1 /machine:arm64 /entry:answer /subsystem:console /nodefaultlib \
        "/out:$tmp/$1.exe" "$obj" "$tmp/link.obj"
    llvm-objdump -s "$tmp/$1.exe" | sed -n '/^Contents of section/,$p'
}
inspect ref >"$tmp/reference"
inspect unit >"$tmp/actual"
diff -u "$tmp/reference" "$tmp/actual"
echo 'ARM64 COFF writer, negative cases and Clang/LLD comparison passed'

# Let LLVM encode .seh directives independently and compare the decoded
# unwind records, all relocations and the final linked section contents.
llvm-mc -triple=aarch64-windows-gnu -filetype=obj "$src/nonleaf.s" -o "$tmp/seh.obj"
llvm-objcopy --dump-section .text="$tmp/text.bin" "$tmp/seh.obj"
"${CXX:-c++}" -std=c++17 -Isrc -I"$src" "$src/nonleaf.cpp" -o "$tmp/nonleaf"
"$tmp/nonleaf" "$tmp/text.bin" "$tmp/calls.obj"
inspect seh >"$tmp/unwind-reference"
inspect calls >"$tmp/actual"
diff -u "$tmp/unwind-reference" "$tmp/actual"
echo 'ARM64 COFF direct calls, unwind records and rejection cases passed'
if (( $# )); then
    gpucc=$1
    "$gpucc" "${opts[@]}" "$src/fixture.c" -o "$tmp/device.obj"
    inspect device >"$tmp/actual"
    diff -u "$tmp/reference" "$tmp/actual"
    "$gpucc" "${opts[@]}" "$src/nonleaf.c" -o "$tmp/nonleaf.obj"
    inspect nonleaf >"$tmp/actual"
    diff -u "$tmp/unwind-reference" "$tmp/actual"
    reject() {
        if "$gpucc" "$@" -o "$tmp/rejected.obj" || test -e "$tmp/rejected.obj"; then
            echo "unexpected acceptance or object for $*" >&2
            exit 1
        fi
    }
    reject --target=arm64ec-pc-windows-msvc -c "$src/fixture.c"
    reject -fPIC "${opts[@]}" "$src/fixture.c"
    reject "${opts[@]}" --elf-layout=llvm "$src/fixture.c"
    reject "${opts[@]}" -mabi=arm64ec "$src/fixture.c"
    reject "$target" "$src/fixture.c"
    for bad in 'long x;' 'int f(void) { return sizeof(long); }' \
        'struct S { int i; }; struct S x;' 'int f(int i, ...) { return i; }' \
        'extern int callee(void); int f(void) { return callee()+callee(); }' \
        '__declspec(dllexport) int x;' '_Thread_local int x;'; do
        echo "$bad" >"$tmp/bad.c"
        reject "${opts[@]}" "$tmp/bad.c"
    done
    echo 'ARM64 COFF GPU compilation and rejection cases passed'
fi
