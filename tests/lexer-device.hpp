#pragma once
// Host declarations for exercising device lexer helpers without CUDA.
#include <cmath>
#include "cuda_runtime.h"
#define GPUCC_LEXER_DEVICE_ONLY
inline int __ffs(unsigned value) { return __builtin_ffs(value); }
#define __shared__
#define __syncthreads() ((void)0)
template<class T> T __ldg(const T* p) { return *p; }
struct Index { unsigned x; };
static Index blockIdx{}, threadIdx{}, blockDim{1};
#include "gpu_lexer.cuh"
