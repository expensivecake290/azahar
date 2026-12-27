#!/usr/bin/env bash
# Local Apple Silicon build of Azahar with the native Metal 4 renderer.
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: ./tools/build-metal.sh [--test] [--run] [--configure] [--bundle]

  --test       Build and run the CTest suite before launching.
  --run        Open the newly built Azahar app.
  --configure  Refresh CMake settings even for an existing build.
  --bundle     Bundle Qt and Homebrew-linked runtime libraries for distribution.
  -h, --help   Show this help.

JOBS defaults to 5. BUILD_DIR defaults to build/metaliris-native.
Relative build paths are resolved from the repository root.
HELP
}

die() {
    printf 'Build error: %s\n' "$*" >&2
    exit 1
}

test_build=false
launch=false
configure=false
bundle=false
for arg in "$@"; do
    case "$arg" in
        --test) test_build=true ;;
        --run) launch=true ;;
        --configure) configure=true ;;
        --bundle) bundle=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "Unknown option $arg" ;;
    esac
done

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$(pwd -P)
build_dir=${BUILD_DIR:-build/metaliris-native}
[[ "$build_dir" == /* ]] || build_dir="$root/$build_dir"
jobs=${JOBS:-5}
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "JOBS must be a positive integer."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die "Run on an Apple Silicon Mac."
for tool in cmake ninja xcrun; do
    command -v "$tool" >/dev/null || die "Missing $tool. Install Xcode, CMake and Ninja."
done
cache="$build_dir/CMakeCache.txt"
app="$build_dir/bin/Release/azahar.app"
if [[ -f "$cache" ]]; then
    grep -Fxq "CMAKE_HOME_DIRECTORY:INTERNAL=$root" "$cache" &&
        grep -Fxq 'CMAKE_GENERATOR:INTERNAL=Ninja' "$cache" ||
        die "This directory belongs to another checkout or generator. Choose another BUILD_DIR."
fi

# Some local development builds have a source-and-payload manifest from a prior
# Metal 4 build. Check it even when Ninja considers the libraries up to date.
metal_xcrun=$(command -v xcrun)
if ! "$metal_xcrun" --sdk macosx metal --version >/dev/null 2>&1; then
    metal_xcrun="$root/build/metaliris-benches/reuse-metal-payloads"
    hint="Install the Metal compiler with xcodebuild -downloadComponent MetalToolchain"
    [[ -x "$metal_xcrun" && -f "$metal_xcrun.json" ]] || die "$hint"
    echo "Offline Metal compiler unavailable. Verifying cached Metal 4 shaders."
    python3 - "$metal_xcrun.json" "$build_dir" <<'PY' || die "$hint"
import hashlib
import json
from pathlib import Path
import sys

manifest = json.loads(Path(sys.argv[1]).read_text())
for src in Path("src/video_core/host_shaders/metal").glob("*.metal"):
    expected = manifest.get(src.name, {})
    if hashlib.sha256(src.read_bytes()).hexdigest() != expected.get("source"):
        sys.exit(f"Changed or unrecognized shader: {src}")
    for tree in (Path("build"), Path(sys.argv[2])):
        lib = tree / "src/video_core/host_shaders/metal" / src.with_suffix(".metallib").name
        if tree != Path("build") and not lib.exists():
            continue  # The configured helper will populate missing build outputs.
        if not lib.is_file() or hashlib.sha256(lib.read_bytes()).hexdigest() != expected.get("payload"):
            sys.exit(f"Missing or mismatched Metal library: {lib}")
PY
fi

# Keep Rust and the generator out of the app's launch path. Rebuild only when
# the helper changes, and keep a working emulator if Cargo is offline.
recomp_src="$root/tools/azahar-recomp"
recomp_root="$build_dir/3dsrecomp/730fbac3b104a904d1a3d2faab8b3c903fad7a09"
recomp_tool="$recomp_root/bin/azahar-recomp"
if [[ ! -x "$recomp_tool" || "$recomp_src/src/main.rs" -nt "$recomp_tool" ||
      "$recomp_src/Cargo.toml" -nt "$recomp_tool" ]]; then
    if command -v cargo >/dev/null && cargo install --path "$recomp_src" \
        --root "$recomp_root" --target-dir "$recomp_root/target" --force; then
        configure=true
    else
        echo "Could not build azahar-recomp. Azahar can still use Dynarmic." >&2
    fi
fi

settings=(
    CMAKE_BUILD_TYPE=Release CMAKE_OSX_ARCHITECTURES=arm64 CMAKE_OSX_DEPLOYMENT_TARGET=26.0
    ENABLE_METAL=ON ENABLE_VULKAN=OFF ENABLE_OPENGL=OFF ENABLE_QT=ON USE_SYSTEM_QT=ON
    ENABLE_QT_TRANSLATION=OFF ENABLE_SDL2=OFF ENABLE_FFMPEG=OFF ENABLE_DISCORD_RPC=OFF
    ENABLE_ROOM_STANDALONE=OFF ENABLE_LTO=OFF ENABLE_TESTS=ON
    "METAL_XCRUN=$metal_xcrun"
)
args=()
for setting in "${settings[@]}"; do
    args+=("-D$setting")
    if [[ ! -f "$cache" ]] ||
        [[ $(sed -n "s/^${setting%%=*}:[^=]*=//p" "$cache") != "${setting#*=}" ]]; then
        configure=true
    fi
done
if [[ "$configure" == true || ! -f "$build_dir/build.ninja" ]]; then
    if command -v brew >/dev/null; then
        args+=("-DCMAKE_PREFIX_PATH=${CMAKE_PREFIX_PATH:-$(brew --prefix)}")
    fi
    echo "Configuring Azahar for Metal 4 with system Qt 6..."
    cmake -S "$root" -B "$build_dir" -G Ninja "${args[@]}"
fi

targets=(azahar)
if [[ "$test_build" == true ]]; then
    targets+=(tests)
fi
echo "Building Release arm64 with $jobs jobs..."
cmake --build "$build_dir" --parallel "$jobs" --target "${targets[@]}"
[[ -x "$app/Contents/MacOS/azahar" ]] || die "Missing executable in $app"
if [[ "$test_build" == true ]]; then
    ctest --test-dir "$build_dir" --output-on-failure
fi
printf '\nBuilt %s\n' "$app"
if [[ "$bundle" == true ]]; then
    echo "Bundling Qt frameworks and runtime dependencies..."
    deploy_tool="$(command -v macdeployqt || true)"
    if [[ -z "$deploy_tool" ]] && command -v brew >/dev/null; then
        qt_prefix="$(brew --prefix qt 2>/dev/null || true)"
        if [[ -n "$qt_prefix" && -x "$qt_prefix/bin/macdeployqt" ]]; then
            deploy_tool="$qt_prefix/bin/macdeployqt"
        fi
    fi
    [[ -n "$deploy_tool" ]] || die "macdeployqt not found. Install Qt on the build Mac."
    "$deploy_tool" "$app" -always-overwrite || die "macdeployqt failed"

    # macdeployqt handles Qt, but not necessarily every non-Qt Homebrew dylib.
    # Fail closed rather than shipping an app that launches only on the build Mac.
    python3 - "$app" <<'PYBUNDLE'
import pathlib
import subprocess
import sys

app = pathlib.Path(sys.argv[1]).resolve()
roots = [app / "Contents" / "MacOS", app / "Contents" / "Frameworks", app / "Contents" / "PlugIns"]
files = [p for root in roots if root.exists() for p in root.rglob("*") if p.is_file()]
errors = []
for path in files:
    result = subprocess.run(["otool", "-L", str(path)], capture_output=True, text=True)
    if result.returncode:
        continue  # Non-Mach-O resource.
    for line in result.stdout.splitlines()[1:]:
        dep = line.strip().split(" (compatibility version", 1)[0]
        if dep.startswith(("/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/opt/")):
            errors.append(f"{path.relative_to(app)} -> {dep}")
if errors:
    print("Unbundled Homebrew libraries found:", file=sys.stderr)
    print("\n".join(errors), file=sys.stderr)
    sys.exit(1)
print("No direct Homebrew-linked dependencies detected in bundled Mach-O files.")
PYBUNDLE
    echo "Bundle prepared: $app"
    echo "Test on a clean Mac and sign/notarize before public distribution."
fi

if [[ "$launch" == true ]]; then
    open "$app"
fi
