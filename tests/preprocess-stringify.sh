#!/bin/bash
# Only outer padding and blank lines may vary in -E output.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/input.c" <<'SRC'
#define RAW(x) #x
#define EXPAND(x) RAW(x)
#define MAJOR 1
#define MINOR 5
#define PATCH 7
#define VERSION MAJOR.MINOR.PATCH
#define LEFT() red
#define RIGHT() blue
#define EMPTY
#define WRAP(x) ( x )
#define PAIR(a,b) RAW(a.b)
#define CAT_RAW(a,b) a##b
#define CAT(a,b) CAT_RAW(a,b)

RAW(MAJOR.MINOR.PATCH)
EXPAND(VERSION)
EXPAND(MAJOR.MINOR.PATCH)
EXPAND(MAJOR  .   MINOR . PATCH)
EXPAND(MAJOR. MINOR .PATCH)
EXPAND(MAJOR/**/.MINOR.PATCH)
RAW(/**/a/* ignored */b/**/)
RAW(a// ignored
b)
RAW("a  /**/ b")
PAIR(/**/MAJOR/**/, MINOR)
EXPAND(LEFT()RIGHT())
EXPAND(LEFT() RIGHT())
EXPAND(LEFT()/**/RIGHT())
EXPAND(LEFT(
)RIGHT())
EXPAND(WRAP(MAJOR))
EXPAND(MAJOR+EMPTY+MINOR)
EXPAND(CAT(MAJOR,MINOR))
SRC

cat >"$tmp/expected" <<'OUT'
"MAJOR.MINOR.PATCH"
"1.5.7"
"1.5.7"
"1 . 5 . 7"
"1. 5 .7"
"1 .5.7"
"a b"
"a b"
"\"a  /**/ b\""
"1.5"
"redblue"
"red blue"
"red blue"
"redblue"
"( 1 )"
"1++5"
"15"
OUT

"${GPUCC:-./build/gpucc}" -E -P "$tmp/input.c" |
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' >"$tmp/actual"
diff -u "$tmp/expected" "$tmp/actual"
