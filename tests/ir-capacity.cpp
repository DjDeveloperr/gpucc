#include <cuda_runtime.h>
#include "ir_capacity.cuh"
#include <cassert>
#include <random>

int main() {
    constexpr unsigned cap = 144u << 20;
    static_assert(ir_capacity::ordered(0,0,cap)==1);
    static_assert(ir_capacity::ordered(1,1,cap)==4096);
    static_assert(ir_capacity::ordered(0,16,cap)==24576);
    static_assert(ir_capacity::ordered(4096,1,12345)==12345);
    static_assert(ir_capacity::ordered(1ull<<32,1,cap)==cap);
    static_assert(ir_capacity::function(UINT32_MAX)==524288);
    static_assert(ir_capacity::WideCount{}(UINT32_MAX)+1==(1ull<<32));
    std::mt19937 rng(17);
    for (unsigned trial=0; trial<10000; ++trial) {
        uint64_t sum=0, reserved=0;
        unsigned jobs=1+rng()%256;
        for (unsigned i=0;i<jobs;++i) {
            unsigned n=rng()%(trial%2 ? 1024 : 150000);
            sum+=n;
            reserved+=ir_capacity::function(n);
        }
        unsigned arena=ir_capacity::ordered(sum,jobs,cap);
        assert(arena<=cap && arena>=reserved);
        assert(arena%4096==0);
        assert(arena<=sum*6+jobs*1536+4095);
    }
}
