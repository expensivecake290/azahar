// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <array>
#include <vector>
#include <catch2/catch_test_macros.hpp>
#include "core/arm/dynarmic/arm_tick_counts.h"
#include "core/arm/recomp/library.h"
#include "core/memory.h"

TEST_CASE("3dsrecomp executes checked A32 blocks or leaves Dynarmic state intact",
          "[core][recomp]") {
    using Core::Recomp::Library;
    CHECK_FALSE(Library::Open("0004000000000123.dylib"));
    CHECK_FALSE(Library::Open("/dev/null"));
    auto lib = Library::Open(RECOMP_TEST_LIBRARY);
    REQUIRE(lib);
    CHECK_FALSE(lib->HasExecuted());

    constexpr u64 title = 0x0004000000000123ULL;
    // ADDS r0,r0,#1 / B 0x1010 / STR r0,[r1] / LDR r0,[r1] / MOV r0,#1
    std::array<u32, 5> text{0xe2900001, 0xea000001, 0xe5810000, 0xe5910000, 0xe3a00001};
    std::vector<u8*> pages(Memory::PAGE_TABLE_NUM_ENTRIES);
    pages[1] = reinterpret_cast<u8*>(text.data());
    std::array<u32, 16> regs{};
    regs[0] = ~0U;
    regs[15] = 0x1000;
    u32 cpsr = 0x88050010;
    auto run = [&](u64 id, s64 budget) {
        return lib->TryRun(id, 0x1000, sizeof(text), pages, regs, cpsr, budget);
    };

    SECTION("registers, flags, branch destination and ticks") {
        REQUIRE(run(title, 100) == Core::TicksForInstruction(false, text[0]) +
                                       Core::TicksForInstruction(false, text[1]));
        CHECK(lib->HasExecuted());
        CHECK(regs[0] == 0);
        CHECK(regs[15] == 0x1010);
        CHECK(cpsr == 0x68050010);
    }
    SECTION("direct load from ordinary RAM") {
        std::array<u8, 4096> page{42};
        pages[2] = page.data();
        regs[15] = 0x100c;
        regs[1] = 0x2000;
        REQUIRE(run(title, 100) > 0);
        CHECK(regs[0] == 42);
        CHECK(regs[15] == 0x1010);
    }
    SECTION("fallback") {
        u64 id = title;
        s64 budget = 100;
        SECTION("wrong title") {
            ++id;
        }
        SECTION("insufficient ticks") {
            budget = 1;
        }
        SECTION("patched branch") {
            text[1] ^= 1;
        }
        SECTION("non-direct code page") {
            pages[1] = nullptr;
        }
        SECTION("unknown entry") {
            regs[15] = 0x1004;
        }
        SECTION("store") {
            regs[15] = 0x1008;
        }
        SECTION("non-direct data page") {
            regs[15] = 0x100c;
        }
        SECTION("unexpected native write") {
            regs[15] = 0x1010;
        }
        SECTION("Thumb") {
            cpsr |= 32;
        }
        CHECK(regs[0] == ~0U);
        const auto before = regs;
        const auto flags = cpsr;
        CHECK(run(id, budget) == 0);
        CHECK(text[0] == 0xe2900001);
        CHECK_FALSE(lib->HasExecuted());
        CHECK(regs == before);
        CHECK(cpsr == flags);
    }
}
