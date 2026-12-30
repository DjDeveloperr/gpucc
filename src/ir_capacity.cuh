#pragma once
#include <stdint.h>

namespace ir_capacity {
// The ordered ARM64 parser reserves one span per live function. The sum
// of the uncapped requests bounds the sum of the capped reservations.
__host__ __device__ constexpr uint64_t requested(uint64_t tokens, uint32_t functions) {
    return tokens * 6ull + uint64_t(functions) * 1536;
}

__host__ __device__ constexpr uint32_t function(uint32_t tokens) {
    uint64_t n = requested(tokens, 1);
    return n > 512u * 1024 ? 512u * 1024 : uint32_t(n);
}

constexpr uint32_t ordered(uint64_t tokens, uint32_t functions, uint32_t limit) {
    // Round to 64 KiB of IrOp storage to reuse the allocation across
    // similarly sized waves. Keep a valid sentinel for data-only inputs.
    uint64_t n = requested(tokens, functions);
    if (!n) return 1;
    n = (n + 4095) & ~4095ull;
    return n > limit ? limit : uint32_t(n);
}

struct WideCount {
    __host__ __device__ constexpr uint64_t operator()(uint32_t count) const { return count; }
};
}
