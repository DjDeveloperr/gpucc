#!/bin/bash
# Compare Clang's section order, local references, and anonymous names.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/packed.c" <<'SRC'
struct row { const char *text; unsigned value; };
struct descriptor { const struct row *rows; unsigned count; };
extern const struct descriptor registry;
static const struct row rows[] __attribute__((section(".const.list"))) = {{"first",7},{"second",8}};
const struct descriptor registry __attribute__((section(".const.list"))) = {rows,2};
SRC
sed 's/unsigned value/unsigned long value/' "$tmp/packed.c" >"$tmp/dense.c"
cat >"$tmp/cases.c" <<'SRC'
struct token { const unsigned char *data; unsigned char size; };
struct row { const char *name; const struct token *value; unsigned tag; };
struct descriptor { const char *name; const struct row *rows; unsigned count; };
extern const struct descriptor registry;
static const struct row rows[] = {
    { "first", &(const struct token){ (const unsigned char[]){1,2,3}, sizeof((unsigned char[]){1,2,3}) }, 2 },
    { "second", &(const struct token){ (const unsigned char[]){4,5,6}, sizeof((unsigned char[]){4,5,6}) }, 3 },
    { "third", &(const struct token){ (const unsigned char[]){7,8,9}, sizeof((unsigned char[]){7,8,9}) }, 4 },
};
const struct descriptor registry = {"main", rows, 3};
SRC
cat >"$tmp/combined.c" <<'SRC'
struct row { unsigned id; const char *label; };
struct point { unsigned x, y; };
struct descriptor { const struct row *rows; const unsigned *ops; const struct point *points; unsigned count; };
extern const struct descriptor registry;
extern const unsigned ops;
static const struct row values[] = {{4,"a1"},{2,"b3"}};
static const struct point coords[] = {{3,5}};
const struct descriptor registry = {values, &ops, coords, 2};
SRC
cat >"$tmp/shared.c" <<'SRC'
struct record { const char *name, *kind, *suffix, *empty; const int *owner; };
extern const int owner;
const struct record left = {"left", "category", "gory", "", &owner};
const struct record right = {"right", "category", "gory", "", &owner};
SRC
python3 - "$tmp" <<'PY'
import json, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1]).resolve()
db = []
for source in sorted(root.glob("*.c")):
    args = ["clang", "--target=aarch64-linux-gnu", "-O2", "-fno-PIE", "-mgeneral-regs-only",
            "-fno-asynchronous-unwind-tables", "-fno-unwind-tables",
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
