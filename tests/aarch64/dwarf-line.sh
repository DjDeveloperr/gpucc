#!/bin/bash
set -euo pipefail
export LC_ALL=C
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$(dirname "$0")"
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror dwarf-line.cpp -o "$tmp/emit"
for mode in gnu patch native many empty; do
    "$tmp/emit" "$mode" >"$tmp/$mode.o"
    if command -v llvm-dwarfdump >/dev/null; then
        llvm-dwarfdump --verify "$tmp/$mode.o"
    fi
done

# Compare the entire line program, including directory and file tables,
# against GNU as for the same locations and code extents.
aarch64-linux-gnu-as -gdwarf-4 -o "$tmp/as.o" - <<'ASM'
.file 1 "/src/main.c"
.file 2 "/include/a.h"
.file 3 "/include/b.h"
.file 4 "bare.h"
.file 5 "/root.h"
.text
.loc 2 100
nop
.space 4
.loc 3 3
nop
.space 64
.loc 1 3
nop
.space 68
.loc 1 4
nop
.space 136
.loc 4 4
nop
.space 136
.loc 5 128
nop
.space 64
.section .text.more,"ax"
.loc 2 1
nop
.space 64
.loc 1 9
nop
.space 64
.loc 1 8
nop
.space 64
ASM
for obj in as gnu; do
    aarch64-linux-gnu-objcopy --dump-section .debug_line="$tmp/$obj.line" "$tmp/$obj.o"
    aarch64-linux-gnu-readelf -Wr "$tmp/$obj.o" |
        awk '/Relocation section/ {line=($3=="\047.rela.debug_line\047")} line && /ABS64/ {print $1,$3,$5,$7}' >"$tmp/$obj.rel"
done
cmp "$tmp/as.line" "$tmp/gnu.line"
test "$(wc -l <"$tmp/gnu.rel")" = 2
diff -u "$tmp/as.rel" "$tmp/gnu.rel"
aarch64-linux-gnu-readelf -wi "$tmp/gnu.o" | awk '/DW_AT_decl_file/ {print $NF}' | paste -sd, - | grep -qx '2,3,1,1,4,5,2,1,1'
check_line() {
    local got
    got=$(aarch64-linux-gnu-addr2line -j .text -e "$tmp/$1.o" "$2")
    test "$got" = "$3"
}
check_line patch 0 '??:0'
check_line patch 8 /src/main.c:10
check_line patch 10 '??:0'
check_line patch 18 /src/main.c:20
check_line native 8 /include/b.h:3
check_line many 22c inc/header139.h:140
check_line many 230 inc/header0.h:200
check_line many 234 inc/header139.h:201

# The second CU moves with .text. Its high_pc is a size, and the first
# eight bytes preceding each patchable function are outside the line rows.
aarch64-linux-gnu-ld -r "$tmp/many.o" "$tmp/patch.o" -o "$tmp/linked.o"
if command -v llvm-dwarfdump >/dev/null; then
    llvm-dwarfdump --verify "$tmp/linked.o"
fi
aarch64-linux-gnu-readelf -wi "$tmp/linked.o" |
    awk '/DW_TAG_compile_unit/ {cu++} /DW_TAG_subprogram/ {subprogram=cu}
         cu==2 && subprogram!=2 && /DW_AT_(low|high)_pc/ {print $NF}' |
    paste -sd, - | grep -qx '0x408,0x1c'
check_line linked 408 /src/main.c:10
check_line linked 410 '??:0'
check_line linked 418 /src/main.c:20
