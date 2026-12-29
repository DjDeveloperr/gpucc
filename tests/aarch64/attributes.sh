#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -Werror=undef)
cat >"$tmp/compat.h" <<'SRC'
#ifndef __has_attribute
#define __has_attribute(x) 0
#endif
#if defined(__has_attribute) && __has_attribute(fallthrough)
#define CONTINUE_CASE __attribute__((fallthrough))
#else
#define CONTINUE_CASE do {} while (0)
#endif
SRC
cat >"$tmp/probe.c" <<'SRC'
#include "compat.h"
#if defined(__has_attribute) && __has_attribute(__aligned__) && !__has_attribute(unknown)
int probes_work;
#endif
#if !__has_attribute(fallthrough) || !__has_attribute(__aligned__)
#error failed to evaluate attribute in a folded condition
#endif
int cascade(int key, int x) {
    switch (key) {
    case 1:
        if (x < 0) return 1;
        CONTINUE_CASE;
    case 2:
        return 2;
    default:
        return 3;
    }
}
#undef __has_attribute
#ifdef __has_attribute
int still_defined;
#endif
#define __has_attribute(x) 0
#if __has_attribute(weak)
int override_failed;
#endif
SRC
"${target[@]}" -E -P "$tmp/probe.c" >"$tmp/probe.i"
cat "$tmp/probe.i"
grep -F 'probes_work' "$tmp/probe.i"
grep -F 'fallthrough' "$tmp/probe.i"
if grep -E 'override_failed|still_defined' "$tmp/probe.i"; then exit 1; fi
"${target[@]}" -Werror=implicit-fallthrough -c "$tmp/probe.c" -o "$tmp/probe.o"
test -s "$tmp/probe.o"
# Exercise constant folding too. -Wundef disables the conditional cache.
"${target[@]:0:3}" -Werror=implicit-fallthrough -c "$tmp/probe.c" -o "$tmp/folded.o"
cmp "$tmp/probe.o" "$tmp/folded.o"
