#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -Wno-unknown-pragmas \
    -Icoff -I../../src exports-parser.cpp -o "$tmp/test"
"$tmp/test"
