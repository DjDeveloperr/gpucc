#!/bin/bash
# Exceed the ordinary section cap and exercise both declaration regions.
set -euo pipefail
cc=$(realpath "${GPUCC:-./build/gpucc}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
python3 - <<'PY'
import json
from pathlib import Path
lines=['struct header { unsigned x; };']
for i in range(1025):
    name=f'item_{i}'
    ns='scope' if i%3 else ''
    for body in (
        f'.section "__ksymtab_strings","aMS",%progbits,1\n'
        f'__kstrtab_{name}:\n.asciz "{name}"\n__kstrtabns_{name}:\n.asciz "{ns}"\n.previous\n'
        f'.section "___ksymtab+{name}","a"\n.balign 4\n__ksymtab_{name}:\n'
        f'.long {name} - .\n.long __kstrtab_{name} - .\n.long __kstrtabns_{name} - .\n.previous\n',
        f'.section "___kflagstab+{name}","a"\n__flags_{name}:\n.byte {i%2}\n.previous\n'):
        lines.append('asm('+json.dumps(body)+');')
lines += ['struct other { int field; };',
          '_Static_assert(sizeof("value") - 1 == __builtin_strlen("value"), "MODULE_INFO(key, ...) contains embedded NUL byte");',
          'static const char info[] __attribute__((__used__)) __attribute__((__section__(".modinfo"))) __attribute__((__aligned__(1))) = "key=value";']
text='\n'.join(lines)+'\n'
Path('exports.c').write_text(text)
Path('bad-ref.c').write_text(text.replace('.long item_44 - .','.long item_45 - .'))
Path('bad-gap.c').write_text(text.replace('struct other','int retained = 1;\nstruct other'))
Path('bad-tail.c').write_text(text+'int tail;\n')
Path('bad-prefix.c').write_text('int live(void) { return 5; }\n'+text)
PY
flags=(--target=aarch64-linux-gnu -O2 -fno-PIE -faddrsig -mbranch-protection=pac-ret -c)
clang "${flags[@]}" exports.c -o reference.o
flags+=(--elf-layout=llvm "--elf-ident=$(clang --version | head -1)")
for i in 1 2 3; do
    "$cc" "${flags[@]}" exports.c -o "$i.o"
    cmp "$i.o" reference.o
done
for src in bad-*.c; do
    if "$cc" "${flags[@]}" "$src" -o bad.o 2>error.log; then exit 1; fi
    grep 'gpucc: AArch64:' error.log
    test ! -f bad.o
done
