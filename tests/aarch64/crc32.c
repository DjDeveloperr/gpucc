#include <arm_acle.h>
#if !defined(__ARM_FEATURE_CRC32) || !defined(__ARM_FEATURE_ATOMICS)
#error missing architecture feature
#endif
uint32_t crc32_all(uint32_t seed, uint64_t x) {
    seed = __crc32b(seed,x);
    seed = __crc32h(seed,x);
    seed = __crc32w(seed,x);
    return __crc32d(seed,x);
}
uint32_t crc32c_all(uint32_t seed, uint64_t x) {
    seed = __crc32cb(seed,x);
    seed = __crc32ch(seed,x);
    seed = __crc32cw(seed,x);
    return __crc32cd(seed,x);
}
