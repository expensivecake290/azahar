#import <Foundation/Foundation.h>
#include <array>
#include <atomic>
#include <cassert>
#include <cstdio>
#include <limits>
#include <stdexcept>
#include <thread>
#include <vector>
#include <sys/mman.h>
#include "common/memory_detect.h"
#include "video_core/renderer_metal/mtl_memory_util.h"

using namespace Metal;

namespace {

template <typename Exception, typename F>
void Reject(F f) {
    try {
        f();
        assert(false);
    } catch (const Exception&) {
    }
}

void CheckBudget() {
    MemoryBudget budget(100);
    MemoryBudget alias = budget;
    auto stream = budget.TryReserve(MemoryPool::Stream, 32, 48);
    auto texture = alias.TryReserve(MemoryPool::Texture, 40, 48);
    assert(stream && texture);
    assert(!alias.TryReserve(MemoryPool::Transient, 1, 5));
    auto usage = budget.GetUsage();
    assert(usage.physical_used == 96 && usage.physical_limit == 100);
    assert((usage.logical_used == std::array<u64, 4>{32, 40, 0, 0}));
    assert(!stream->AdjustPhysical(56) && budget.GetUsage().physical_used == 96);
    assert(stream->AdjustPhysical(52) && budget.GetUsage().physical_used == 100);
    assert(stream->AdjustPhysical(50) && budget.GetUsage().physical_used == 98);
    *stream = std::move(*texture);
    assert(budget.GetUsage().physical_used == 48);
    texture.reset();
    stream.reset();
    const auto initial = budget.GetUsage();
    assert(initial.physical_used == 0);
    auto imported = budget.TryReserve(MemoryPool::Readback, std::numeric_limits<u64>::max(), 0);
    assert(imported && budget.GetUsage().physical_used == 0);
    assert(!budget.TryReserve(MemoryPool::Readback, 1, 0));
    Reject<std::invalid_argument>([&] { (void)budget.TryReserve(MemoryPool::Count, 1, 0); });
    Reject<std::invalid_argument>([&] { (void)budget.TryReserve(MemoryPool::Stream, 0, 1); });
    imported.reset();

    MemoryBudget parallel(8);
    std::atomic<int> entered{0};
    std::atomic<int> successes{0};
    std::atomic<bool> release{false};
    std::array<std::jthread, 16> threads;
    for (auto& thread : threads) {
        thread = std::jthread([&] {
            auto reservation = parallel.TryReserve(MemoryPool::Stream, 1, 1);
            if (reservation) {
                successes.fetch_add(1);
            }
            entered.fetch_add(1);
            entered.notify_all();
            release.wait(false);
        });
    }
    for (int count = entered.load(); count != static_cast<int>(threads.size());
         count = entered.load()) {
        entered.wait(count);
    }
    assert(successes.load() == 8 && parallel.GetUsage().physical_used == 8);
    release.store(true);
    release.notify_all();
    for (auto& thread : threads) {
        thread.join();
    }
    assert(parallel.GetUsage().physical_used == 0);
}

void CheckHostRange() {
    const auto page = Common::GetPageSize();
    void* const addr = mmap(nullptr, 2 * page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    assert(addr != MAP_FAILED);
    auto* bytes = static_cast<std::byte*>(addr);
    assert(IsImportableHostRange({bytes, 2 * page}));
    assert(IsImportableHostRange({bytes + page, page}));
    assert(!IsImportableHostRange({bytes + 1, page}));
    assert(!IsImportableHostRange({bytes, page - 1}));
    assert(!IsImportableHostRange({}));
    assert(mprotect(bytes + page, page, PROT_READ) == 0);
    assert(IsImportableHostRange({bytes, page}));
    assert(!IsImportableHostRange({bytes, 2 * page}));
    assert(!IsImportableHostRange({bytes + page, page}));
    assert(munmap(addr, 2 * page) == 0);
}

void CheckRangeSlotReuse(const MemoryAllocator& allocator) {
    const auto buffer = allocator.AllocateBuffer(4096, MemoryPool::Stream);
    std::array<std::optional<MemoryAllocator::GPUBufferAccess>, 64> leases;
    for (std::size_t i = 0; i < leases.size(); ++i) {
        leases[i].emplace(buffer.AcquireGPUAccess({i * 32, 16}, BufferAccess::Read));
    }
    for (std::size_t i = 1; i < leases.size(); i += 2) {
        leases[i].reset();
    }
    for (std::size_t i = 1; i < leases.size(); i += 2) {
        const auto offset = i * 32;
        {
            const auto mapping = buffer.MapWrite({offset, 16});
            Reject<std::logic_error>(
                [&] { (void)buffer.AcquireGPUAccess({offset + 15, 2}, BufferAccess::Read); });
            Reject<std::logic_error>([&] { (void)buffer.MapRead({offset, 16}); });
            const auto adjacent = buffer.AcquireGPUAccess({offset + 16, 16}, BufferAccess::Write);
            assert(adjacent.GetBuffer());
        }
        leases[i].emplace(buffer.AcquireGPUAccess({offset, 16}, BufferAccess::Write));
    }
    for (std::size_t i = 0; i < leases.size(); i += 2) {
        const auto offset = i * 32;
        const auto mapping = buffer.MapRead({offset, 16});
        assert(mapping.Bytes().size() == 16);
        Reject<std::logic_error>([&] { (void)buffer.MapWrite({offset, 1}); });
        Reject<std::logic_error>([&] { (void)buffer.MapRead({offset + 32, 16}); });
    }
    auto retained = std::move(leases.back());
    leases.back().reset();
    Reject<std::logic_error>([&] { (void)buffer.MapRead({63 * 32, 16}); });
    retained.reset();
    assert(buffer.MapRead({63 * 32, 16}).Bytes().size() == 16);
    std::puts("PASS out-of-order range retirement, moved leases and recycled slot isolation");
}

void CheckTransientFit(id<MTLDevice> device) {
    constexpr std::size_t request = 16 * 1024;
    constexpr std::size_t capacity = 20 * 1024;
    constexpr auto pool = MemoryPool::Transient;
    MemoryBudget budget(1024 * 1024);
    MemoryAllocator allocator(device, budget);
    const auto used = [&] {
        return budget.GetUsage().logical_used[static_cast<size_t>(pool)];
    };
    id<MTLBuffer> original = nil;
    {
        const auto buffer = allocator.AllocateBuffer(capacity, pool);
        original = buffer.AcquireGPUAccess({0, capacity}, BufferAccess::Read).GetBuffer();
    }
    const auto physical = budget.GetUsage().physical_used;
    {
        const auto smaller = allocator.AllocateBuffer(request, pool);
        assert(smaller.Size() == request);
        assert(smaller.MapWrite({0, request}).Bytes().size() == request);
        Reject<std::out_of_range>([&] { (void)smaller.MapRead({request, 1}); });
        Reject<std::out_of_range>([&] {
            (void)smaller.AcquireGPUAccess({0, request + 1}, BufferAccess::Read);
        });
        assert(used() == capacity && budget.GetUsage().physical_used == physical);
        const auto active = smaller.AcquireGPUAccess({0, request}, BufferAccess::Read);
        assert(active.GetBuffer() == original);
        const auto other = allocator.AllocateBuffer(request, pool);
        assert(other.AcquireGPUAccess({0, request}, BufferAccess::Read).GetBuffer() != original);
    }
    {
        const auto exact = allocator.AllocateBuffer(request, pool);
        assert(exact.AcquireGPUAccess({0, request}, BufferAccess::Read).GetBuffer() != original);
        // The smaller lease must have returned to the original capacity bin.
        const auto full = allocator.AllocateBuffer(capacity, pool);
        assert(full.AcquireGPUAccess({0, capacity}, BufferAccess::Read).GetBuffer() == original);
    }
    {
        const auto tiny = allocator.AllocateBuffer(1024, pool);
        const auto scratch = allocator.AllocateBuffer(request, pool, MTLStorageModePrivate);
        assert(scratch.StorageMode() == MTLStorageModePrivate);
        assert(used() == capacity + 2 * request + tiny.Size());
    }
    original = nil;
    for (int i = 0; i < 59; ++i) {
        allocator.TickFrame();
    }
    assert(used() == capacity + 2 * request + 1024);
    allocator.TickFrame();
    assert(used() == 1024);
    for (int i = 0; i < 60; ++i) {
        allocator.TickFrame();
    }
    assert(used() == 0 && budget.GetUsage().physical_used == 0);
    std::puts("PASS transient backing reuse, lease bounds, storage separation and idle lifetimes");
}

void CheckIdleBuffers(id<MTLDevice> device) {
    const auto page = Common::GetPageSize();
    MemoryBudget budget(256 * page);
    MemoryAllocator allocator(device, budget);
    auto alias = allocator;
    const auto used = [&] {
        return budget.GetUsage().logical_used[static_cast<size_t>(MemoryPool::Transient)];
    };
    {
        const auto lease = allocator.AllocateBuffer(page, MemoryPool::Transient)
                               .AcquireGPUAccess({0, page}, BufferAccess::Read);
        std::vector<MemoryAllocator::Buffer> burst;
        for (int i = 0; i < 96; ++i) {
            burst.push_back(allocator.AllocateBuffer(page, MemoryPool::Transient));
        }
        burst.clear();
        assert(used() == 97 * page);
        for (int i = 0; i < 180; ++i) {
            // Reuse one entry in the same bin. Older entries must still expire.
            const auto hot = allocator.AllocateBuffer(page, MemoryPool::Transient);
            const auto before = used();
            alias.TickFrame();
            assert(before - used() <= 64 * page);
            assert(hot.AcquireGPUAccess({0, page}, BufferAccess::Write).GetBuffer() !=
                   lease.GetBuffer());
        }
        assert(used() == 2 * page && lease.GetBuffer());
    }
    for (int i = 0; i < 180; ++i) {
        allocator.TickFrame();
    }
    assert(used() == 0 && budget.GetUsage().physical_used == 0);
    std::puts("PASS bounded idle buffer retirement with a hot bin and an outstanding GPU lease");
}

void CheckDevice(id<MTLDevice> device) {
    const auto page = Common::GetPageSize();
    const auto cap = 32 * page;
    MemoryBudget budget(cap);
    auto pressure_charge = budget.TryReserve(MemoryPool::Transient, 1, cap);
    assert(pressure_charge);
    int recoveries = 0;
    MemoryAllocator allocator(device, budget, [&] {
        ++recoveries;
        pressure_charge.reset();
    });
    {
        auto buffer = allocator.AllocateBuffer(page, MemoryPool::Stream);
        assert(recoveries == 1 && buffer.Size() == page);
        auto mapped = buffer.MapWrite({0, 16});
        mapped.Bytes().front() = std::byte{0x68};
        Reject<std::logic_error>([&] { (void)buffer.AcquireGPUAccess({0, 1}, BufferAccess::Read); });
        Reject<std::logic_error>([&] { (void)buffer.MapRead({15, 2}); });
        auto moved = std::move(mapped);
        assert(mapped.Bytes().empty() && moved.Bytes().front() == std::byte{0x68});
        const auto independent = buffer.AcquireGPUAccess({16, 16}, BufferAccess::ReadWrite);
        assert(independent.GetBuffer().allocatedSize == budget.GetUsage().physical_used);
        Reject<std::out_of_range>([&] { (void)buffer.MapWrite({page, 1}); });
    }
    assert(budget.GetUsage().physical_used == 0);
    CheckRangeSlotReuse(allocator);
    {
        const auto buffer = allocator.AllocateBuffer(page, MemoryPool::Transient,
                                                     MTLStorageModePrivate);
        Reject<std::logic_error>([&] { (void)buffer.MapRead({0, page}); });
        Reject<std::logic_error>([&] { (void)buffer.MapWrite({0, page}); });
    }
    const auto cached_bytes = budget.GetUsage().physical_used;
    assert(cached_bytes > 0);
    std::weak_ptr<void> imported_memory;
    @autoreleasepool {
        void* data = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        assert(data != MAP_FAILED);
        auto owner = std::shared_ptr<void>(data, [page](void* ptr) { munmap(ptr, page); });
        imported_memory = owner;
        auto* bytes = static_cast<std::byte*>(data);
        Reject<std::invalid_argument>([&] {
            (void)allocator.ImportSharedBuffer({bytes + 1, page - 1}, owner, MemoryPool::Readback);
        });
        const auto gpu = [&] {
            auto buffer = allocator.ImportSharedBuffer({bytes, page}, std::move(owner),
                                                        MemoryPool::Readback);
            return buffer.AcquireGPUAccess({0, page}, BufferAccess::Write);
        }();
        assert(!imported_memory.expired());
        assert(gpu.GetBuffer().contents == data);
        assert(budget.GetUsage().physical_used == cached_bytes &&
               budget.GetUsage().logical_used[2] == page);
    }
    assert(imported_memory.expired() && budget.GetUsage().logical_used[2] == 0);

    {
        id<MTLBuffer> first = nil;
        id<MTLBuffer> second = nil;
        {
            const auto active = [&] {
                const auto upload = allocator.AllocateBuffer(page, MemoryPool::Transient);
                return upload.AcquireGPUAccess({0, page}, BufferAccess::Read);
            }();
            first = active.GetBuffer();
            const auto concurrent = allocator.AllocateBuffer(page, MemoryPool::Transient);
            const auto other = concurrent.AcquireGPUAccess({0, page}, BufferAccess::Read);
            second = other.GetBuffer();
            assert(first != second);
        }
        const auto reused = allocator.AllocateBuffer(page, MemoryPool::Transient);
        const auto active = reused.AcquireGPUAccess({0, page}, BufferAccess::Read);
        assert(active.GetBuffer() == first || active.GetBuffer() == second);
        Reject<std::logic_error>([&] { (void)reused.MapWrite({0, 1}); });

        const auto scratch =
            allocator.AllocateBuffer(page, MemoryPool::Transient, MTLStorageModePrivate);
        const auto scratch_use = scratch.AcquireGPUAccess({0, page}, BufferAccess::Write);
        assert(scratch_use.GetBuffer().storageMode == MTLStorageModePrivate);
        assert(scratch_use.GetBuffer() != first && scratch_use.GetBuffer() != second);
    }

    MemoryBudget tight_budget(cached_bytes);
    {
        MemoryAllocator tight(device, tight_budget);
        {
            auto cached =
                tight.AllocateBuffer(page, MemoryPool::Transient, MTLStorageModePrivate);
            auto active = cached.AcquireGPUAccess({0, page}, BufferAccess::Read);
            Reject<std::bad_alloc>([&] {
                (void)tight.AllocateBuffer(page, MemoryPool::Readback);
            });
            assert(active.GetBuffer() && tight_budget.GetUsage().physical_used == cached_bytes);
        }
        assert(tight_budget.GetUsage().physical_used == cached_bytes);
        const auto readback = tight.AllocateBuffer(page, MemoryPool::Readback);
        assert(readback.Size() == page &&
               tight_budget.GetUsage().logical_used[static_cast<size_t>(MemoryPool::Transient)] == 0);
    }
    assert(tight_budget.GetUsage().physical_used == 0);
}

} // namespace

int main() {
    @autoreleasepool {
        CheckBudget();
        CheckHostRange();
        Reject<MetalError>([] { MemoryAllocator allocator(nil, MemoryBudget{8}); });
        std::puts("PASS unified budget concurrency, overflow, rollback and owned VM range validation");
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            std::puts("PENDING real buffer allocation, scoped GPU/CPU overlap and zero-copy lifetime");
            return 2;
        }
        CheckTransientFit(device);
        CheckIdleBuffers(device);
        CheckDevice(device);
        std::puts("PASS real buffer allocation, scoped GPU/CPU overlap and zero-copy lifetime");
    }
}
