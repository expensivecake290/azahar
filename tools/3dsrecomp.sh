#!/usr/bin/env bash
# Build an ABI 8 library locally and opt in for this launch only.
set -euo pipefail
umask 077

fail() {
    printf '3dsrecomp: %s\n' "$*" >&2
    exit 1
}

if [[ $# != 1 || ${1:-} == --help || ${1:-} == -h ]]; then
    echo 'Usage: tools/3dsrecomp.sh "/path/to/decrypted-game.cci"'
    echo 'Requires Apple Silicon, Rust 1.88 or later with Cargo, Xcode tools and a built Azahar app.'
    [[ $# == 1 ]] || exit 2
    exit 0
fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "Run on an Apple Silicon Mac."
rom=$1
[[ $rom == /* ]] || rom="$PWD/$rom"
[[ -f $rom && -r $rom ]] || fail "Cannot read $rom"
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
build_dir=${BUILD_DIR:-build/metaliris-native}
[[ $build_dir == /* ]] || build_dir="$root/$build_dir"
app="$build_dir/bin/Release/azahar.app/Contents/MacOS/azahar"
[[ -x $app ]] || fail "Build Azahar with tools/metal.sh first."

revision=730fbac3b104a904d1a3d2faab8b3c903fad7a09
cache="$build_dir/3dsrecomp/$revision"
compiler="$cache/bin/3dsrecomp"
if [[ ! -x $compiler ]]; then
    command -v cargo >/dev/null || fail "Install Rust 1.88 or later with Cargo, then retry."
    cargo install --locked --git https://github.com/fearkov/3dsrecomp.git \
        --rev "$revision" --root "$cache" --bin 3dsrecomp recomp3ds
fi

# Keep separate builds even when two game revisions share the same title ID.
digest=$(shasum -a 256 < "$rom")
digest=${digest%% *}
[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "Unable to identify the game."
dest="$cache/$digest"
if [[ ! -d $dest ]]; then
    work=$(mktemp -d "$cache/build.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    CC=$(xcrun --find clang) "$compiler" build "$rom" "$work"
    shopt -s nullglob
    libraries=("$work"/*.dylib)
    [[ ${#libraries[@]} == 1 ]] || fail "Expected one generated dylib."
    name=${libraries[0]##*/}
    [[ $name =~ ^[0-9A-Fa-f]{16}\.dylib$ ]] || fail "Invalid generated library name."
    mkdir "$work/ready"
    mv "${libraries[0]}" "$work/ready/"
    mv "$work/ready" "$dest"
    rm -rf "$work"
    trap - EXIT
fi
shopt -s nullglob
libraries=("$dest"/*.dylib)
[[ ${#libraries[@]} == 1 ]] || fail "Incomplete cache at $dest"
printf 'Launching Azahar with %s\n' "${libraries[0]}"
export AZAHAR_3DSRECOMP="${libraries[0]}"
exec "$app" "$rom"
