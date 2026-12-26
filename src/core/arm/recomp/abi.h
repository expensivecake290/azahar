// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#pragma once

#include <cstddef>
#include <cstdint>
#include "common/common_types.h"

// C ABI of fearkov/3dsrecomp at 730fbac3b104a904d1a3d2faab8b3c903fad7a09.
// Keep these layouts in sync with abi/recomp.h, including the disabled fast SVC fields.
namespace Core::Recomp::Abi {

struct Context;
using Code = u32 (*)(Context*);

struct Host {
    u8 (*read8)(Context*, u32);
    u16 (*read16)(Context*, u32);
    u32 (*read32)(Context*, u32);
    void (*write8)(Context*, u32, u8);
    void (*write16)(Context*, u32, u16);
    void (*write32)(Context*, u32, u32);
    void (*interpret)(Context*, u32, u32);
    Code (*lookup)(Context*, u32);
    void (*svc)(Context*, u32);
};

struct Context {
    u32 r[16];
    u8 n, z, c, v, q, thumb, ge, exclusive;
    s32 budget;
    u32 exit, svc, depth, exclusive_address, tls;
    u8* const* read_pages;
    u8* const* write_pages;
    u32* vfp;
    u32* fpscr;
    const Host* host;
    void* user;
    std::uintptr_t stack_limit;
    u64 tick_end, tick_last;
    s32 tick_floor, tick_cost;
    u32 tick_at, ticks;
    u32 wait_at, release_at, held, holding;
    s32 held_floor;
    u32 done, trail[64];
};

struct Entry {
    u32 address;
    Code code;
};

struct Piece {
    u32 start, end;
    u64 hash;
};

struct Origin {
    u32 first, count, start;
};

struct Run {
    u32 first, end;
};

struct Origins {
    u32 count, piece_count;
    const Piece* pieces;
    const Origin* functions;
    const Run* runs;
    const u32* owners;
    u8* stale;
    u32* starts;
};

static_assert(sizeof(Context) == 464 && offsetof(Context, host) == 128);
static_assert(sizeof(Entry) == 16 && sizeof(Origins) == 56);

} // namespace Core::Recomp::Abi
