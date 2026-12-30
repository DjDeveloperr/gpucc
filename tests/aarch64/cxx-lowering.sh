#!/usr/bin/env bash
# Exercise the actual token, C++ lowering and symbol helpers without CUDA.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Exclude CUDA launch code and CUB. Use the same single-range lexer and
# classifier as the device instead of inventing a second test tokenizer.
sed -n -e '/^__device__ .*bool lex_is_/p' \
       -e '/^__host__ __device__ constexpr uint64_t lex_kw_hash/,/^\/\/ Pass 1a:/p' \
       src/gpu_lexer.cuh > "$tmp/lexer-helpers.h"
sed -n -e '/^__device__ __noinline__ void pp_strip_comments_and_splice(/,/^}/p' \
       -e '/^__device__ inline bool pp_raw_pragma(/,/^}/p' \
       -e '/^static __device__ inline bool pp_cxx_builtin_marker(/,/^}/p' \
       -e '/^static __device__ __noinline__ int pp_feature_probe(.* {$/,/^}/p' \
       src/gpu_preprocess.cuh >> "$tmp/lexer-helpers.h"
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -Wno-unknown-pragmas -Wno-unused-parameter \
    -Isrc -Itests/aarch64/coff -I"$tmp" tests/aarch64/cxx-lowering.cpp -o "$tmp/check"
"$tmp/check"
