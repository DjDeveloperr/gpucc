#ifndef GPUCC_ARM_NEON_H
#define GPUCC_ARM_NEON_H
#include <stdint.h>

// Little-endian 128-bit register storage. The compiler recognizes this
// reserved member pair for short-vector arguments, returns and bitwise XOR.
typedef struct __attribute__((aligned(16))) {
    uint64_t __gpucc_neon_lo, __gpucc_neon_hi;
} uint64x2_t;
typedef uint64x2_t poly64x2_t;
typedef uint64x2_t poly128_t;
typedef uint64x2_t uint8x16_t;
typedef uint64_t poly64_t;

static inline uint64x2_t vld1q_u64(const uint64_t *p) {
    uint64x2_t v;
    __builtin_memcpy(&v, p, 16);
    return v;
}
static inline uint8x16_t vld1q_u8(const uint8_t *p) {
    uint8x16_t v;
    __builtin_memcpy(&v, p, 16);
    return v;
}
static inline uint64x2_t vreinterpretq_u64_u8(uint8x16_t v) { return v; }
static inline uint64x2_t vreinterpretq_u64_p128(poly128_t v) { return v; }
static inline poly64x2_t vreinterpretq_p64_u64(uint64x2_t v) { return v; }
static inline poly128_t vmull_p64(poly64_t a, poly64_t b) {
    poly128_t product;
    __builtin_gpucc_pmull64(a, b, &product);
    return product;
}
static inline poly128_t vmull_high_p64(poly64x2_t a, poly64x2_t b) {
    return vmull_p64(a.__gpucc_neon_hi, b.__gpucc_neon_hi);
}
static inline uint64_t vgetq_lane_u64(uint64x2_t v, int lane) {
    return lane ? v.__gpucc_neon_hi : v.__gpucc_neon_lo;
}
static inline uint64x2_t vextq_u64(uint64x2_t a, uint64x2_t b, int lane) {
    if (!lane) return a;
    uint64x2_t v = { a.__gpucc_neon_hi, b.__gpucc_neon_lo };
    return v;
}
#endif
