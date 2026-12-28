#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
project_dir="$PWD"
performance_cores="$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 3)"
jobs=$((performance_cores - 2))
if (( jobs < 1 )); then jobs=1; fi
if (( jobs > 4 )); then jobs=4; fi

# SIGN_IDENTITY="Developer ID Application: …" makes a build that can be notarized.
sign() {
    local options=(--force)
    if [[ "${1##*/}" = tyto ]]; then options+=(--identifier memory-lens); fi
    if [[ -n "${SIGN_IDENTITY:-}" ]]; then
        codesign "${options[@]}" --options runtime --timestamp --sign "$SIGN_IDENTITY" "$1"
    else
        codesign "${options[@]}" --sign - "$1"
    fi
}

# UNIVERSAL=1 builds for Intel Macs too.
archs=()
if [[ -n "${UNIVERSAL:-}" ]]; then archs=(--arch arm64 --arch x86_64); fi

# The Xcode toolchain is required: the macOS 26 SDK (Liquid Glass) ships with it.
taskpolicy -b nice -n 10 xcrun swift build -c release ${archs[@]+"${archs[@]}"} -j "$jobs" -Xswiftc "-j$jobs" --product MemoryLens
taskpolicy -b nice -n 10 xcrun swift build -c release ${archs[@]+"${archs[@]}"} -j "$jobs" -Xswiftc "-j$jobs" --product memory-lens
binary_dir="$(xcrun swift build -c release ${archs[@]+"${archs[@]}"} --show-bin-path)"
taskpolicy -b nice -n 10 xcrun swift build -c release ${archs[@]+"${archs[@]}"} -j "$jobs" -Xswiftc "-j$jobs" --package-path Agent --product memory-lens-agent
agent_dir="$(xcrun swift build -c release ${archs[@]+"${archs[@]}"} --package-path Agent --show-bin-path)"
mkdir -p "$project_dir/dist"
stage="$(mktemp -d "$project_dir/dist/.memory-lens.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

bundle="$stage/Tyto.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$binary_dir/MemoryLens" "$bundle/Contents/MacOS/Tyto"
install -m 644 "$project_dir/Info.plist" "$bundle/Contents/Info.plist"

minimum_macos="$(plutil -extract LSMinimumSystemVersion raw "$bundle/Contents/Info.plist")"
xcrun actool --compile "$bundle/Contents/Resources" \
    --platform macosx --target-device mac --minimum-deployment-target "$minimum_macos" \
    --app-icon AppIcon --output-partial-info-plist "$stage/icon-info.plist" \
    "$project_dir/Assets/AppIcon.icon"
/usr/libexec/PlistBuddy -c "Merge \"$stage/icon-info.plist\"" "$bundle/Contents/Info.plist"

# The CLI ships inside the app so it can always find (and drive) the app it belongs to.
mkdir -p "$bundle/Contents/Helpers"
install -m 755 "$binary_dir/memory-lens" "$bundle/Contents/Helpers/tyto"
sign "$bundle/Contents/Helpers/tyto"
ln -s tyto "$bundle/Contents/Helpers/memory-lens"
Agent/package-app.sh "$agent_dir/memory-lens-agent" "$bundle/Contents/Helpers/Tyto Agent.app"
ln -s 'Tyto Agent.app/Contents/MacOS/tyto-agent' "$bundle/Contents/Helpers/tyto-agent"
ln -s tyto-agent "$bundle/Contents/Helpers/memory-lens-agent"
sign "$bundle"
codesign --verify --strict --deep "$bundle"

destination="$project_dir/dist/Tyto.app"
if [[ -e "$destination" ]]; then
    mv -- "$destination" "$stage/Previous.app"
fi
if ! mv -- "$bundle" "$destination"; then
    if [[ -e "$stage/Previous.app" ]]; then
        mv -- "$stage/Previous.app" "$destination"
    fi
    exit 1
fi
ln -sfn "Tyto.app/Contents/Helpers/tyto" "$project_dir/dist/tyto"
ln -sfn tyto "$project_dir/dist/memory-lens"
printf '%s\n' "$destination"
