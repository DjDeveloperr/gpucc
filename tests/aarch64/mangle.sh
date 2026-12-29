#!/bin/bash
# CPU only. Compare the complete set of raw text symbols, including locals.
set -euo pipefail
cd "$(dirname "$0")"
export LC_ALL=C
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror mangle.cpp -o "$tmp/driver"
compare() {
    local dialect=$1
    shift
    "$@" -std=c++17 -O0 -DMANGLE_REFERENCE -c mangle.cpp -o "$tmp/reference.o"
    "${AARCH64_NM:-aarch64-linux-gnu-nm}" --defined-only "$tmp/reference.o" |
        awk '$2 ~ /^[tTwW]$/ && $3 !~ /^\$/ { print $3 }' | sort >"$tmp/expected"
    "$tmp/driver" "$dialect" | sort >"$tmp/actual"
    diff -u "$tmp/expected" "$tmp/actual"
    echo "$dialect: $(wc -l <"$tmp/actual") AArch64 symbols matched"
}
compare gcc "${AARCH64_CXX:-aarch64-linux-gnu-g++}"
if command -v clang++ >/dev/null; then
    compare clang clang++ --target=aarch64-linux-gnu
fi
