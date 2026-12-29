#!/bin/bash
# Exceed even the largest single-TU symbol pool. The warp enum parser
# must report exhaustion even if there are no later scalar declarations.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 - >"$tmp/overflow.c" <<'PY'
print('int value = 1;')
print('enum large {')
for i in range(66000):
    print(f'    ITEM_{i},')
print('};')
PY
if "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -c "$tmp/overflow.c" \
    -o "$tmp/overflow.o" 2>"$tmp/err"; then
    echo 'accepted an incomplete symbol table' >&2
    exit 1
fi
grep -F 'declaration capacity exceeded (symbols' "$tmp/err"
test ! -e "$tmp/overflow.o"
# Each object fits on its own. Reusing offset zero for the second object
# used to look like a valid range during section splitting.
cat >"$tmp/storage.c" <<'SRC'
const unsigned char first[400000] = { 1 };
const unsigned char second[400000] = { 2 };
SRC
if "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -fdata-sections \
    -c "$tmp/storage.c" -o "$tmp/storage.o" 2>"$tmp/err"; then
    echo 'accepted overlapping object allocations' >&2
    exit 1
fi
grep -F 'static storage capacity exceeded' "$tmp/err"
test ! -e "$tmp/storage.o"
