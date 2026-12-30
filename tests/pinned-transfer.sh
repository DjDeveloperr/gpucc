#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -Isrc -Itests/aarch64/coff tests/pinned-transfer.cpp -o "$tmp/test"
"$tmp/test"
