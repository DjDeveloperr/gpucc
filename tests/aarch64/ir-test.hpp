#pragma once
// Exercise the real IR matcher on CPU. Only CUDA declarations are needed
// by the unrelated recording, register allocation and lowering routines.
#include "gpu_x86_enc.cuh"
#include "gpu_types.cuh"
#include <cassert>
#define __shared__
struct ulonglong2 { uint64_t x, y; };
ulonglong2 make_ulonglong2(uint64_t, uint64_t);
unsigned __popc(unsigned), __any_sync(unsigned, bool);
uint64_t clock64();
void __syncwarp();
template<class T> T atomicMax(T*, T);
template<class T> T atomicOr(T*, T);
template<class T> T __shfl_sync(unsigned, T, int);
template<class T> T __shfl_up_sync(unsigned, T, int);
template<class T> T __shfl_down_sync(unsigned, T, int);
template<class T> T __shfl_xor_sync(unsigned, T, int);
extern struct Threads { unsigned x; } threadIdx;
#ifndef GPUCC_TEST_DECLARATIONS_ONLY
#include "gpu_ir.cuh"
#endif
