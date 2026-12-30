#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections \
    -Icoff -I../../src literal-pool.cpp -o "$tmp/check"
"$tmp/check"
