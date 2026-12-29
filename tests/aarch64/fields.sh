#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -Werror=return-type)
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys
d = Path(sys.argv[1])
with (d/'table.h').open('w') as out:
    print('struct table {', file=out)
    for i in range(360):
        if i % 7 == 0:
            print(f'    union {{ _Bool field{i}; _Bool alias{i}; }};', file=out)
        else:
            print(f'    _Bool field{i};', file=out)
    print('    struct {', file=out)
    for i in range(140):
        print(f'        unsigned inner{i};', file=out)
    print('    };\n    unsigned tail;\n};', file=out)
with (d/'table.c').open('w') as out:
    print('#include "table.h"', file=out)
    print('unsigned bytes(void) { return sizeof(struct table); }', file=out)
    print('unsigned last(struct table *p) { return p->tail + p->inner139; }', file=out)
    print('_Bool read_field(const struct table *p, unsigned n) { switch (n) {', file=out)
    for i in range(360):
        name = 'alias' if i % 7 == 0 else 'field'
        print(f'case {i}: return p->{name}{i};', file=out)
    print('default: return 0; } }', file=out)
with (d/'overflow.c').open('w') as out:
    print('struct too_large {', file=out)
    for i in range(2049):
        print(f'    unsigned field{i};', file=out)
    print('}; unsigned bytes(void) { return sizeof(struct too_large); }', file=out)
PY
cat >"$tmp/check.c" <<'SRC'
#include "table.h"
#include <assert.h>
extern unsigned bytes(void);
extern unsigned last(struct table *);
extern _Bool read_field(const struct table *, unsigned);
int main(void) {
    struct table t = {.inner139 = 7, .tail = 0x12345678};
    assert(bytes() == sizeof(t));
    assert(last(&t) == 0x1234567f);
    unsigned char *p = (unsigned char *)&t;
    for (unsigned i = 0; i < 360; ++i) {
        p[i] = 1;
        for (unsigned j = 0; j <= 360; ++j)
            assert(read_field(&t, j) == (j == i));
        p[i] = 0;
    }
}
SRC
"${target[@]}" -c "$tmp/table.c" -o "$tmp/table.o"
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/table.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
if "${target[@]}" -c "$tmp/overflow.c" -o "$tmp/bad.o" 2>"$tmp/log"; then exit 1; fi
grep -F 'aggregate field scratch capacity exceeded' "$tmp/log"
test ! -e "$tmp/bad.o"
