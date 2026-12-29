#include <gtest/gtest.h>
#include "util/format/u_format.h"

#include <array>
#include <cstdint>

TEST(GpuccMesaUnpack, BgraToRgba) {
    const auto *desc = util_format_unpack_description_neon(PIPE_FORMAT_B8G8R8A8_UNORM);
    ASSERT_NE(desc, nullptr);
    ASSERT_NE(desc->unpack_rgba_8unorm, nullptr);
    ASSERT_NE(desc->unpack_rgba, nullptr);
    EXPECT_EQ(util_format_unpack_description_neon(PIPE_FORMAT_NONE), nullptr);
    EXPECT_EQ(util_format_unpack_description_neon(static_cast<pipe_format>(PIPE_FORMAT_COUNT)), nullptr);

    std::array<uint8_t, 4 * 129 + 32> src{}, dst{}, expected{};
    for (unsigned i = 0; i < src.size(); ++i)
        src[i] = static_cast<uint8_t>(i * 79 + 19);
    for (unsigned width = 0; width <= 129; ++width) {
        for (unsigned offset = 0; offset < 16; ++offset) {
            const auto *in = src.data() + offset;
            const unsigned start = 16 - offset;
            dst.fill(0x5a);
            expected.fill(0x5a);
            for (unsigned i = 0; i < 4 * width; ++i)
                expected[start + i] = in[(i & 1) ? i : i ^ 2];
            desc->unpack_rgba_8unorm(dst.data() + start, in, width);
            ASSERT_EQ(dst, expected) << "width " << width << ", offset " << offset;
        }
    }
}
