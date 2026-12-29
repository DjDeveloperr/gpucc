#pragma once

namespace a64_data_order {
__device__ inline bool before(const RelocRec& a, const RelocRec& b) {
    return a.src_sec!=b.src_sec ? a.src_sec<b.src_sec : a.offset<b.offset;
}

// Merge adjacent sorted runs. Equal keys in the left run precede the right
// run, so each lane owns one unique destination even for identical offsets.
__device__ inline unsigned rank(const RelocRec* in, unsigned n, unsigned i, unsigned width) {
    unsigned base=i & ~(2*width-1);
    unsigned mid=base+width;
    if (mid>=n) return i;
    bool right=i>=mid;
    unsigned lo=right ? base : mid;
    unsigned hi=right ? mid : (mid+width<n ? mid+width : n);
    while (lo<hi) {
        unsigned m=(lo+hi)/2;
        bool earlier=right ? !before(in[i],in[m]) : before(in[m],in[i]);
        if (earlier) lo=m+1;
        else hi=m;
    }
    return i+lo-mid;
}

#ifdef __CUDACC__
// Initializer lanes reserve records atomically. Restore LLVM's address order
// once custom sections have final offsets, leaving instruction fixups alone.
static __global__ void order(TuEnv* envs, unsigned count, RelocRec* scratch, unsigned stride) {
    unsigned tid=threadIdx.x;
    RelocRec* tmp=scratch+blockIdx.x*stride;
    for (unsigned t=blockIdx.x; t<count; t+=gridDim.x) {
        RelocRec* data=envs[t].data_relocs;
        unsigned n=envs[t].num_data_relocs;
        bool inverted=false;
        for (unsigned i=tid+1; i<n; i+=blockDim.x)
            inverted |= before(data[i],data[i-1]);
        if (!__syncthreads_or(inverted)) continue;
        RelocRec* in=data;
        RelocRec* out=tmp;
        for (unsigned width=1; width<n; width*=2) {
            for (unsigned i=tid; i<n; i+=blockDim.x)
                out[rank(in,n,i,width)]=in[i];
            __syncthreads();
            RelocRec* last=in;
            in=out;
            out=last;
        }
        if (in!=data) {
            for (unsigned i=tid; i<n; i+=blockDim.x) data[i]=in[i];
            __syncthreads();
        }
    }
}
#endif
}
