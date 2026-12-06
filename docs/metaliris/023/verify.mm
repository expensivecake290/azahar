#include "video_core/renderer_metal/mtl_scheduler.h"
#include <algorithm>
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <memory>
#include <stdexcept>
#include <vector>

using namespace Metal;
using namespace std::chrono_literals;

namespace {

auto Deadline() { return std::chrono::steady_clock::now() + 10s; }

template <typename Exception, typename T> bool Throws(T &&callback) {
  try {
    callback();
    return false;
  } catch (const Exception &) {
    return true;
  }
}

void Copy(EncodingContext &ctx, id<MTL4ComputeCommandEncoder> encoder,
          id<MTLBuffer> source, id<MTLBuffer> output) {
  const std::array uses{
      ResourceUse{source, BufferAccess::Read, MTLStageBlit, {0, 64}},
      ResourceUse{output, BufferAccess::Write, MTLStageBlit, {0, 64}},
  };
  ctx.Synchronize(encoder, uses);
  [encoder copyFromBuffer:source
             sourceOffset:0
                 toBuffer:output
        destinationOffset:0
                     size:64];
}

void CheckScheduling(id<MTLDevice> native) {
  DeviceContext device(native);
  Scheduler scheduler(device, 1, 2);
  u32 dispatched = 0;
  std::vector<u32> order;
  scheduler.RegisterOnDispatch([&] { ++dispatched; });
  scheduler.RegisterOnSubmit([&] {
    scheduler.Record([&](EncodingContext &) { order.push_back(300); });
  });
  scheduler.DispatchWork();
  assert(dispatched == 0);
  for (u32 index = 0; index < 300; ++index) {
    scheduler.Record([value = std::make_unique<u32>(index),
                      &order](EncodingContext &) { order.push_back(*value); });
  }
  scheduler.WaitWorker();
  assert(dispatched == 3 && order.size() == 300);
  for (u32 index = 0; index < order.size(); ++index) {
    assert(order[index] == index);
  }

  scheduler.MarkStateNonDirty(StateFlags::Pipeline |
                              StateFlags::ArgumentTables);
  scheduler.MakeDirty(StateFlags::ArgumentTables);
  assert(!scheduler.IsStateDirty(StateFlags::Pipeline));
  assert(scheduler.IsStateDirty(StateFlags::ArgumentTables));
  const auto first = scheduler.CurrentTick();
  assert(scheduler.Wait(first + 1, Deadline()) ==
         CompletionStatus::UnknownTicket);
  assert(Throws<std::invalid_argument>(
      [&] { static_cast<void>(scheduler.Flush({.wait_for_tick = first})); }));
  assert(scheduler.Wait(first, Deadline()) == CompletionStatus::Complete);
  assert(scheduler.IsStateDirty(StateFlags::Pipeline));
  assert(scheduler.IsFree(first) && order.back() == 300 && dispatched == 4);
  assert(scheduler.Shutdown(Deadline()));
}

void CheckVisibility(id<MTLDevice> native, std::size_t command_capacity) {
  DeviceContext device(native);
  Scheduler scheduler(device, command_capacity, 2);
  MemoryAllocator memory(native, MemoryBudget(16 * 1024 * 1024));
  auto source = memory.AllocateBuffer(64, MemoryPool::Transient);
  auto intermediate = memory.AllocateBuffer(64, MemoryPool::Transient);
  auto result = memory.AllocateBuffer(64, MemoryPool::Readback);
  auto destination = memory.AllocateBuffer(64, MemoryPool::Readback);
  auto write = source.AcquireGPUAccess({0, 64}, BufferAccess::ReadWrite);
  auto intermediate_access =
      intermediate.AcquireGPUAccess({0, 64}, BufferAccess::ReadWrite);
  auto result_write = result.AcquireGPUAccess({0, 64}, BufferAccess::Write);

  scheduler.SetQueue(QueueType::Transfer);
  scheduler.Record(
      [write = std::move(write), middle = std::move(intermediate_access),
       output = std::move(result_write)](EncodingContext &ctx) mutable {
        assert(ctx.GetQueue() == QueueType::Transfer && ctx.CurrentTick() == 1);
        auto encoder = [ctx.GetCommandBuffer() computeCommandEncoder];
        const ResourceUse use{
            write.GetBuffer(), BufferAccess::Write, MTLStageBlit, {0, 64}};
        ctx.Synchronize(encoder, {&use, 1});
        [encoder fillBuffer:write.GetBuffer()
                      range:NSMakeRange(0, 64)
                      value:0xA9];
        Copy(ctx, encoder, write.GetBuffer(), middle.GetBuffer());
        ctx.EndPass(encoder);
        encoder = [ctx.GetCommandBuffer() computeCommandEncoder];
        Copy(ctx, encoder, middle.GetBuffer(), output.GetBuffer());
        ctx.EndPass(encoder);
        ctx.Retain(std::move(write));
        ctx.Retain(std::move(middle));
        ctx.Retain(std::move(output));
        ctx.Checkpoint("producer copy");
      });
  assert(scheduler.Flush() == 1);
  scheduler.SetQueue(QueueType::Graphics);
  auto read = result.AcquireGPUAccess({0, 64}, BufferAccess::Read);
  auto final_write = destination.AcquireGPUAccess({0, 64}, BufferAccess::Write);
  scheduler.Record([read = std::move(read), write = std::move(final_write)](
                       EncodingContext &ctx) mutable {
    assert(ctx.GetQueue() == QueueType::Graphics && ctx.CurrentTick() == 2);
    auto encoder = [ctx.GetCommandBuffer() computeCommandEncoder];
    Copy(ctx, encoder, read.GetBuffer(), write.GetBuffer());
    ctx.EndPass(encoder);
    ctx.Retain(std::move(read));
    ctx.Retain(std::move(write));
    ctx.Checkpoint("consumer copy");
  });

  assert(Throws<std::logic_error>(
      [&] { static_cast<void>(destination.MapRead({0, 64})); }));
  assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
  const auto bytes = destination.MapRead({0, 64});
  assert(std::ranges::all_of(
      bytes.Bytes(), [](std::byte byte) { return byte == std::byte{0xA9}; }));
  const auto report = scheduler.GetLastCompletion();
  assert(report && report->tick == 2 && report->queue == QueueType::Graphics &&
         !report->error);
  assert(report->checkpoint && report->checkpoint->label == "consumer copy");
  assert(report->checkpoint->gpu_timestamp &&
         *report->checkpoint->gpu_timestamp != 0);
  assert(scheduler.Shutdown(Deadline()));
}

void CheckFailures(id<MTLDevice> native) {
  DeviceContext device(native);
  {
    Scheduler scheduler(device, 1, 2);
    scheduler.Record([](EncodingContext &) {
      throw std::runtime_error("encoding fixture");
    });
    const auto tick = scheduler.Flush();
    assert(scheduler.Wait(tick, Deadline()) == CompletionStatus::Faulted);
    const auto report = scheduler.GetFault();
    assert(report && report->tick == tick &&
           report->stage == SubmissionStage::Encoding && report->error);
    assert([report->error.localizedDescription
        isEqualToString:@"encoding fixture"]);
    assert(scheduler.Shutdown(Deadline()) && scheduler.IsFree(tick));
  }
  {
    Scheduler scheduler(device);
    scheduler.Record([](EncodingContext &) {});
    scheduler.WaitWorker();
    assert(device.AdvanceGeneration());
    const auto tick = scheduler.Flush();
    assert(scheduler.Wait(tick, Deadline()) == CompletionStatus::Faulted);
    const auto report = scheduler.GetFault();
    assert(report && report->stage == SubmissionStage::DeviceGeneration);
    assert(scheduler.Shutdown(Deadline()));
  }
  {
    Scheduler scheduler(device, 1, 2);
    auto owner = std::make_shared<int>(4);
    auto weak = std::weak_ptr(owner);
    scheduler.Record([owner = std::move(owner)](EncodingContext &ctx) {
      ctx.Retain(owner);
    });
    const auto tick = scheduler.Flush();
    assert(scheduler.Shutdown(Deadline()));
    assert(scheduler.IsFree(tick) && weak.expired());
    assert(Throws<std::logic_error>(
        [&] { scheduler.Record([](EncodingContext &) {}); }));
  }
}

void CheckReadHistory(id<MTLDevice> native) {
  constexpr u32 range_size = 64;
  constexpr u32 range_count = 2048;
  DeviceContext device(native);
  Scheduler scheduler(device);
  MemoryAllocator memory(native, MemoryBudget(4 * 1024 * 1024));
  auto source = memory.AllocateBuffer(range_size * range_count, MemoryPool::Stream);
  auto result = memory.AllocateBuffer(range_size * 3, MemoryPool::Readback);
  {
    const auto map = source.MapWrite({0, source.Size()});
    std::ranges::fill(map.Bytes(), std::byte{0x52});
  }
  scheduler.Record([input = source.AcquireGPUAccess({0, source.Size()}, BufferAccess::ReadWrite),
                    output = result.AcquireGPUAccess({0, result.Size()}, BufferAccess::Write)](
                       EncodingContext& ctx) mutable {
    auto compute = ctx.RequireComputeEncoder();
    const auto src = input.GetBuffer();
    const auto dst = output.GetBuffer();
    const auto start = std::chrono::steady_clock::now();
    for (u32 i = 0; i < range_count; ++i) {
      const ResourceUse read{src, BufferAccess::Read, MTLStageBlit,
                             {range_size * i, range_size}};
      ctx.Synchronize(compute, {&read, 1});
    }
    const auto duration = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - start);
    std::printf("Read history %u independent ranges: %.3f ms\n", range_count,
                duration.count());

    const ResourceUse invalid{src, BufferAccess::Read, MTLStageBlit,
                              {src.length, 1}};
    assert(Throws<std::out_of_range>(
        [&] { ctx.Synchronize(compute, {&invalid, 1}); }));
    const auto invalid_typed =
        ResourceUse::ForBuffer(src, BufferAccess::Read, MTLStageBlit, invalid.range);
    assert(Throws<std::out_of_range>(
        [&] { ctx.Synchronize(compute, {&invalid_typed, 1}); }));

    constexpr auto format = MTLPixelFormatR32Uint;
    const auto device = src.device;
    const auto row_bytes = [device minimumTextureBufferAlignmentForPixelFormat:format];
    auto descriptor = [MTLTextureDescriptor
        textureBufferDescriptorWithPixelFormat:format
                                         width:1
                               resourceOptions:MTLResourceStorageModeShared |
                                               MTLResourceHazardTrackingModeUntracked
                                         usage:MTLTextureUsageShaderRead];
    const auto view = [src newTextureWithDescriptor:descriptor offset:0 bytesPerRow:row_bytes];
    assert(view && view.buffer == src);
    // An inferred texture-buffer alias describes the whole allocation. Supplying a
    // backing explicitly preserves the caller's byte range, even after an implicit bind.
    const ResourceUse implicit{view, BufferAccess::Read, MTLStageBlit, invalid.range};
    const auto typed_view = ResourceUse::ForTexture(view, BufferAccess::Read, MTLStageBlit);
    const ResourceUse explicit_range{view, BufferAccess::Read, MTLStageBlit, {0, 4}, src};
    const ResourceUse invalid_alias{view, BufferAccess::Read, MTLStageBlit, invalid.range, src};
    ctx.Synchronize(compute, {&implicit, 1});
    ctx.Synchronize(compute, {&typed_view, 1});
    ctx.Synchronize(compute, {&explicit_range, 1});
    assert(Throws<std::out_of_range>(
        [&] { ctx.Synchronize(compute, {&invalid_alias, 1}); }));
    ctx.Synchronize(compute, {&implicit, 1});
    std::puts("PASS repeated buffer bounds and explicit versus inferred texture-buffer aliases");

    const auto copy = [&](u32 from, u32 to) {
      const std::array uses{
          ResourceUse{src, BufferAccess::Read, MTLStageBlit, {from, range_size}},
          ResourceUse{dst, BufferAccess::Write, MTLStageBlit, {to, range_size}},
      };
      ctx.Synchronize(compute, uses);
      [compute copyFromBuffer:src sourceOffset:from
                     toBuffer:dst destinationOffset:to size:range_size];
    };
    copy(0, 0);
    ctx.EndComputePass();
    compute = ctx.RequireComputeEncoder();
    const ResourceUse overwrite{src, BufferAccess::Write, MTLStageBlit, {0, range_size}};
    ctx.Synchronize(compute, {&overwrite, 1});
    [compute fillBuffer:src range:NSMakeRange(0, range_size) value:0xA7];
    copy(0, range_size);
    copy(range_size * (range_count - 1), range_size * 2);
    ctx.Retain(std::move(input));
    ctx.Retain(std::move(output));
  });
  assert(scheduler.Finish({}, Deadline()) == CompletionStatus::Complete);
  const auto map = result.MapRead({0, result.Size()});
  constexpr std::array expected{std::byte{0x52}, std::byte{0xA7}, std::byte{0x52}};
  for (u32 i = 0; i < expected.size(); ++i) {
    assert(std::ranges::all_of(map.Bytes().subspan(i * range_size, range_size),
                               [&](std::byte value) { return value == expected[i]; }));
  }
  assert(scheduler.Shutdown(Deadline()));
}

} // Anonymous namespace

int main() {
  @autoreleasepool {
    id<MTLDevice> native = MTLCreateSystemDefaultDevice();
    if (!native || ![native supportsFamily:MTLGPUFamilyMetal4]) {
      std::puts("PENDING scheduler FIFO, allocator exhaustion, native "
                "feedback, stages, shared "
                "visibility, generation rejection, checkpoints, and shutdown "
                "on Metal 4 GPU");
      return 2;
    }
    CheckScheduling(native);
    CheckVisibility(native, 1);
    CheckVisibility(native, 2);
    CheckReadHistory(native);
    CheckFailures(native);
    std::puts("PASS scheduler FIFO, hazards, capacity-one retirement, "
              "visibility, checkpoints, "
              "failure and shutdown");
  }
}
