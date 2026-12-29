// Compare the two explicitly linked evaluators using this build's NIR ABI.
#include <inttypes.h>
#include <stdio.h>
#include "nir_constant_expressions.h"

extern __typeof__(nir_eval_const_opcode) reference_eval;

static uint64_t seed = 109;
static uint64_t sample(void) {
    seed = seed * UINT64_C(6364136223846793005) + 1;
    return seed ^ (seed >> 17);
}

int main(void) {
    const nir_op ops[] = {
        nir_op_iadd_sat, nir_op_isub_sat, nir_op_uadd_sat, nir_op_usub_sat,
        nir_op_iadd, nir_op_isub, nir_op_imul, nir_op_iand, nir_op_ior,
        nir_op_ixor, nir_op_imin, nir_op_imax, nir_op_umin, nir_op_umax
    };
    unsigned count = 0;
    for (unsigned k = 0; k < sizeof ops / sizeof *ops; ++k) {
        for (unsigned w = 8; w <= 64; w *= 2) {
            uint64_t mask = UINT64_MAX >> (64 - w), high = UINT64_C(1) << (w - 1);
            uint64_t edge[] = {0, 1, 2, mask, mask-1, high, high-1, high+1};
            for (unsigned t = 0; t < 2048; ++t) {
                nir_const_value a[16] = {0}, b[16] = {0}, ref[16] = {0}, gpu[16] = {0};
                nir_const_value *args[] = {a, b};
                uint16_t x = 7, y = 8;
                unsigned n = 1 + t % 4;
                for (unsigned j = 0; j < n; ++j) {
                    a[j].u64 = (t < 64 ? edge[t%8] : sample()) & mask;
                    b[j].u64 = (t < 64 ? edge[t/8] : sample()) & mask;
                }
                reference_eval(ops[k], ref, &x, n, w, args, 0);
                nir_eval_const_opcode(ops[k], gpu, &y, n, w, args, 0);
                for (unsigned j = 0; j < n; ++j) {
                    ++count;
                    if (((ref[j].u64 ^ gpu[j].u64) & mask) || x != y) {
                        fprintf(stderr, "NIR op %u width %u lane %u (%" PRIx64 ",%" PRIx64
                                ") expected %" PRIx64 "/%x got %" PRIx64 "/%x\n",
                                ops[k], w, j, a[j].u64, b[j].u64, ref[j].u64, x, gpu[j].u64, y);
                        return 1;
                    }
                }
            }
        }
    }
    printf("NIR integer constant folding passed %u comparisons\n", count);
    return 0;
}
