#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -ffunction-sections -Wl,--gc-sections \
    -Icoff -I../../src field-update.cpp -o "$tmp/select"
"$tmp/select" >"$tmp/update.s"
cat >"$tmp/check.c" <<'SRC'
#include <assert.h>
#include <stdint.h>
#include <string.h>
struct inner { uint32_t data[16]; };
struct outer { struct inner *ptr[200]; };
extern void clear_nested(struct outer *);
extern void set_nested(struct outer *);
extern void toggle_direct(struct inner *);
int main(void) {
    struct inner actual, expected;
    struct outer parent = {0};
    for (unsigned i=0; i<256; ++i) {
        memset(&actual, i, sizeof actual);
        expected = actual;
        parent.ptr[194] = &actual;
        clear_nested(&parent);
        parent.ptr[194] = 0;
        expected.data[12] &= ~2u;
        assert(!memcmp(&actual, &expected, sizeof actual));
        parent.ptr[3] = &actual;
        set_nested(&parent);
        parent.ptr[3] = 0;
        expected.data[3] |= 0x00ff00ffu;
        assert(!memcmp(&actual, &expected, sizeof actual));
        toggle_direct(&actual);
        expected.data[3] ^= ~15u;
        assert(!memcmp(&actual, &expected, sizeof actual));
    }
}
SRC
aarch64-linux-gnu-gcc -O2 -static "$tmp/update.s" "$tmp/check.c" -o "$tmp/check"
timeout 10 qemu-aarch64-static "$tmp/check"
