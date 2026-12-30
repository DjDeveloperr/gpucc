#!/bin/bash
# Run the real frontend and AAPCS64 caller for both 128-bit scalar types.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/fabsl.cpp" <<'SRC'
namespace std {
    inline constexpr long double abs(long double x) { return __builtin_fabsl(x); }
}
extern "C" long double direct(long double x) { return __builtin_fabsl(x); }
extern "C" long double wrapped(long double y) { return std::abs(y); }
SRC
cat >"$tmp/intabs.cpp" <<'SRC'
namespace std {
    __extension__ inline constexpr __int128 abs(__int128 x) { return x >= 0 ? x : -x; }
}
extern "C" __int128 direct(__int128 x) { return x >= 0 ? x : -x; }
extern "C" __int128 wrapped(__int128 y) { return std::abs(y); }
SRC
for kind in fabsl intabs; do
    for pass in 1 2 3; do
        "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -std=gnu++17 -O3 \
            -c "$tmp/$kind.cpp" -o "$tmp/$kind-$pass.o"
        if ((pass > 1)); then cmp "$tmp/$kind-1.o" "$tmp/$kind-$pass.o"; fi
    done
    aarch64-linux-gnu-gcc -std=c11 -O2 -static "tests/aarch64/$kind-check.c" \
        "$tmp/$kind-1.o" -o "$tmp/check"
    timeout 15 qemu-aarch64-static "$tmp/check"
    echo "$kind direct and qualified calls passed"
done
