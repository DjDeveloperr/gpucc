#include <arm_neon.h>
#include <assert.h>

typedef uint64x2_t Q;
typedef uint32x2_t D;
extern Q accumulate(Q, D, D);
extern Q split_product(Q, Q);
extern D shifted_words(Q);
extern Q shifted_bits(Q);
extern Q shift_all(Q);
extern uint32x4x2_t unzip_words(Q, Q);
extern Q pair_product(Q, Q);
extern Q scale(Q, uint32_t);
extern Q fold(Q);

static uint64_t halves(uint64_t x) {
    return (uint32_t)x * (x >> 32);
}

int main(void) {
    Q x = { UINT64_MAX, UINT64_C(0x80000000ffffffff) };
    Q y = { UINT64_C(0x0123456789abcdef), UINT64_C(0xfedcba9876543210) };
    for (unsigned i = 0; i < 1024; ++i) {
        uint32_t k = UINT32_MAX - i * 0x9c2145d3u;
        D a = { (uint32_t)x[0], (uint32_t)x[1] };
        D b = { y[0] >> 32, y[1] >> 32 };
        Q sum = accumulate(y, a, b);
        Q split = split_product(y, x);
        D words = shifted_words(x);
        Q bits = shifted_bits(x);
        Q all = shift_all(x);
        uint32x4x2_t parts = unzip_words(x, y);
        Q pair = pair_product(x, y);
        Q scaled = scale(x, k);
        Q folded = fold(x);
        for (unsigned lane = 0; lane < 2; ++lane) {
            uint64_t u = x[lane], v = y[lane];
            assert(sum[lane] == v + (uint64_t)a[lane] * b[lane]);
            assert(split[lane] == v + halves(u));
            assert(words[lane] == (uint32_t)(u >> 1));
            assert(bits[lane] == u >> 1);
            assert(all[lane] == 0);
            assert(parts.val[0][lane] == (uint32_t)u);
            assert(parts.val[1][lane] == u >> 32);
            assert(parts.val[0][lane + 2] == (uint32_t)v);
            assert(parts.val[1][lane + 2] == v >> 32);
            assert(pair[lane] == u + halves(u) + v + halves(v));
            assert(scaled[lane] == u * k);
            assert(folded[lane] == (u ^ (u >> 47)));
            x[lane] = v + u * 0x100000001b3ULL;
            y[lane] = (u << 29) ^ (v >> 7) ^ k;
        }
    }
}
