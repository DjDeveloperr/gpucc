#!/bin/bash
# Exercise expansion at different definition epochs of the same header.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/values.h" <<'SRC'
WRAP(value+SETTING)
WRAP(value+__COUNTER__)
WRAP(value+__LINE__)
WRAP(value+__FILE__)
WRAP(nested(value, ")", SETTING))
WRAP(nested(value, /* ) , */ SETTING))
WRAP(nested(value,
            __LINE__))
WRAP(nested(value, ')') / 2)
WRAP(__ordinary_identifier+__COUNTER__)
SRC

# SETTING and AUX_1897 have identical low 13 FNV-1a bits, as do WRAP
# and AUX_1356. Leave the unrelated definitions ahead of both in the chains.
cat >"$tmp/input.c" <<'SRC'
#define WRAP(x) ((x) + SETTING)
#define SETTING 7
#include "values.h"
#undef SETTING
#include "values.h"
#define SETTING 19
#include "values.h"
#define AUX_1897 5
#define AUX_1356 3
AUX_1897 AUX_1356 __COUNTER__ __LINE__ __FILE__
SRC

# Read preprocessed tokens without expanding missed builtins a second time.
tokens() {
    "$1" --target=aarch64-linux-gnu -E -P "$tmp/input.c" -o "$tmp/$2.i"
    clang -x cpp-output -fsyntax-only -Xclang -dump-tokens "$tmp/$2.i" 2>"$tmp/$2.dump"
    sed -E "s/'[[:space:]]+(Loc=<|\\[).*/'/" "$tmp/$2.dump" >"$tmp/$2.tokens"
}
tokens clang reference
tokens "${GPUCC:-./build/gpucc}" actual
diff -u "$tmp/reference.tokens" "$tmp/actual.tokens"
