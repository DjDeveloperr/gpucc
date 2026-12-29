#!/bin/bash
# CPU-only parity with LLVM's AArch64 PAC-return object layout.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
cat >cuda_runtime.h <<'CPP'
#pragma once
#include <stddef.h>
#define __host__
#define __device__
#define __forceinline__ inline
#define __noinline__
struct cudaDeviceProp { int multiProcessorCount,major,minor; size_t totalGlobalMem; };
int cudaGetDevice(int*);
int cudaGetDeviceProperties(cudaDeviceProp*,int);
constexpr int cudaFuncAttributePreferredSharedMemoryCarveout=0,cudaSharedmemCarveoutMaxL1=0;
int cudaFuncSetAttribute(const void*,int,int);
CPP
"${CXX:-c++}" -std=c++17 -pthread -Wall -Wextra -Werror -Wno-unknown-pragmas \
    -I. -I"$root/src" "$root/tests/aarch64/exports-elf.cpp" -o emit
ident=$(clang --version | sed -n '1p')
compare() {
    ./emit "$1" "$2" "$ident" >actual.o
    clang --target=aarch64-linux-gnu -mbranch-protection=pac-ret -faddrsig -c sample.c -o reference.o
    cmp actual.o reference.o
}
compare 1 0
compare 0 3
compare 4 5
# Cross the one- and two-byte ULEB128 boundaries inside .llvm_addrsig.
compare 20 6
compare 2729 8
# Cross worker boundaries with hundreds of metadata records and suffixes.
compare 1027 1013
