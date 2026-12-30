#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=$(dirname "$0")
"${CXX:-c++}" -std=c++17 -I"$src/coff" -I"$src/../../src" "$src/data-window.cpp" -o "$tmp/check"
"$tmp/check"
