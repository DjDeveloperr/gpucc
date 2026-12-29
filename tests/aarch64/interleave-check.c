#include <arm_neon.h>
#include <string.h>

typedef uint8x16_t V;
typedef uint8x16x4_t Block;
extern void swap_rb(uint8_t *, const uint8_t *);
extern Block rotate4(Block);
extern Block spill4(Block, V, Block, V);
extern Block call4(Block, Block);
extern Block variadic4(int, ...);

Block external4(Block a, V b, Block c, V d)
{
    return (Block){ .val = { a.val[3], b, c.val[2], d } };
}

int main(void)
{
    uint8_t src[128], dst[96], expected[96];
    for (int i = 0; i < 128; ++i) src[i] = (i * 67 + 13) & 255;
    for (int offset = 0; offset < 16; ++offset) {
        const uint8_t *p = src + offset;
        memset(dst, 0xa5, sizeof(dst));
        memcpy(expected, dst, sizeof(expected));
        for (int i = 0; i < 64; ++i)
            expected[16-offset+i] = p[(i & 1) ? i : i ^ 2];
        swap_rb(dst + 16-offset, p);
        if (memcmp(expected, dst, sizeof(dst))) return 1;
        Block a = vld4q_u8(p), b = vld4q_u8(p+37);
        Block r = rotate4(a);
        Block e = { .val = { a.val[1], a.val[2], a.val[3], a.val[0] } };
        if (memcmp(&r, &e, sizeof(r))) return 2;
        r = spill4(a, b.val[3], b, a.val[1]);
        e = external4(a, b.val[3], b, a.val[1]);
        if (memcmp(&r, &e, sizeof(r))) return 3;
        r = call4(a, b);
        e = external4(b, a.val[2], a, b.val[1]);
        if (memcmp(&r, &e, sizeof(r))) return 4;
        r = variadic4(2, a, b);
        if (memcmp(&r, &b, sizeof(r))) return 5;
        r = variadic4(3, b, b, a);
        if (memcmp(&r, &a, sizeof(r))) return 6;
    }
    return 0;
}
