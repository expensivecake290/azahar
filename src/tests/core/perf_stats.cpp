// Copyright 2026 Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <memory>
#include <catch2/catch_test_macros.hpp>
#include "common/scope_exit.h"
#include "common/settings.h"
#include "core/perf_stats.h"

TEST_CASE("PerfStats can stop during frame-time warmup", "[core]") {
    const bool old_record_frame_times = Settings::values.record_frame_times;
    Settings::values.record_frame_times = true;
    SCOPE_EXIT({ Settings::values.record_frame_times = old_record_frame_times; });

    for (int frames : {0, 4}) {
        auto stats = std::make_unique<Core::PerfStats>(1);
        for (int frame = 0; frame < frames; ++frame) {
            stats->BeginSystemFrame();
            stats->EndSystemFrame();
        }
        CHECK(stats->GetMeanFrametime() == 0.0);
    }
}
