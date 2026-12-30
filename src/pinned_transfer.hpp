#pragma once
#include "common.cuh"

// One reusable page-locked host buffer per transfer in flight. Requests
// above the output ceiling continue through the ordinary host vector.
class PinnedTransfer {
    char* ptr = nullptr;
    size_t cap = 0;

public:
    PinnedTransfer() = default;
    PinnedTransfer(const PinnedTransfer&) = delete;
    PinnedTransfer& operator=(const PinnedTransfer&) = delete;

    ~PinnedTransfer() {
        if (ptr) cudaFreeHost(ptr);
    }

    size_t capacity() const { return cap; }

    char* ensure(size_t bytes, size_t limit = SIZE_MAX) {
        if (!bytes || bytes > limit) return nullptr;
        if (bytes <= cap) return ptr;
        // Grow by 25% with a 64 KiB minimum. Bound before adding and
        // rounding, including callers that don't set an output ceiling.
        size_t room = limit - bytes;
        size_t extra = bytes / 4;
        size_t next = bytes + (extra < room ? extra : room);
        if (next < 65536) next = limit < 65536 ? limit : 65536;
        size_t padding = (-next) & size_t(4095);
        next += padding < limit - next ? padding : limit - next;
        if (ptr) CUDA_CHECK(cudaFreeHost(ptr));
        CUDA_CHECK(cudaMallocHost(&ptr, next));
        cap = next;
        return ptr;
    }
};
