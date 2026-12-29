#ifndef GPUCC_ARM_ACLE_H
#define GPUCC_ARM_ACLE_H
#include <stdint.h>

#ifdef __ARM_FEATURE_CRC32
#define __crc32b(c, x)  __builtin_aarch64_crc32b((c), (x))
#define __crc32h(c, x)  __builtin_aarch64_crc32h((c), (x))
#define __crc32w(c, x)  __builtin_aarch64_crc32w((c), (x))
#define __crc32d(c, x)  __builtin_aarch64_crc32x((c), (x))
#define __crc32cb(c, x) __builtin_aarch64_crc32cb((c), (x))
#define __crc32ch(c, x) __builtin_aarch64_crc32ch((c), (x))
#define __crc32cw(c, x) __builtin_aarch64_crc32cw((c), (x))
#define __crc32cd(c, x) __builtin_aarch64_crc32cx((c), (x))
#endif
#endif
