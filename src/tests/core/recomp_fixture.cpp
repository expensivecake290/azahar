// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

// A tiny, game-independent ABI 8 library. The host must discard the result
// when a native callback attempts a write or a special-page read.
#include <cstring>
#include "core/arm/recomp/abi.h"

using namespace Core::Recomp::Abi;

namespace {
u32 AddAndBranch(Context* ctx) {
    ctx->budget -= 2;
    const u32 result = ++ctx->r[0];
    ctx->n = result >> 31;
    ctx->z = ctx->c = result == 0;
    ctx->v = result == 0x80000000;
    ctx->r[15] = 0x1010;
    ctx->exit = 2;
    return ~0U;
}

u32 Load(Context* ctx) {
    const u32 addr = ctx->r[1];
    const auto* page = ctx->read_pages[addr >> 12];
    if (page && (addr & 4095) <= 4092) {
        std::memcpy(&ctx->r[0], page + (addr & 4095), sizeof(u32));
    } else {
        ctx->r[0] = ctx->host->read32(ctx, addr);
    }
    ctx->r[15] += 4;
    --ctx->budget;
    return ~0U;
}

u32 UnexpectedWrite(Context* ctx) {
    ctx->host->write32(ctx, 0x1000, 0);
    ctx->r[0] = 99;
    ctx->r[15] += 4;
    --ctx->budget;
    return ~0U;
}

constexpr Piece pieces[] = {{0x1000, 0x1008, 0xffc3b74f566f5c19ULL},
                            {0x1008, 0x100c, 0x4b6eed7f9c5960d3ULL},
                            {0x100c, 0x1010, 0x4ba50d7f9c8726a3ULL},
                            {0x1010, 0x1014, 0xabe3ad774681b07dULL}};
constexpr Origin functions[] = {{0, 1, 0x1000}};
constexpr Run runs[] = {{0, 4}};
constexpr u32 owners[] = {0, 0, 0, 0};
u8 stale[1]{};
u32 starts[] = {0x1000};
} // namespace

extern "C" {
extern const u32 recomp_abi = 8;
extern const u32 recomp_generation = 6;
extern const u32 recomp_entry_count = 4;
extern const Entry recomp_entries[] = {
    {0x1000, AddAndBranch}, {0x1008, UnexpectedWrite}, {0x100c, Load}, {0x1010, UnexpectedWrite}};
extern const Origins recomp_origins[] = {{1, 4, pieces, functions, runs, owners, stale, starts}};
}
