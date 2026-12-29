#include <arm_neon.h>
#include <stdarg.h>

#if !defined(__ARM_NEON) || defined(__ARM_FEATURE_CRYPTO)
#error Expected base ARMv8-A SIMD
#endif

typedef uint8x16_t V;
typedef uint8x16x4_t Block;

void swap_rb(uint8_t *dst, const uint8_t *src)
{
    Block b = vld4q_u8(src);
    Block out = { .val = { b.val[2], b.val[1], b.val[0], b.val[3] } };
    vst4q_u8(dst, out);
}

Block rotate4(Block a)
{
    Block b = { .val = { a.val[1], a.val[2], a.val[3], a.val[0] } };
    return b;
}

Block spill4(Block a, V b, Block c, V d)
{
    c.val[0] = a.val[3];
    c.val[1] = b;
    c.val[3] = d;
    return c;
}

extern Block external4(Block, V, Block, V);
Block call4(Block a, Block b)
{
    return external4(b, a.val[2], a, b.val[1]);
}

Block variadic4(int n, ...)
{
    va_list ap;
    va_start(ap, n);
    Block b = va_arg(ap, Block);
    for (int i = 1; i < n; ++i)
        b = va_arg(ap, Block);
    va_end(ap);
    return b;
}
