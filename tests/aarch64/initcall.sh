#!/bin/bash
# Compare whole objects with patchable functions in one or two text sections.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/single.c" <<'SRC'
static int __attribute__((section(".startup.text"), cold)) start(void) { return 2; }
static void * __attribute__((used, section(".discard.addressable"))) preserve = (void *)&start;
asm(".section \".initcall3.init\", \"a\"\n"
    "label_of_retained_section_longer_than_sixty_four_bytes_contains_complete_name3:\n"
    ".long start - .\n.previous\n");
SRC
cat >"$tmp/probe.c" <<'SRC'
static int probe(void) { return 7; }
int (*saved)(void) = probe;
SRC
cat "$tmp/single.c" >>"$tmp/probe.c"

python3 - "$tmp" <<'PY'
import json, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1]).resolve()
db = []
for source in sorted(root.glob("*.c")):
    args = ["clang", "--target=aarch64-linux-gnu", "-O2", "-fno-PIE", "-mgeneral-regs-only",
            "-fno-asynchronous-unwind-tables", "-fno-unwind-tables", "-mbranch-protection=pac-ret",
            "-falign-functions=8", "-fpatchable-function-entry=4,2",
            "-c", source.name, "-o", source.with_suffix(".o").name]
    subprocess.run(args, cwd=root, check=True)
    db.append(dict(directory=str(root), file=source.name, arguments=args))
(root/"db.json").write_text(json.dumps(db))
PY
python3 scripts/arm64_parity.py capture "$tmp/db.json" "$tmp/capture" --verify-reference
status=0
python3 scripts/arm64_parity.py check "$tmp/capture" "$tmp/report.jsonl" \
    --source-db "$tmp/db.json" --gpucc "${GPUCC:-./build/gpucc}" \
    --repeat 3 --match-elf --objects "$tmp/objects" || status=$?
cat "$tmp/report.jsonl"
exit "$status"
