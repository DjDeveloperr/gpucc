#pragma once
// Test-only cooperative execution of one 256-lane ELF writer block on one
// CPU thread. Only full-warp shuffles and uniform block barriers are supported.
// A lane yields at each collective so the unmodified device routines can use
// their shared arrays, scans and reductions.
#include <functional>
#include <ucontext.h>

namespace elf_test {
enum Stop { barrier, vote, shuffle, done };
static ucontext_t host, lanes[256];
static unsigned char stacks[256][32768];
static Stop stopped[256];
static unsigned values[256], results[256], sources[256];
static std::function<void()> kernel;

static void enter() {
    kernel();
    stopped[threadIdx.x]=done;
}

static unsigned suspend(Stop reason, unsigned value=0, unsigned source=0) {
    unsigned i=threadIdx.x;
    values[i]=value;
    sources[i]=source;
    stopped[i]=reason;
    if (swapcontext(&lanes[i],&host)) std::abort();
    return results[i];
}

static void run(std::function<void()> fn) {
    kernel=fn;
    blockDim.x=256;
    for (unsigned i=0; i<256; ++i) {
        auto& lane=lanes[i];
        if (getcontext(&lane)) std::abort();
        lane.uc_stack.ss_sp=stacks[i];
        lane.uc_stack.ss_size=sizeof(stacks[i]);
        lane.uc_stack.ss_flags=0;
        lane.uc_link=&host;
        makecontext(&lane,enter,0);
    }
    do {
        for (unsigned base=0; base<256; base+=32) {
            do {
                for (unsigned i=base; i<base+32; ++i) {
                    threadIdx.x=i;
                    if (swapcontext(&host,&lanes[i])) std::abort();
                    assert(stopped[i]==stopped[base]);
                }
                if (stopped[base]==shuffle)
                    for (unsigned i=base; i<base+32; ++i) results[i]=values[base+sources[i]];
            } while (stopped[base]==shuffle);
            assert(stopped[base]==stopped[0]);
        }
        if (stopped[0]==vote) {
            unsigned any=0;
            for (auto v:values) any|=v;
            std::fill_n(results,256,any);
        }
    } while (stopped[0]!=done);
    kernel={};
    blockDim.x=threadIdx.x=0;
}
} // namespace elf_test

template<class T> T __shfl_up_sync(unsigned mask,T v,int delta) {
    assert(mask==UINT32_MAX);
    int lane=threadIdx.x&31;
    return elf_test::suspend(elf_test::shuffle,v,lane>=delta ? lane-delta : lane);
}
template<class T> T __shfl_down_sync(unsigned mask,T v,int delta) {
    assert(mask==UINT32_MAX);
    int lane=threadIdx.x&31;
    return elf_test::suspend(elf_test::shuffle,v,lane+delta<32 ? lane+delta : lane);
}
struct uint4 { unsigned x,y,z,w; };
using std::min;
#undef __shared__
#define __shared__ static
#undef __syncthreads
#define __syncthreads() elf_test::suspend(elf_test::barrier)
#define __syncthreads_or(v) elf_test::suspend(elf_test::vote,v)
#include "gpu_elf.cuh"
#undef __syncthreads_or
#undef __syncthreads
#undef __shared__
