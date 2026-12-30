#!/usr/bin/env bash
# No GPU by default. Pass the gpucc executable to exercise end-to-end emission.
set -euo pipefail
cd "$(dirname "$0")/../.."
src=tests/aarch64/coff
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Exercise the real parser and predefine upload bytes without device code.
sed '/^#include "gpu_a64_data_asm.cuh"/d; /^struct DaemonState {/,$d' src/main.cu >"$tmp/driver.inc"
"${CXX:-c++}" -std=c++17 -Isrc -I"$src" -I"$tmp" "$src/driver.cpp" -o "$tmp/driver"
"$tmp/driver" 2>"$tmp/driver.log" || { cat "$tmp/driver.log" >&2; exit 1; }
echo 'ARM64 COFF driver and predefine checks passed'

sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh >"$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -I"$src" -I"$tmp" \
    "$src/cdecl.cpp" -o "$tmp/cdecl"
"$tmp/cdecl"
echo 'ARM64 Windows C calling convention checks passed'

target=--target=aarch64-w64-mingw32
opts=("$target" -O3 -ffreestanding -fno-addrsig -c)
clang "${opts[@]}" "$src/fixture.c" -o "$tmp/ref.obj"
# Exercise both spellings of -D and -U with options before and after the target.
defs=(-U_WIN64 -D__BUILD__ -D _API= -DVERSION=3 -U VERSION -DVERSION=0x2a -DVALUE=17 -DOLD -UOLD)
defs+=(-DLEVEL=_LEVEL_2 -D ENTRY=answer '-DLABEL="id=${VALUE} // #"')
echo '#define _LEVEL_2 VERSION' >"$tmp/levels.h"
cat >"$tmp/defines.c" <<'SRC'
#include "levels.h"
#if defined(_WIN64) || defined(OLD)
#error command line undefinition failed
#endif
#if __BUILD__ != 1 || !defined(_API) || VERSION != 42
#error missing command line definitions
#endif
#if LEVEL != 42
#error alias must see the header definition
#endif
_API int ENTRY(void) { return LEVEL; }
#undef _LEVEL_2
#define _LEVEL_2 VALUE
int initialized = LEVEL;
const char *label = LABEL;
SRC
clang "${opts[@]}" "${defs[@]}" "$tmp/defines.c" -o "$tmp/defines.obj"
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
bounded=(-fuse-ld=lld -fno-strict-aliasing -ffp-exception-behavior=maytrap)
for abi in "$target" --target=aarch64-windows; do
    clang "$abi" -O3 -ffreestanding -fno-addrsig -Werror=unused-command-line-argument \
        "${bounded[@]}" -c "$src/fixture.c" -o "$tmp/bounded.obj"
    inspect bounded >"$tmp/actual"
    diff -u "$tmp/reference" "$tmp/actual"
done
inspect unit >"$tmp/actual"
diff -u "$tmp/reference" "$tmp/actual"
echo 'ARM64 COFF writer, negative cases and Clang/LLD comparison passed'

# Wine passes an explicit MSVC-environment target to its MinGW compiler.
# Check C defines, diagnostics and the difference between a plain call
# frame and a function requiring an actual language handler.
ms=(--target=aarch64-windows -O3 -ffreestanding -fno-addrsig)
async=("${ms[@]}" -fasync-exceptions -c)
clang "${ms[@]}" -dM -E -x c /dev/null >"$tmp/default.macros"
clang "${ms[@]}" -fasync-exceptions -dM -E -x c /dev/null >"$tmp/async.macros"
cmp "$tmp/default.macros" "$tmp/async.macros"
clang "${async[@]}" -Werror=unused-command-line-argument "$src/fixture.c" -o "$tmp/async.obj"
inspect async >"$tmp/async-reference"
sed -E 's/^(int |extern double |double )([[:alnum:]_]+\()/\1__cdecl \2/' "$src/fixture.c" >"$tmp/marked.c"
test "$(grep -c __cdecl "$tmp/marked.c")" = 3
clang "${async[@]}" "$tmp/marked.c" -o "$tmp/marked.obj"
inspect marked >"$tmp/marked-actual"
diff -u "$tmp/async-reference" "$tmp/marked-actual"
diff -u "$tmp/async-reference" "$tmp/actual"
if clang "${opts[@]}" -Werror=unused-command-line-argument -fasync-exceptions "$src/fixture.c" \
    -o "$tmp/gnu.obj" 2>"$tmp/unused.log"; then exit 1; fi
grep -q 'fasync-exceptions.*unused-command-line-argument' "$tmp/unused.log"
clang "${async[@]}" "$src/nonleaf.c" -o "$tmp/async-call.obj"
llvm-readobj --unwind "$tmp/async-call.obj" >"$tmp/async-call.log"
grep -q 'Function: increment' "$tmp/async-call.log"
if grep -q 'ExceptionHandler' "$tmp/async-call.log"; then exit 1; fi
echo 'int probe(int *p) { __try { return *p; } __except(1) { return -1; } }' >"$tmp/handler.c"
clang "${async[@]}" "$tmp/handler.c" -o "$tmp/handler.obj"
llvm-readobj --unwind "$tmp/handler.obj" >"$tmp/handler.log"
grep -q '__C_specific_handler' "$tmp/handler.log"
echo 'ARM64 Windows asynchronous exception controls passed'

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
# Keep the two tail branches visible in Clang's reference. The CPU test
# starts with allocated IR and exercises the GPU kernels as single lanes.
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -I"$src" \
    "$src/sections.cpp" -o "$tmp/sections"
"$tmp/sections" "$tmp/split-ms.obj" "$tmp/split-gnu.obj"
echo 'double scale_by(double x, int n) { return x; }' |
    clang "${opts[@]}" -x c - -o "$tmp/scale.obj"

inspect_split() {
    local obj=$tmp/$1.obj opt
    llvm-readobj --sections --symbols "$obj" | awk '
        /^  Section {/ { section=1 }
        /^  Symbol {/ { section=0 }
        /Number:/ && section { id=$2 }
        /Name:/ { name=$2 }
        /RawDataSize:/ { size=$2 }
        /RelocationCount:/ { rel=$2 }
        /Characteristics / { flags=$3 }
        /IMAGE_SCN_LNK_COMDAT/ { header[id]=name " " size " " rel " " flags; ++count }
        /Section:/ && !section { id=$3; gsub(/[()]/,"",id) }
        /StorageClass:/ { storage=$2 }
        /Value:/ { value=$2 }
        /ComplexType:/ { type=$2 }
        /Length:/ { len=$2 }
        /Checksum:/ { crc=$2 }
        /Number:/ && !section { assoc=$2 }
        /Selection: NoDuplicates/ {
            if (!(id in header) || assoc!=id || storage!="Static" || value!=0) exit 1
            print header[id], name, len, rel, crc
            key=id
            ++defs
            next
        }
        /AuxSymbolCount:/ && key {
            if (key!=id || type!="Function" || value!=0 || $2!=0) exit 1
            print name, storage
            key=0
        }
        END { if (key || count!=4 || defs!=4) exit 1 }
    '
    llvm-objdump -dr "$obj" | sed -n '/^Disassembly of section/,$p'
    llvm-nm -P "$obj" | grep -v '^@feat.00 ' | sort
    llvm-readobj -r "$obj" | sed -n '/IMAGE_REL_/s/ ([0-9]*)$//p'
    for opt in ref noref; do
        lld-link /threads:1 /machine:arm64 /entry:answer /subsystem:console /nodefaultlib \
            "/opt:$opt" /opt:noicf "/out:$tmp/$1-$opt.exe" "$obj" "$tmp/scale.obj"
        llvm-objdump -s "$tmp/$1-$opt.exe" | sed -n '/^Contents of section/,$p'
    done
    # The unreferenced leaf must be discarded and the pointer target retained.
    llvm-objdump -d "$tmp/$1-ref.exe" >"$tmp/ref.dis"
    llvm-objdump -d "$tmp/$1-noref.exe" >"$tmp/noref.dis"
    grep -q '52800540' "$tmp/ref.dis"
    if grep -q '528003e0' "$tmp/ref.dis"; then exit 1; fi
    grep -q '528003e0' "$tmp/noref.dis"
}
for mode in ms gnu; do
    flags=("${async[@]}")
    if [[ $mode == gnu ]]; then flags=("${opts[@]}"); fi
    clang "${flags[@]}" -fno-inline -ffunction-sections "$src/sections.c" -o "$tmp/clang-$mode.obj"
    inspect_split "clang-$mode" >"$tmp/split-reference"
    inspect_split "split-$mode" >"$tmp/split-actual"
    diff -u "$tmp/split-reference" "$tmp/split-actual"
done
echo 'ARM64 COFF COMDATs, tail branches and LLD removal of unused functions passed'

# Put a different CU first so neither text nor debug section references
# can accidentally work with missing relocations and zero addends.
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh >"$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -I"$src" -I"$tmp" \
    "$src/dwarf.cpp" -o "$tmp/dwarf"
"$tmp/dwarf" "$(realpath "$tmp")"
# A different register and expression length make a stray reference to
# the first location list distinguishable from a relocated W0 list.
echo 'double before(double x) { return -x; }' >"$tmp/before.c"
debug=(-O2 -gdwarf-4 -g -fno-builtin -fno-strict-aliasing -ffp-exception-behavior=maytrap -c)
clang --target=aarch64-windows "${debug[@]}" "$tmp/before.c" -o "$tmp/before.obj"
debug_cases=(leaf identity ignore zero high pass passf neg negf abs absf)
declare -A debug_entry=([leaf]=debug_answer [identity]=forward_int [ignore]=ignore [zero]=clear_value [high]=maximum
                        [pass]=pass [passf]=passf [neg]=negate [negf]=flip [abs]=magnitude [absf]=magf)
inspect_debug() {
    local obj=$tmp/$1.obj exe=$tmp/$1.exe entry=$2 addr
    llvm-dwarfdump --verify "$obj" >"$tmp/$1.verify"
    llvm-readobj -r "$obj" | awk '/IMAGE_REL_ARM64_/ && !/\.debug_str/ {print $2,$3}'
    llvm-objdump -d "$obj" | sed -n '/^Disassembly of section/,$p'
    lld-link /threads:1 /machine:arm64 "/entry:$entry" /subsystem:console /nodefaultlib \
        /debug:dwarf /opt:noref /opt:noicf "/out:$exe" "$tmp/before.obj" "$obj"
    llvm-dwarfdump --verify "$exe" >>"$tmp/$1.verify"
    # Keep DIE indentation and child terminators to compare scope. Ignore
    # DIE offsets, the producer, build directory and GNU call-site attribute.
    llvm-dwarfdump --debug-info "$exe" | sed -n '/DW_AT_producer\|DW_AT_comp_dir\|DW_AT_GNU_all_call_sites/d
        /^0x[0-9a-f]*: .*\(DW_TAG_\|NULL\)/s/^0x[0-9a-f]*://p
        /DW_AT_type/s/0x[0-9a-f]* //; /DW_AT_/p
        /\[0x.*DW_OP_/p'
    llvm-dwarfdump --debug-line "$exe" | grep '^0x'
    addr=$(llvm-nm "$exe" | awk -v entry="$entry" '$3==entry {print "0x"$1}')
    test -n "$addr"
    llvm-symbolizer --obj="$exe" "$addr" "$(printf '0x%x' "$((addr+4))")"
}
for mode in plain ms gnu; do
    flags=(--target=aarch64-windows -fasync-exceptions)
    if [[ $mode == gnu ]]; then flags=("$target"); fi
    if [[ $mode != plain ]]; then flags+=(-ffunction-sections); fi
    for case_name in "${debug_cases[@]}"; do
        name=$case_name-$mode
        entry=${debug_entry[$case_name]}
        clang "${flags[@]}" "${debug[@]}" "$(realpath "$tmp/$case_name.c")" -o "$tmp/ref-$name.obj"
        inspect_debug "ref-$name" "$entry" >"$tmp/debug-reference"
        inspect_debug "$name" "$entry" >"$tmp/debug-actual"
        diff -u "$tmp/debug-reference" "$tmp/debug-actual"
        if [[ $case_name == identity ]]; then
            grep -q 'DW_AT_location.*DW_OP_reg0 W0' "$tmp/debug-actual"
            test "$(grep -Fc '/identity.c:260:2' "$tmp/debug-actual")" = 1
        elif [[ $case_name == pass* ]]; then
            grep -q 'DW_AT_location.*DW_OP_regx B0' "$tmp/debug-actual"
            llvm-readobj --sections "$tmp/$name.obj" >"$tmp/$name.sections"
            if grep -q 'Name: .debug_loc' "$tmp/$name.sections"; then exit 1; fi
        elif [[ $case_name == leaf ]]; then
            test "$(grep -Fc '/leaf.c:132:5' "$tmp/debug-actual")" = 2
        else
            # Check the CU-relative ranges, expression lengths and terminator
            # byte for byte as well as both relocated intervals above.
            for obj in "$name" "ref-$name"; do
                llvm-objcopy --dump-section ".debug_loc=$tmp/$obj.loc" "$tmp/$obj.obj" "$tmp/dump.obj"
            done
            cmp "$tmp/$name.loc" "$tmp/ref-$name.loc"
            reg="DW_OP_reg0 W0"
            if [[ $case_name == neg* || $case_name == abs* ]]; then
                reg="DW_OP_regx B0"
                test "$(wc -c <"$tmp/$name.loc")" = 59
                if [[ $case_name == abs ]]; then
                    grep -Fq '/abs.c:134:5' "$tmp/debug-actual"
                    grep -Fq '/abs.c:3:3' "$tmp/debug-actual"
                fi
            fi
            grep -q "): $reg$" "$tmp/debug-actual"
            grep -Fq "DW_OP_GNU_entry_value($reg), DW_OP_stack_value" "$tmp/debug-actual"
        fi
    done
done
# Clang accepts these C inputs rejected by the device writer. Even
# identical instructions need not imply the same parameter type or source spelling.
for name in convert positive octal paren volatile narrow; do
    clang --target=aarch64-windows "${debug[@]}" "$tmp/$name.c" -o "$tmp/ref-$name.obj"
    llvm-dwarfdump --verify "$tmp/ref-$name.obj" >"$tmp/ref-$name.verify"
    llvm-dwarfdump --debug-info "$tmp/ref-$name.obj" >"$tmp/ref-$name.dwarf"
done
grep -q 'DW_AT_type.*"unsigned int"' "$tmp/ref-convert.dwarf"
grep -q 'DW_AT_location.*DW_OP_reg0 W0' "$tmp/ref-positive.dwarf"
grep -q 'entry_value.*DW_OP_reg0' "$tmp/ref-octal.dwarf"
grep -q 'entry_value.*DW_OP_regx B0' "$tmp/ref-paren.dwarf"
echo 'ARM64 COFF DWARF 4 parameter scope, location lists, types, relocations and linked statements passed'

if (( $# )); then
    gpucc=$1
    "$gpucc" "${opts[@]}" "$src/fixture.c" -o "$tmp/device.obj"
    inspect device >"$tmp/actual"
    diff -u "$tmp/reference" "$tmp/actual"
    "$gpucc" "${bounded[@]}" "${opts[@]}" "$src/fixture.c" -o "$tmp/bounded-device.obj"
    cmp "$tmp/device.obj" "$tmp/bounded-device.obj"
    "$gpucc" "${defs[0]}" "${opts[@]}" "${defs[@]:1}" "$tmp/defines.c" -o "$tmp/defined.obj"
    inspect defines >"$tmp/define-reference"
    inspect defined >"$tmp/actual"
    diff -u "$tmp/define-reference" "$tmp/actual"
    "$gpucc" "${opts[@]}" "$src/nonleaf.c" -o "$tmp/nonleaf.obj"
    inspect nonleaf >"$tmp/actual"
    diff -u "$tmp/unwind-reference" "$tmp/actual"
    reject() {
        if "$gpucc" "$@" -o "$tmp/rejected.obj" || test -e "$tmp/rejected.obj"; then
            echo "unexpected acceptance or object for $*" >&2
            exit 1
        fi
    }
    for case_name in "${debug_cases[@]}"; do
        entry=${debug_entry[$case_name]}
        "$gpucc" --target=aarch64-windows -fasync-exceptions -ffunction-sections "${debug[@]}" \
            "$tmp/$case_name.c" -o "$tmp/$case_name-device.obj"
        inspect_debug "ref-$case_name-ms" "$entry" >"$tmp/debug-reference"
        inspect_debug "$case_name-device" "$entry" >"$tmp/debug-actual"
        diff -u "$tmp/debug-reference" "$tmp/debug-actual"
    done
    for name in convert positive octal paren volatile narrow; do
        reject --target=aarch64-windows -fasync-exceptions -ffunction-sections "${debug[@]}" "$tmp/$name.c"
    done
    reject "${async[@]}" -g "$tmp/leaf.c"
    reject "${async[@]}" -gdwarf-4 -g "$src/fixture.c"
    echo 'int value(int unused) { return 7; }' >"$tmp/unused.c"
    "$gpucc" -Wall "${opts[@]}" -Wextra -Wno-microsoft-enum-forward-reference \
        "$tmp/unused.c" -o "$tmp/warn.obj" 2>"$tmp/warnings"
    grep -F '[-Wunused-parameter]' "$tmp/warnings"
    "$gpucc" -Wno-unused-parameter "${opts[@]}" -Wall -Wextra \
        "$tmp/unused.c" -o "$tmp/quiet.obj" 2>"$tmp/quiet"
    if grep -F 'unused-parameter' "$tmp/quiet"; then exit 1; fi
    cmp "$tmp/warn.obj" "$tmp/quiet.obj"
    reject "${opts[@]}" -ffunction-sections "$src/nonleaf.c"
    reject "${async[@]}" -ffunction-sections -fdata-sections "$src/fixture.c"
    reject -Werror=unused-parameter "${opts[@]}" "$tmp/unused.c" 2>"$tmp/promoted"
    grep -F '[-Werror=unused-parameter]' "$tmp/promoted"
    reject "${opts[@]}" -Wno-unknown-coff-check "$tmp/unused.c"
    reject -Werror "${opts[@]}" "$tmp/unused.c"
    reject --target=arm64ec-pc-windows-msvc -c "$src/fixture.c"
    reject -DTEST -target arm64ec-windows -c "$src/fixture.c"
    "$gpucc" "${async[@]}" "$src/fixture.c" -o "$tmp/async-device.obj"
    "$gpucc" "${async[@]}" "$tmp/marked.c" -o "$tmp/marked-device.obj"
    cmp "$tmp/async-device.obj" "$tmp/marked-device.obj"
    inspect async-device >"$tmp/actual"
    diff -u "$tmp/async-reference" "$tmp/actual"
    "$gpucc" "${async[@]}" "$src/nonleaf.c" -o "$tmp/async-frames.obj"
    inspect async-frames >"$tmp/actual"
    diff -u "$tmp/unwind-reference" "$tmp/actual"
    reject "${async[@]}" "$tmp/handler.c"
    echo 'int f(void) { TRY { return 1; } __finally { } }' >"$tmp/finally.c"
    reject "${async[@]}" -DTRY=__try "$tmp/finally.c"
    reject -DTEST "${opts[@]}" -fasync-exceptions "$src/fixture.c"
    reject -DTEST "${opts[@]}" -UOTHER= "$src/fixture.c"
    reject '-DLABEL="bad"token' "${opts[@]}" "$src/fixture.c"
    reject -DTEST=0x80000000 "${opts[@]}" "$src/fixture.c"
    reject "${opts[@]}" -D 'TEST(x)=x' "$src/fixture.c"
    reject "${opts[@]}" "$src/fixture.c" -D
    echo 'int CALL answer(void) { return 42; }' >"$tmp/call.c"
    reject "${opts[@]}" -DCALL=__stdcall "$tmp/call.c"
    reject "${async[@]}" -DCALL=__vectorcall "$tmp/call.c"
    echo 'TYPE value;' >"$tmp/type.c"
    reject "${opts[@]}" -DTYPE=long "$tmp/type.c"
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
