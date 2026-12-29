#include <algorithm>
#include <cassert>
#include <random>
#include <vector>
#include "gpu_x86_enc.cuh"
#include "gpu_a64_data_order.cuh"

int main() {
    std::mt19937 rng(146);
    for (unsigned n : {0u,1u,2u,3u,17u,63u,256u,257u,4095u,65536u}) {
        std::vector<RelocRec> a(n), b(n);
        for (unsigned i=0;i<n;++i) {
            a[i].target_id=i;
            a[i].src_sec=rng()%8;
            a[i].offset=rng()%29;
        }
        auto expected=a;
        std::stable_sort(expected.begin(),expected.end(),a64_data_order::before);
        for (unsigned w=1;w<n;w*=2) {
            for (unsigned i=0;i<n;++i)
                b.at(a64_data_order::rank(a.data(),n,i,w))=a[i];
            a.swap(b);
        }
        for (unsigned i=0;i<n;++i) assert(a[i].target_id==expected[i].target_id);
    }
}
