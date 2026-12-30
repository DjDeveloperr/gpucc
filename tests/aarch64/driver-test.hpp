#pragma once
// Compile the driver through parse_cli_opts with the CPU-only CUDA shim.
// No allocation or transfer through the CUDA runtime is allowed here.
#include <cassert>
#include <cstdlib>
#include <string>
#include <vector>
using cudaError_t = int;
enum { cudaSuccess, cudaMemcpyHostToDevice, cudaMemcpyDeviceToHost };
const char* cudaGetErrorString(cudaError_t) { std::abort(); }
int cudaFree(void*);
template<class T> int cudaMalloc(T**, size_t);
int cudaMemcpy(void*, const void*, size_t, int) { std::abort(); }
int cudaFreeHost(void*) { std::abort(); }
int cudaMallocHost(char**, size_t) { std::abort(); }

#include "driver.inc"

using Args = std::vector<std::string>;

static bool parse(Args args, CliOpts& opt) {
    std::vector<char*> argv;
    for (auto& arg : args) argv.push_back(arg.data());
    return parse_cli_opts(argv.size(), argv.data(), opt);
}

static void reject(const Args& args) {
    CliOpts opt;
    assert(!parse(args, opt));
}
