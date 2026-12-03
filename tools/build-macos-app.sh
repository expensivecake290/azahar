#!/usr/bin/env bash
#
# Build Azahar.app with the native Metal renderer on Apple Silicon.
#
# This follows .ci/macos.sh for the Qt frontend, plus two fixes that the Metal
# renderer branch needs:
#
#  * Bundling is done with the project-downloaded Qt (CMake's download_qt fetches
#    Qt 6.10.3 at configure time), not `ninja bundle`. The bundle target resolves
#    macdeployqt6 from PATH and picks up a mismatched Homebrew Qt, which fails to
#    resolve @rpath entries like QtPdf.framework.
#  * Precompiled headers are disabled when src/citra_qt/CMakeLists.txt predates
#    the ARC fix for util/metal_util.mm, because the shared Objective-C++
#    precompiled header is built without ARC.
#  * ENABLE_QT and USE_SYSTEM_QT are pinned, because a build directory reused
#    from another configuration keeps its cached values and would otherwise skip
#    the Qt frontend or pick up a system Qt.
#
# Metal builds require macOS 26.0 or later and an arm64 target.
#
# Usage:
#   tools/build-macos-app.sh
#   BUILD_DIR=build JOBS=8 tools/build-macos-app.sh
#
# Result: $BUILD_DIR/bundle/Azahar.app
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

build_dir=${BUILD_DIR:-build}
jobs=${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}
app="$build_dir/bin/Release/azahar.app"
bundle_app="$build_dir/bundle/Azahar.app"

die() {
    echo "error: $*" >&2
    exit 1
}

step() {
    echo
    echo "==> $*"
}

step "Checking prerequisites"
[[ $(uname -s) == Darwin ]] || die "this script builds the macOS app only"
[[ $(uname -m) == arm64 ]] || die "ENABLE_METAL requires arm64, this host is $(uname -m)"
for tool in cmake ninja codesign; do
    command -v "$tool" >/dev/null || die "'$tool' not found in PATH"
done

step "Configuring Release arm64 with ENABLE_METAL=ON"
configure_args=(
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_OSX_ARCHITECTURES=arm64
    -DENABLE_METAL=ON
    -DENABLE_QT=ON
    -DUSE_SYSTEM_QT=OFF
    -DENABLE_ROOM_STANDALONE=OFF
    -DENABLE_DISCORD_RPC=ON
    -DENABLE_FFMPEG=OFF
    -DENABLE_LTO=OFF
    -DENABLE_TESTS=OFF
)
if ! grep -q 'SKIP_PRECOMPILE_HEADERS' src/citra_qt/CMakeLists.txt; then
    echo "note: no ARC/PCH fix in src/citra_qt/CMakeLists.txt, disabling precompiled headers"
    configure_args+=(-DCITRA_USE_PRECOMPILED_HEADERS=OFF)
fi
cmake -S . -B "$build_dir" -G Ninja "${configure_args[@]}"
if ! grep -q '^ENABLE_QT:BOOL=ON' "$build_dir/CMakeCache.txt"; then
    die "the Qt frontend is not enabled in $build_dir, so no app bundle would be built"
fi

step "Building (uses $jobs jobs, expect this to take a while)"
cmake --build "$build_dir" --parallel "$jobs"
[[ -d "$app" ]] || die "build did not produce $app"

step "Bundling with the downloaded Qt"
qt_root=$(sed -n 's/^QT_HOST_PATH:[^=]*=//p' "$build_dir/CMakeCache.txt" | tail -n 1)
if [[ -z "$qt_root" ]]; then
    qt_root=$(sed -n 's/^QT_TARGET_PATH:[^=]*=//p' "$build_dir/CMakeCache.txt" | tail -n 1)
fi
[[ -n "$qt_root" ]] || die "QT_HOST_PATH is not set in $build_dir/CMakeCache.txt"

# Prefer the Qt that CMake downloaded over whatever is first in PATH.
macdeployqt=""
for candidate in "$qt_root/bin/macdeployqt6" "$(command -v macdeployqt6 || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
        macdeployqt=$candidate
        break
    fi
done
[[ -n "$macdeployqt" ]] || die "macdeployqt6 not found in the downloaded Qt at $qt_root"
echo "using $macdeployqt"

rm -rf "$build_dir/bundle"
mkdir -p "$build_dir/bundle"
cp -R "$app" "$build_dir/bundle/azahar.app"
# The bundle target also ships the scripting assets.
if [[ -d dist/scripting ]]; then
    cp -R dist/scripting "$build_dir/bundle/scripting"
fi
"$macdeployqt" "$build_dir/bundle/azahar.app" \
    -executable="$build_dir/bundle/azahar.app/Contents/MacOS/azahar" \
    -always-overwrite
# Bundling rewrites paths and breaks code signatures, so re-sign ad-hoc.
codesign --deep -fs - "$build_dir/bundle/azahar.app"
mv "$build_dir/bundle/azahar.app" "$bundle_app"

step "Verifying $bundle_app"
codesign --verify --deep --strict "$bundle_app"
"$bundle_app/Contents/MacOS/azahar" --version
du -sh "$bundle_app"

echo
echo "Built $repo_root/$bundle_app"
