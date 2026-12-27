#!/bin/bash
# Builds the agent into dist/agent. Usage: Agent/build.sh [macos] [linux]
#
# The Linux builds are static and run on any distribution. They need the Swift toolchain and the
# Static Linux SDK of the same version: https://www.swift.org/documentation/articles/static-linux-getting-started.html
# SWIFT names the `swift` of that toolchain; SWIFT_SDKS a folder with the SDK, if it is not installed.
set -euo pipefail
cd -- "$(dirname -- "$0")"
output="../dist/agent"
jobs="${JOBS:-4}"
targets=("$@")
if (( ${#targets[@]} == 0 )); then targets=(macos linux); fi
mkdir -p "$output"

for target in "${targets[@]}"; do
    case "$target" in
    macos)
        xcrun swift build -c release -j "$jobs" --product memory-lens-agent --arch arm64 --arch x86_64
        binary="$(xcrun swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/memory-lens-agent"
        install -m 755 "$binary" "$output/memory-lens-agent-macos"
        strip -x "$output/memory-lens-agent-macos"
        # Firewalls such as Little Snitch remember a program by its signature. A Developer ID in
        # SIGN_IDENTITY and a fixed identifier keep their permission valid after an update.
        options=(--force --identifier memory-lens-agent)
        if [[ -n "${SIGN_IDENTITY:-}" ]]; then options+=(--options runtime --timestamp); fi
        codesign "${options[@]}" --sign "${SIGN_IDENTITY:--}" "$output/memory-lens-agent-macos"
        ;;
    linux)
        swift="${SWIFT:-$HOME/Library/Developer/Toolchains/swift-6.4.0-RELEASE.xctoolchain/usr/bin/swift}"
        for arch in aarch64 x86_64; do
            options=(-c release -j "$jobs" --swift-sdk "$arch-swift-linux-musl" --scratch-path ".build/linux-$arch"
                     -Xlinker -s -Xlinker --gc-sections)
            if [[ -n "${SWIFT_SDKS:-}" ]]; then options+=(--swift-sdks-path "$SWIFT_SDKS"); fi
            "$swift" build "${options[@]}" --product memory-lens-agent
            install -m 755 ".build/linux-$arch/release/memory-lens-agent" "$output/memory-lens-agent-linux-$arch"
        done
        ;;
    *) echo "Unknown target $target: use macos or linux" >&2; exit 2 ;;
    esac
done
ls -l "$output"
