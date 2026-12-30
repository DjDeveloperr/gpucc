#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -Isrc tests/aarch64/input-defines.cpp -o "$tmp/check"
"$tmp/check"
"${CXX:-c++}" -std=c++17 -Isrc tests/aarch64/input-macro-maps.cpp -o "$tmp/maps"
"$tmp/maps"
if [[ ${1:-} == --host-only ]]; then exit 0; fi

cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 --elf-layout=llvm -c)
cat >"$tmp/first.h" <<'SRC'
#ifndef EXTRA
#define EXTRA 0
#endif
#if TAG == 3
#define SELECTED "left.h"
#else
#define SELECTED "right.h"
#endif
SRC
cat >"$tmp/second.h" <<'SRC'
#include SELECTED
int chosen = TAG + OFFSET + EXTRA + LAST;
SRC
# Force the >256-miss expansion path even in one-input waves. Every
# header chunk depends on the input's private definition.
for ((i=0; i<300; i++)); do
    printf '#define VALUE_%d TAG\nint item_%d = VALUE_%d;\n' "$i" "$i" "$i"
done >>"$tmp/second.h"
echo '#define OFFSET 100' >"$tmp/left.h"
echo '#define OFFSET 200' >"$tmp/right.h"
for unit in a b c; do
    echo 'int value(void) { return TAG + __LINE__; }' >"$tmp/$unit.c"
done
includes=(-I"$tmp" -include "$tmp/first.h" -include "$tmp/second.h")
"${cc[@]}" "${includes[@]}" -DTAG=3 -DEXTRA -DLAST=1 "$tmp/a.c" -o "$tmp/one-a.o"
"${cc[@]}" "${includes[@]}" -DTAG=7 -DLAST=1 "$tmp/b.c" -o "$tmp/one-b.o"
"${cc[@]}" "${includes[@]}" -DTAG=11 -DLAST=1 "$tmp/c.c" -o "$tmp/one-c.o"
for batch in 3 2 1; do
    dir="$tmp/out-$batch"
    GPUCC_TRACE=1 "${cc[@]}" -MD "${includes[@]}" -DTAG=11 --input-define=0:TAG=3 \
        --input-define=1:TAG=8 --input-define=0:EXTRA --input-define=1:TAG=7 \
        --input-define=0:LAST=2 -DLAST=1 --batch-size "$batch" --outdir "$dir" "$tmp"/{a,b,c}.c \
        2>&1 | tee "$dir.trace"
    if grep -Fq '[CUDA ERROR]' "$dir.trace"; then exit 1; fi
    # The miss classifier must see work in every wave without sharing any
    # header expansion across private definitions.
    waves=$(((3 + batch - 1) / batch))
    test "$(grep -Ec 'TRACE-PP-SPLIT.* U=[1-9][0-9]* D=0 R=0.* hit=0 fill=0 ' "$dir.trace")" -eq "$waves"
    for unit in a b c; do
        cmp "$tmp/one-$unit.o" "$dir/$unit.o"
        grep -Fq "$tmp/first.h" "$dir/$unit.d"
        grep -Fq "$tmp/second.h" "$dir/$unit.d"
        if grep -Fq 'input-define' "$dir/$unit.d"; then exit 1; fi
    done
    grep -Fq "$tmp/left.h" "$dir/a.d"
    grep -Fq "$tmp/right.h" "$dir/b.d"
    grep -Fq "$tmp/right.h" "$dir/c.d"
    if grep -Fq "$tmp/right.h" "$dir/a.d"; then exit 1; fi
done
reject() {
    if "${cc[@]}" "$@" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
    cat "$tmp/err" >&2
    if grep -Fq '[CUDA ERROR]' "$tmp/err"; then exit 1; fi
    grep -Fq -- '--input-define' "$tmp/err"
    test ! -e "$tmp/bad.o"
}
reject --input-define=1:X "$tmp/a.c"
reject --input-define=0:3X "$tmp/a.c"
reject --input-define=0:X "$tmp/a.c" "$tmp/./a.c"
