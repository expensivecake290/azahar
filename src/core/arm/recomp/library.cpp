// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <algorithm>
#include <charconv>
#include <cstring>
#include <filesystem>
#include <iterator>
#include <limits>
#include <dlfcn.h>
#include "common/logging/log.h"
#include "core/arm/dynarmic/arm_tick_counts.h"
#include "core/arm/recomp/library.h"
#include "core/memory.h"

namespace Core::Recomp {
namespace {
using namespace Abi;

// Native execution is speculative until the entire block succeeds. Never let a store,
// special page access, interpreter request or SVC escape into the running system.
void Reject(Context* ctx) {
    *static_cast<bool*>(ctx->user) = true;
    ctx->exit = 3; // EXIT_UNWIND
}

template <typename T>
T ReadSpecial(Context* ctx, u32) {
    Reject(ctx);
    return 0;
}

template <typename T>
void RejectWrite(Context* ctx, u32, T) {
    Reject(ctx);
}

constexpr Host host{
    ReadSpecial<u8>,
    ReadSpecial<u16>,
    ReadSpecial<u32>,
    RejectWrite<u8>,
    RejectWrite<u16>,
    RejectWrite<u32>,
    RejectWrite<u32>,
    [](Context*, u32) -> Code { return nullptr; },
    [](Context* ctx, u32) { Reject(ctx); },
};

// Only accept a single contiguous piece on a regular page. Recheck the live bytes
// every time, including after a savestate load, a cheat or a process remap.
const u8* MatchPiece(const Piece& piece, std::span<u8* const> pages) {
    const u32 page = piece.start >> Memory::CITRA_PAGE_BITS;
    if (piece.end <= piece.start || ((piece.end - 1) >> Memory::CITRA_PAGE_BITS) != page ||
        !pages[page]) {
        return nullptr;
    }
    const u8* data = pages[page] + (piece.start & Memory::CITRA_PAGE_MASK);
    u64 hash = 14695981039346656037ULL;
    for (u32 i = 0; i < piece.end - piece.start; ++i) {
        hash = (hash ^ data[i]) * 1099511628211ULL;
    }
    return hash == piece.hash ? data : nullptr;
}

// A32 data processing with an immediate or immediate shift, and ordinary immediate
// offset loads. No PC writes, status-register accesses, exclusives or coprocessors.
bool IsLinear(u32 op) {
    if ((op >> 28) == 15 || ((op >> 12) & 15) == 15)
        return false;
    if ((op & 0x0F300000) == 0x05100000)
        return true;
    if ((op & 0x0C000000) != 0 || (op & 0x01900000) == 0x01000000)
        return false;
    return (op & 0x02000000) || !(op & 0x10);
}
} // namespace

std::unique_ptr<Library> Library::Open(const std::string& path) {
    const std::filesystem::path file(path);
    const auto name = file.stem().string();
    auto lib = std::unique_ptr<Library>(new Library);
    const auto parsed = std::from_chars(name.data(), name.data() + name.size(), lib->title, 16);
    if (!file.is_absolute() || file.extension() != ".dylib" || name.size() != 16 ||
        parsed.ec != std::errc{} || parsed.ptr != name.data() + name.size() || lib->title == 0) {
        LOG_WARNING(Core, "3dsrecomp needs an absolute path ending in <16-digit title ID>.dylib");
        return {};
    }
    lib->handle = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!lib->handle) {
        LOG_WARNING(Core, "3dsrecomp load failed: {}", dlerror());
        return {};
    }
    const auto symbol = [&](const char* key) { return dlsym(lib->handle, key); };
    const auto* abi = static_cast<const u32*>(symbol("recomp_abi"));
    const auto* generation = static_cast<const u32*>(symbol("recomp_generation"));
    const auto* count = static_cast<const u32*>(symbol("recomp_entry_count"));
    const auto* entries = static_cast<const Entry*>(symbol("recomp_entries"));
    const auto* origins = static_cast<const Origins*>(symbol("recomp_origins"));
    if (!abi || *abi != 8 || !generation || *generation != 6 || symbol("recomp_fastmem") ||
        !count || !*count || *count > 0x1000000 || !entries || !origins || !origins->owners ||
        !origins->count || !origins->pieces || !origins->piece_count ||
        origins->piece_count > 0x1000000 || !origins->functions || !origins->runs ||
        !origins->starts || !origins->stale) {
        LOG_WARNING(Core,
                    "Incompatible 3dsrecomp library, expected ABI 8 generation 6 with origins");
        return {};
    }
    if (!std::ranges::is_sorted(std::span(entries, *count), {}, &Entry::address) ||
        !std::ranges::is_sorted(std::span(origins->pieces, origins->piece_count), {},
                                &Piece::start)) {
        LOG_WARNING(Core, "3dsrecomp entry or origin table is out of order");
        return {};
    }
    if (auto* natives = static_cast<u8*>(symbol("recomp_natives"))) {
        *natives = 0;
    }
    lib->entries = {entries, *count};
    lib->origins = origins;
    lib->empty_pages = std::make_unique<u8*[]>(Memory::PAGE_TABLE_NUM_ENTRIES);
    LOG_INFO(Core, "3dsrecomp ready for {:016X} ({} entries)", lib->title, *count);
    return lib;
}

Library::~Library() {
    if (handle) {
        if (origins)
            LOG_INFO(Core, "3dsrecomp executed {} native blocks for {:016X}", blocks, title);
        dlclose(handle);
    }
}

u64 Library::TryRun(u64 program_id, u32 text_start, u32 text_size, std::span<u8* const> pages,
                    std::array<u32, 16>& regs, u32& cpsr, s64 available) {
    const u32 pc = regs[15];
    if (program_id != title || available <= 0 || pages.size() != Memory::PAGE_TABLE_NUM_ENTRIES ||
        (pc & 3) || (cpsr & 0x0700FE20) || (cpsr & 31) != 16 || pc < text_start ||
        pc - text_start >= text_size) {
        return 0;
    }

    const auto entry = std::ranges::lower_bound(entries, pc, {}, &Entry::address);
    if (entry == entries.end() || entry->address != pc || !entry->code)
        return 0;
    const u32 owner = origins->owners[entry - entries.begin()];
    if (owner >= origins->count || origins->stale[owner])
        return 0;
    const auto& origin = origins->functions[owner];
    if (!origin.count || origin.first >= 0x1000000 || origin.count > 4096)
        return 0;
    const auto pieces = std::span(origins->pieces, origins->piece_count);
    const auto piece = std::ranges::upper_bound(pieces, pc, {}, &Piece::start);
    if (piece == pieces.begin())
        return 0;
    const auto& current = *std::prev(piece);
    const auto index = std::prev(piece) - pieces.begin();
    if (pc >= current.end || current.start < text_start || current.end - text_start > text_size ||
        !std::ranges::any_of(
            std::span(origins->runs + origin.first, origin.count),
            [index](const Run& run) { return run.first <= index && index < run.end; }))
        return 0;
    const auto* bytes = MatchPiece(current, pages);
    if (!bytes)
        return 0;

    // The generator budgets instructions per block. Charge the scheduler Azahar's own
    // instruction costs, and never allow a second block to begin on the native stack.
    u32 next = pc;
    u32 branch = 0;
    bool can_fall_through = true;
    u64 ticks = 0;
    s32 length = 0;
    while (length < 64 && current.end - next >= 4) {
        u32 op;
        std::memcpy(&op, bytes + (next - current.start), sizeof(op));
        const bool jump = (op & 0x0E000000) == 0x0A000000 && (op >> 28) != 15;
        if (!jump && !IsLinear(op))
            return 0;
        ticks += TicksForInstruction(false, op);
        ++length;
        next += 4;
        if (jump) {
            can_fall_through = (op >> 28) != 14;
            branch = next + 4 + static_cast<u32>(static_cast<s32>(op << 8) >> 6);
            break;
        }
        if (entry + 1 != entries.end() && (entry + 1)->address <= next)
            break;
    }
    if (!length || !ticks || ticks > static_cast<u64>(available))
        return 0;

    Context ctx{};
    bool rejected = false;
    u32 vfp[64]{};
    u32 fpscr{};
    std::ranges::copy(regs, ctx.r);
    ctx.n = cpsr >> 31;
    ctx.z = (cpsr >> 30) & 1;
    ctx.c = (cpsr >> 29) & 1;
    ctx.v = (cpsr >> 28) & 1;
    ctx.q = (cpsr >> 27) & 1;
    ctx.ge = (cpsr >> 16) & 15;
    ctx.budget = length;
    ctx.read_pages = pages.data();
    ctx.write_pages = empty_pages.get();
    ctx.vfp = vfp;
    ctx.fpscr = &fpscr;
    ctx.host = &host;
    ctx.user = &rejected;
    ctx.stack_limit = reinterpret_cast<std::uintptr_t>(&ctx) - 65536;
    ctx.held_floor = std::numeric_limits<s32>::max();
    entry->code(&ctx);
    const bool valid_pc =
        (can_fall_through && ctx.r[15] == next) || (branch != 0 && ctx.r[15] == branch);
    if (rejected || ctx.budget != 0 || ctx.exit == 1 || ctx.exit > 3 || ctx.thumb ||
        ctx.exclusive || !valid_pc || (ctx.n | ctx.z | ctx.c | ctx.v) > 1 ||
        ctx.q != ((cpsr >> 27) & 1) || ctx.ge != ((cpsr >> 16) & 15)) {
        return 0;
    }
    std::ranges::copy(ctx.r, regs.begin());
    cpsr = (cpsr & 0x0FFFFFFF) | (u32{ctx.n} << 31) | (u32{ctx.z} << 30) | (u32{ctx.c} << 29) |
           (u32{ctx.v} << 28);
    if (++blocks == 1) {
        executed.store(true, std::memory_order_relaxed);
        LOG_INFO(Core, "3dsrecomp executed first native block at {:08X}", pc);
    }
    return ticks;
}
} // namespace Core::Recomp
