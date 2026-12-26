// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#pragma once

#include <array>
#include <atomic>
#include <memory>
#include <span>
#include <string>
#include "core/arm/recomp/abi.h"

namespace Core {
class System;
}

namespace Core::Recomp {

class Library {
public:
    // Only load trusted, locally built libraries. dlopen runs native initializers.
    static std::unique_ptr<Library> Open(const std::string& path);
    ~Library();
    Library(const Library&) = delete;
    Library& operator=(const Library&) = delete;

    bool HasExecuted() const {
        return executed.load(std::memory_order_relaxed);
    }

    // Zero ticks means the caller must run the original, untouched state with Dynarmic.
    u64 TryRun(u64 program_id, u32 text_start, u32 text_size, std::span<u8* const> pages,
               std::array<u32, 16>& regs, u32& cpsr, s64 available);

private:
    Library() = default;
    void* handle{};
    u64 title{};
    std::span<const Abi::Entry> entries;
    const Abi::Origins* origins{};
    std::unique_ptr<u8*[]> empty_pages;
    std::atomic_bool executed{};
    u64 blocks{};
};

// Called only on the emulation thread at a CPU slice boundary.
void Attach(System& system, const std::shared_ptr<Library>& library);

} // namespace Core::Recomp
