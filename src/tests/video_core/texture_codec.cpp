// Copyright 2026 Citra Emulator Project / Azahar Emulator Project
// Licensed under GPLv2 or any later version
// Refer to the misc/licenses/gplv2.txt file included.

#include <array>
#include <catch2/catch_test_macros.hpp>
#include "video_core/rasterizer_cache/texture_codec.h"

TEST_CASE("ETC1 differential subblock clamps the 5-bit base plus delta", "[video_core]") {
    // Differential ETC1 block with a deliberately out-of-range R1 + dR and G1 + dG:
    //   R1 = 0,  dR = -3  -> 0   (wraps to 255 without the required clamp)
    //   G1 = 31, dG = +3  -> 31  (wraps to 34 and truncates without the required clamp)
    //   B1 = 16, dB = 0   -> 16
    // All pixel indices are zero, so every pixel selects modifier +2 from table 0.
    constexpr u64 block = (u64{1} << 33) | (u64{5} << 56) | (u64{31} << 51) | (u64{3} << 48) |
                          (u64{16} << 43);

    alignas(16) std::array<u8, 4 * 4 * 4> pixels{};
    VideoCore::TextureCodec::DecodeETC1Block<false>(block, 0, pixels.data(), 4 * 4);

    // R = 0 + 2, G = 255 saturated, B = Convert5To8(16) + 2, A = opaque.
    CHECK(pixels[0] == 2);
    CHECK(pixels[1] == 255);
    CHECK(pixels[2] == 134);
    CHECK(pixels[3] == 255);
}

TEST_CASE("ETC1 differential subblock keeps in-range base values", "[video_core]") {
    // Differential block with R1 = 16, dR = 0, G1 = 16, dG = 0, B1 = 16, dB = 0 and
    // modifier +2 for every pixel. This must remain unaffected by the clamp.
    constexpr u64 block = (u64{1} << 33) | (u64{16} << 59) | (u64{16} << 51) | (u64{16} << 43);

    alignas(16) std::array<u8, 4 * 4 * 4> pixels{};
    VideoCore::TextureCodec::DecodeETC1Block<false>(block, 0, pixels.data(), 4 * 4);

    CHECK(pixels[0] == 134);
    CHECK(pixels[1] == 134);
    CHECK(pixels[2] == 134);
    CHECK(pixels[3] == 255);
}
