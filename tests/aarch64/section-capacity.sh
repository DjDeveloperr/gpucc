#!/bin/bash
# One relocation per split data section exercises both ELF passes.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -fdata-sections -fPIC -c)
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
with (root/'tables.c').open('w') as f, (root/'check.c').open('w') as check:
    print('extern int values[];', file=f)
    print('int values[2048];', file=check)
    for i in range(2048):
        print(f'int *slot{i} = &values[{i}];', file=f)
        print(f'extern int *slot{i};', file=check)
    print('static int **slots[] = {', file=check)
    for i in range(2048):
        print(f'&slot{i},', file=check)
    print('};', file=check)
    print('int main(void) { for (int i=0; i<2048; ++i) if (*slots[i]!=values+i) return 1; return 0; }', file=check)
PY
for layout in native gnu llvm; do
    opts=()
    if [[ $layout != native ]]; then opts+=("--elf-layout=$layout"); fi
    "${target[@]}" "${opts[@]}" "$tmp/tables.c" -o "$tmp/$layout.o"
    aarch64-linux-gnu-readelf -SW "$tmp/$layout.o" >"$tmp/sections"
    test "$(grep -cE '\.slot[0-9]+ +PROGBITS' "$tmp/sections")" = 2048
    test "$(grep -cE '\.slot[0-9]+ +RELA ' "$tmp/sections")" = 2048
    aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/$layout.o" -o "$tmp/test"
    timeout 10 qemu-aarch64-static "$tmp/test"
done
echo 'int *overflow = values;' >>"$tmp/tables.c"
if "${target[@]}" "$tmp/tables.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
grep -F 'cannot split sections' "$tmp/err"
test ! -e "$tmp/bad.o"
