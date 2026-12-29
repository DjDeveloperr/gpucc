#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Exercise both forms of conditional fallback, then batch more than two
# warps of definitions and resolve a computed include in the same TU.
cat >"$tmp/choose.h" <<'SRC'
#define NEXT(x) ((x) + 1)
#if __has_attribute(weak) && NEXT(MODE) == 2
#define SELECT 10
#elif /* second input */ NEXT(MODE) == \
      3
#define SELECT 20
#else
#error wrong branch
#endif
SRC
for ((i=0; i<70; ++i)); do
    printf '#define ITEM_%d %d\n' "$i" "$i"
done >>"$tmp/choose.h"
cat >>"$tmp/choose.h" <<'SRC'
int before = SELECT + ITEM_0 + ITEM_31 + ITEM_32 + ITEM_69;
#undef SELECT
#define SELECT 4
#define HEADER(x) x
#include HEADER("picked.h")
SRC
cat >"$tmp/picked.h" <<'SRC'
#if NEXT(SELECT) != 5
#error stale definition
#endif
#define OFFSET 8
SRC
for unit in a b; do
    echo 'int after = SELECT + OFFSET;' >"$tmp/$unit.c"
done
cat >"$tmp/check.c" <<'SRC'
extern int before, after;
int main(void) { return before != (10 * MODE + 132) || after != 12; }
SRC

# Check the fixture independently on the host.
for mode in 1 2; do
    "${CC:-cc}" -DMODE="$mode" -include "$tmp/choose.h" -c "$tmp/a.c" -o "$tmp/host.o"
    "${CC:-cc}" -DMODE="$mode" "$tmp/check.c" "$tmp/host.o" -o "$tmp/check"
    "$tmp/check"
done
if [[ ${1:-} == --host-only ]]; then exit 0; fi

cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -Werror=undef)
GPUCC_TRACE=1 "${cc[@]}" -c -MD -I"$tmp" -include "$tmp/choose.h" \
    --input-define=0:MODE=1 --input-define=1:MODE=2 --batch-size 2 \
    --outdir "$tmp/out" "$tmp/a.c" "$tmp/b.c" 2>&1 | tee "$tmp/trace"
grep -Eq '\[TRACE-PP-P1\].* fb=[1-9][0-9]* ' "$tmp/trace"
if grep -Fq '[TRACE-PP-P1-FB]' "$tmp/trace"; then exit 1; fi
mode=1
for unit in a b; do
    grep -Fq "$tmp/picked.h" "$tmp/out/$unit.d"
    aarch64-linux-gnu-gcc -static -DMODE="$mode" "$tmp/check.c" "$tmp/out/$unit.o" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
    ((++mode))
done

# Expansion must still attribute the first undefined name to the #elif.
cat >"$tmp/diag.c" <<'SRC'
#define NEXT(x) ((x) + 1)
#if 0
#elif NEXT(MISSING) /* expanded */
int bad;
#endif
SRC
if "${cc[@]}" -E -P "$tmp/diag.c" >"$tmp/out.i" 2>"$tmp/err"; then exit 1; fi
grep -F 'diag.c:3:' "$tmp/err" | grep -F '[-Werror=undef]'
