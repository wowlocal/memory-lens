#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
project_dir="$PWD"
performance_cores="$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 3)"
jobs=$((performance_cores - 2))
if (( jobs < 1 )); then jobs=1; fi
if (( jobs > 4 )); then jobs=4; fi

# The Xcode toolchain is required: the macOS 26 SDK (Liquid Glass) ships with it.
taskpolicy -b nice -n 10 xcrun swift build -c release -j "$jobs" -Xswiftc "-j$jobs"
binary_dir="$(xcrun swift build -c release --show-bin-path)"
mkdir -p "$project_dir/dist"
stage="$(mktemp -d "$project_dir/dist/.memory-lens.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

bundle="$stage/Memory Lens.app"
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$binary_dir/MemoryLens" "$bundle/Contents/MacOS/MemoryLens"
install -m 644 "$project_dir/Info.plist" "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"

destination="$project_dir/dist/Memory Lens.app"
if [[ -e "$destination" ]]; then
    mv -- "$destination" "$stage/Previous.app"
fi
if ! mv -- "$bundle" "$destination"; then
    if [[ -e "$stage/Previous.app" ]]; then
        mv -- "$stage/Previous.app" "$destination"
    fi
    exit 1
fi
printf '%s\n' "$destination"
