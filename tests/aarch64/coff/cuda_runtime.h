// Test-only declarations to compile the real device writer and record types
// as ordinary C++. No CUDA runtime, GPU, or production host writer.
#pragma once
#include <cstddef>
#define __host__
#define __device__
#define __global__
#define __forceinline__ inline
struct cudaDeviceProp { int multiProcessorCount, major, minor; size_t totalGlobalMem; };
enum { cudaFuncAttributePreferredSharedMemoryCarveout, cudaSharedmemCarveoutMaxL1 };
void cudaGetDevice(int*);
void cudaGetDeviceProperties(cudaDeviceProp*, int);
void cudaFuncSetAttribute(const void*, int, int);
void __threadfence();
template<class T> T atomicAdd(T*,T);
template<class T> T atomicCAS(T*,T,T);
template<class T> T atomicExch(T*,T);
#define __noinline__
