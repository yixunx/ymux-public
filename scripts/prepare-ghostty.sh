#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Upstream Ghostty v1.4.0 plus ymux's patches (scripts/ghostty-patches), which
# the build ID names so a change to them never reuses an older build.
pin=83fb95624b0439ee660c2679b43b38c8b63769cd
build="$pin-ymux2"
output="$PWD/Vendor/GhosttyKit.xcframework"
if [[ -f "$output/.ymux-pin" ]] && [[ "$(cat "$output/.ymux-pin")" == "$build" ]]; then exit 0; fi
candidate="${YMUX_GHOSTTYKIT_PATH:-$HOME/.cache/ymux/ghosttykit/$build/GhosttyKit.xcframework}"
if [[ ! -d "$candidate" ]]; then
    command -v zig >/dev/null || { echo 'Ghostty requires Zig 0.17.0 (and the Xcode Metal Toolchain) or a cached GhosttyKit build. See README.' >&2; exit 1; }
    source_dir="$PWD/Vendor/ghostty-source"
    [[ -d "$source_dir/.git" ]] || git init "$source_dir"
    git -C "$source_dir" remote remove origin 2>/dev/null || true
    git -C "$source_dir" remote add origin https://github.com/ghostty-org/ghostty.git
    git -C "$source_dir" fetch --depth 1 origin "$pin"
    git -C "$source_dir" checkout --force --detach "$pin"
    for patch in scripts/ghostty-patches/*.patch; do git -C "$source_dir" apply "$PWD/$patch"; done
    (cd "$source_dir" && zig build -Demit-xcframework=true -Demit-macos-app=false -Dxcframework-target=universal -Doptimize=ReleaseFast)
    candidate="$source_dir/macos/GhosttyKit.xcframework"
fi
if [[ -e "$output" ]]; then echo "Remove the outdated generated Vendor/GhosttyKit.xcframework before preparing a different pin." >&2; exit 1; fi
mkdir -p Vendor
cp -R "$candidate" "$output"
# Import the pinned embedding header, not the separate VT library's headers.
printf 'module GhosttyKit { header "ghostty.h" export * }\n' > "$output/macos-arm64_x86_64/Headers/module.modulemap"
printf '%s\n' "$build" > "$output/.ymux-pin"
for library in "$output"/macos-arm64_x86_64/*.a; do xcrun ranlib "$library"; done
echo "Prepared GhosttyKit $build"
