#!/bin/bash
# Builds YmuxCore and runs YmuxCoreTests on Linux, in Docker (docs/development.md).
# Extra arguments go to `swift test`, for example `--filter StoreRowsTests`.
set -euo pipefail
cd "$(dirname "$0")/.."
swift_image="${YMUX_LINUX_SWIFT_IMAGE:-swift:6.4.2-jammy}"
image="ymux-linux-test:${swift_image#*:}"
docker info >/dev/null 2>&1 || { echo "Docker isn't running. Start Docker Desktop (open -a Docker) and try again." >&2; exit 1; }
docker build --quiet --build-arg SWIFT_IMAGE="$swift_image" -t "$image" scripts/linux >/dev/null
# The checkout is mounted read-only; build products stay in a Docker volume, apart from the Mac's .build.
docker run --rm --volume "$PWD:/ymux:ro" --volume ymux-linux-build:/build --workdir /ymux "$image" bash -c '
    set -euo pipefail
    swift build --scratch-path /build --target YmuxProtocol
    swift build --scratch-path /build --target YmuxCore
    swift test --scratch-path /build "$@"
' bash "$@"
