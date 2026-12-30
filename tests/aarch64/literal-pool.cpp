#include "emitter-test.hpp"
#include "compiler_api.hpp"
#include <cstdio>
struct uint4 { unsigned x,y,z,w; };
void __syncthreads();
int __syncthreads_or(bool);
using std::min;
template<class T> T atomicOr(T* p,T v) { return *p|=v; }
#include "gpu_a64_layout.cuh"

using namespace a64_layout;

// Exercise reused merge scratch, disjoint ABS64 slots, mixed references
// and duplicate empty strings in both LLVM and GNU layouts.
int main() {
    alignas(16) uint8_t src[256]="a\0q\0a\0\0q\0aq\0";
    auto* r=(Rela*)(src+64);
    constexpr unsigned input[]={2,0,0,4,6,7,9,12};
    // "a" and "q" collide in the 16-slot hash table. Their full
    // bytes must be checked before reusing an entry.
    RelocRec rec[8]{};
    for (unsigned j=0;j<8;++j) {
        r[7-j]={8*j,((j==2 ? 4ull : 2ull)<<32)|257,input[j]};
        rec[j].target_kind=j==2 ? REL_SYM : REL_RODATA;
    }
    Section sh[7]{};
    sh[2].sh_size=13;
    sh[5].sh_type=1;
    sh[5].sh_size=64;
    sh[6].sh_info=5;
    sh[6].sh_type=4;
    sh[6].sh_size=8*sizeof(Rela);
    sh[6].sh_offset=64;
    Symbol symbols[5]{};
    symbols[2]={0,3,0,2,0,0};
    TuEnv env{};
    env.compile_flags=CF_A64_OPT;
    env.num_data_relocs=env.max_data_relocs=8;
    env.data_relocs=rec;
    LiteralPool pool{};
    auto llvm=[&]() {
        unsigned code=0,first=0;
        pool.count=0;
        bool strings=pool.llvm_owner(src,sh,7,env,symbols,5,code,first)==5;
        return strings && pool.order_initializers(src,sh,6,strings) && strings;
    };
    auto gnu=[&]() {
        unsigned sections[]={0,5,6};
        return pool.plan(src,sh,7,env,symbols,5,sections,3);
    };
    for (unsigned align : {1u,8u}) {
        assert(align==1 ? llvm() : gnu());
        uint8_t out[32];
        memset(out,0xff,sizeof(out));
        pool.write(src,sh,out);
        unsigned a=align==1 ? 2 : 8, empty=2*a, last=align==1 ? 5 : 24;
        unsigned expected[]={0,a,0,a,empty,0,last,empty};
        assert(pool.size==last+3 && out[pool.size]==0xff);
        for (unsigned j=0;j<8;++j) {
            if (j==2) continue;
            assert(pool.offset[j]==expected[j]);
            assert(!strcmp((char*)out+pool.offset[j],(char*)src+input[j]));
        }
        for (unsigned i=2; i<a; ++i) assert(!out[i]);
    }
    r[7].r_addend=3; assert(!llvm() && !gnu()); r[7].r_addend=2;
    src[10]=0; assert(!llvm() && !gnu()); src[10]='q';
    r[6].r_offset=4; assert(!llvm() && !gnu()); r[6].r_offset=8;
    rec[1].addend=1; assert(!llvm() && !gnu());
}
