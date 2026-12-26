# Game Grid and experimental 3dsrecomp on Apple Silicon

The grid is optional. Automatic recompilation is enabled by default in the Apple Silicon
Qt build. Both work independently of the renderer.

## Game Grid

Choose **View → Game Grid** in the Qt frontend. The grid adapts the single-screen library shown by
[Zakuroishi](https://github.com/Sekyleky/Zakuroishi) to Azahar's desktop frontend. It uses the
game icons from your library. The current Android interface is closed source.

Use the filter bar to search, the arrow keys to select a game, and Return to launch. Right-click
a game for Azahar's usual menu. A gold dot marks a favorite. **Compact** fits more games in a row.
Choose **View → Game Grid** again to return to the folder tree and its sorting controls.

## Automatic CPU recompilation

Open the built Azahar app and launch a game normally. Use **Emulation → Automatic CPU
Recompilation** to change the setting for the next launch. The Qt status bar reports progress.

| Status | Meaning |
| --- | --- |
| Preparing AOT | The game is running on Dynarmic while Azahar checks the cache or compiles code. |
| AOT ready | Azahar loaded the library and is waiting for a compatible instruction block. |
| AOT active | At least one native block has actually executed in this session. |
| Dynarmic | Preparation failed or the image format is unsupported. The game can keep running. |

No message appears for ineligible launches. Keep CPU JIT enabled, the CPU clock at 100% and
the GDB server off. This version supports ordinary application titles with plain, decrypted
NCSD or NCCH images, including .cci, .3ds, .cxi and compatible installed .app files.
Compressed images, bundled images, remote streaming and system titles do not use the compiler.

Azahar runs the bundled helper and Apple Clang in the background. It keys the local cache by
the helper and game file digests, checks the saved library checksum and checks live guest code
before executing each block. Closing a game cancels unfinished work. A later launch retries.
Keep the cache private. Like the emulator, a native library runs with your account's permissions.
Never import downloaded libraries or use an Android .so file.

The helper uses the [3dsrecomp](https://github.com/fearkov/3dsrecomp/tree/730fbac3b104a904d1a3d2faab8b3c903fad7a09)
decoder and C generator for eligible A32 function entries and post-SVC resume points. The
experimental bridge handles a subset of integer operations, ordinary loads and direct branches
on core 0. It requires ABI 8 and generation 6. Dynarmic handles stores, Thumb, floating point,
system calls, dynamic modules, unsupported blocks, single stepping and the other CPU cores.
The log records the first executed native block and the total on shutdown. Coverage varies by game.

## Build the app

On Apple Silicon, install Xcode command line tools and Rust 1.88 or newer with Cargo. The
first helper build needs network access to fetch the pinned dependency. From the repository
root run the following command.

```sh
./tools/metal.sh --test --run
```

The build script installs the helper in the local build tree and CMake copies it into the
app's Contents/Helpers directory. Rust and Cargo are only needed at build time. If the helper
is missing, the app uses Dynarmic. The separate tools/3dsrecomp.sh launcher remains available
for manual experiments. An explicit AZAHAR_3DSRECOMP path overrides automatic preparation.

To compare results, switch automatic recompilation off and relaunch the same scene with the
same graphics settings. Compare both displays, audio, input and frame pacing. The number of
native blocks executed alone does not measure speed.
