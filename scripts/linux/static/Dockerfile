# The image that builds `ymuxd` for Linux x86_64 (scripts/build-ymuxd-linux.sh): the
# official Swift image for this Mac's architecture plus the matching static Linux SDK,
# which cross-compiles a static musl binary that runs on any x86_64 Linux. Keep both on
# the toolchain the Mac build uses.
ARG SWIFT_IMAGE=swift:6.4.2-jammy
FROM ${SWIFT_IMAGE}
ARG SDK_URL=https://download.swift.org/swift-6.4.2-release/static-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
ARG SDK_CHECKSUM=3786b179936d9cc9e266dd506bd1654176358d7b25288e243359f4d17cc4dc5a
RUN swift sdk install "$SDK_URL" --checksum "$SDK_CHECKSUM"
RUN apt-get update && apt-get install -y --no-install-recommends unzip curl ca-certificates && rm -rf /var/lib/apt/lists/*
