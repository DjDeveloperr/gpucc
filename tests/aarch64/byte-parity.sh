#!/bin/bash
# Version-sensitive by design. Check the actual local compilers, including
# unwind metadata, relocations, symbol order, section padding and .comment.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp tests/aarch64/{count,export-count}.c "$tmp/"
cat >"$tmp/field.c" <<'SRC'
unsigned extract_byte(unsigned char x) {
    return (x & 7) + (x >> 3) * 19;
}
SRC
cat >"$tmp/tables.c" <<'SRC'
const unsigned char steps[64] = { 0, 1, 3, 6, 10 };
const unsigned scale[16] = { 0x100, 0x1000, 0x10000 };
const unsigned char larger[256] __attribute__((aligned(32))) = { 127, 255 };
SRC
cat >"$tmp/sibling.c" <<'SRC'
extern float convert(double, _Bool);
float normal(double d) { return convert(d, 0); }
float alternate(double d) { return convert(d, 1); }
SRC
python3 - "$tmp" <<'PY'
import json, subprocess, sys
from pathlib import Path
root = Path(sys.argv[1])
db = []
for stem, command in [
    ('field', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
               '-mbranch-protection=pac-ret', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('export-count', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
                      '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('count', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
               '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('tables', ['aarch64-linux-gnu-gcc', '-O3', '-fdata-sections', '-fPIC', '-fvisibility=hidden']),
    ('sibling', ['aarch64-linux-gnu-gcc', '-O3', '-ffunction-sections', '-fPIC', '-fvisibility=hidden'])
]:
    source = stem + '.c'
    args = command + ['-c', source, '-o', stem + '.o']
    subprocess.run(args, cwd=root, check=True)
    db.append(dict(directory=str(root), file=source, arguments=args))
(root/'db.json').write_text(json.dumps(db))
PY
python3 scripts/arm64_parity.py capture "$tmp/db.json" "$tmp/capture" --verify-reference
status=0
python3 scripts/arm64_parity.py check "$tmp/capture" "$tmp/report.jsonl" \
    --source-db "$tmp/db.json" --gpucc "${GPUCC:-./build/gpucc}" \
    --repeat 3 --match-elf --objects "$tmp/objects" || status=$?
cat "$tmp/report.jsonl"
exit "$status"
