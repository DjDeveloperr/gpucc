#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc=${GPUCC:-./build/gpucc}
python3 - "$tmp" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
with (root / 'sdk.h').open('w') as f:
    for i in range(50000):
        print(f'#define SDK_{i} {i}', file=f)
with (root / 'overflow.c').open('w') as f:
    print('#include "sdk.h"', file=f)
    for i in range(50000, 66000):
        print(f'#define SDK_{i} {i}', file=f)
    print('int last = SDK_65999;', file=f)
PY
cat >"$tmp/main.c" <<'SRC'
#include "sdk.h"
int main(void) {
    return SDK_0 != 0 || SDK_16501 != 16501 || SDK_49999 != 49999;
}
SRC
"$cc" --target=aarch64-linux-gnu -O2 -c "$tmp/main.c" -o "$tmp/main.o"
aarch64-linux-gnu-gcc -static "$tmp/main.o" -o "$tmp/main"
timeout 10 qemu-aarch64-static "$tmp/main"
if "$cc" --target=aarch64-linux-gnu -O2 -c "$tmp/overflow.c" \
    -o "$tmp/overflow.o" 2>"$tmp/err"; then
    echo 'accepted a truncated macro table' >&2
    exit 1
fi
grep -F 'macro table full' "$tmp/err"
test ! -e "$tmp/overflow.o"
