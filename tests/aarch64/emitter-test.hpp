#pragma once
// Host declarations for single-lane tests of the device recorder and emitter.
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#define GPUCC_TEST_DECLARATIONS_ONLY 1
#include "ir-test.hpp"
Threads threadIdx, blockIdx, blockDim, gridDim;
ulonglong2 make_ulonglong2(uint64_t x, uint64_t y) { return {x, y}; }
uint64_t clock64() { return 0; }
template <class T> T atomicAdd(T* p, T v) { return std::atomic_ref(*p).fetch_add(v); }
template <class T> T atomicCAS(T* p, T c, T v) {
    std::atomic_ref(*p).compare_exchange_strong(c, v);
    return c;
}
template <class T> T atomicExch(T* p, T v) { return std::atomic_ref(*p).exchange(v); }
void __threadfence() {}
template <class T> T __ldg(const T* p) { return *p; }
template <class T> unsigned __match_any_sync(unsigned, T);
unsigned __ballot_sync(unsigned, bool);
#define __popc __builtin_popcount
#define __popcll __builtin_popcountll
#define __clz __builtin_clz
#define __clzll __builtin_clzll
#define __ffs __builtin_ffs
#define __ffsll __builtin_ffsll
template <class T> T atomicMin(T* p, T v) { return *p = std::min(*p, v); }
#define GPUCC_ARCH_D_ONLY 1
// Same order as arch_d.cu, so an IR name that cannot be found there fails here.
#include "gpu_func_codegen.cuh"
#include "gpu_ir.cuh"
#include "gpu_aarch64.cuh"
