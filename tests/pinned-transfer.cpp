// Host allocation accounting only. The CUDA shim never touches the GPU.
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <unordered_map>

using cudaError_t = int;
constexpr int cudaSuccess = 0;
const char* cudaGetErrorString(int) { return "test allocation failed"; }
static std::unordered_map<void*, size_t> live;
static unsigned allocations;
static size_t peak;
int cudaMallocHost(char** dst, size_t bytes) {
    *dst = static_cast<char*>(std::malloc(bytes));
    if (!*dst) return 1;
    assert(live.emplace(*dst, bytes).second);
    ++allocations;
    size_t used=0;
    for (auto& b : live) used+=b.second;
    if (used>peak) peak=used;
    return 0;
}
int cudaFreeHost(void* p) {
    assert(live.erase(p)==1);
    std::free(p);
    return 0;
}
#include "pinned_transfer.hpp"

int main() {
    {
        constexpr size_t limit = 64u << 20;
        PinnedTransfer output[2], upload;
        assert(live.empty() && !output[0].ensure(0,limit));
        char* a=output[0].ensure(50000,limit);
        assert(a && output[0].capacity()==65536 && output[1].capacity()==0);
        a[49999]=42;
        for (unsigned i=0; i<100; ++i)
            assert(output[0].ensure(50000+i,limit)==a);
        assert(allocations==1 && peak==65536);
        assert(upload.ensure(1000000) && upload.capacity()>=1000000);
        assert(upload.capacity()%4096==0);
        assert(output[1].ensure(65537,limit));
        assert(output[1].capacity()==86016);
        assert(output[1].ensure(99999,100000));
        assert(output[1].capacity()==100000);
        assert(!output[1].ensure(100001,100000));
        assert(!output[1].ensure(SIZE_MAX,limit));
        assert(a[49999]==42 && live.size()==3);
        assert(output[0].ensure(100000,limit));
        assert(peak==upload.capacity()+output[0].capacity()+output[1].capacity());
    }
    assert(live.empty());
}
