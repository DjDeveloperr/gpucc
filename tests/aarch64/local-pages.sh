#!/usr/bin/env bash
# Test GNU symbol order and relocation targets independently of the code
# generator's choice of stack frame and instruction offsets.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/objects.c" <<'SRC'
static const unsigned table[3] = { 2, 3, 5 };
static unsigned counter;
static unsigned seed = 7;
const unsigned *values(void) { return table; }
unsigned *count(void) { return &counter; }
unsigned *initial(void) { return &seed; }
SRC
flags=(-O3 -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections -c "$tmp/objects.c")
aarch64-linux-gnu-gcc "${flags[@]}" -o "$tmp/reference.o"
"${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu --elf-layout=gnu \
    "${flags[@]}" -o "$tmp/actual.o"
inspect() {
    aarch64-linux-gnu-readelf -Wr "$1" | awk '
        $3 ~ /^R_AARCH64_(ADR_PREL_PG_HI21|ADD_ABS_LO12_NC)$/ {
            print $3, $5, $6, $7
            n++
        }
        END { if (n != 6) exit 1 }'
    # The assembler interns the local table when processing values,
    # even though the table definition follows the last function.
    aarch64-linux-gnu-readelf -Ws "$1" | awk '
        $8 ~ /^(table|\.text\.(values|count|initial)|\.rodata\.table)$/ { print $8 }'
}
inspect "$tmp/reference.o" >"$tmp/reference"
inspect "$tmp/actual.o" >"$tmp/actual"
diff -u "$tmp/reference" "$tmp/actual"
