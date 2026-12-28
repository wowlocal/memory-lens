#!/bin/bash
# Package the same headless executable for Finder, Activity Monitor and Login Items.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
binary="$1"
bundle="$2"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$binary" "$bundle/Contents/MacOS/tyto-agent"
strip -x "$bundle/Contents/MacOS/tyto-agent"
install -m 644 "$root/Agent/Info.plist" "$bundle/Contents/Info.plist"
info="$(mktemp -d)"
trap 'rm -rf -- "$info"' EXIT
xcrun actool "$root/Assets/AgentIcon.icon" --compile "$bundle/Contents/Resources" \
    --platform macosx --target-device mac --minimum-deployment-target 13.0 --app-icon AgentIcon \
    --output-partial-info-plist "$info/icons.plist"
/usr/libexec/PlistBuddy -c "Merge \"$info/icons.plist\"" "$bundle/Contents/Info.plist"
options=(--force --identifier memory-lens-agent)
if [[ -n "${SIGN_IDENTITY:-}" ]]; then options+=(--options runtime --timestamp); fi
codesign "${options[@]}" --sign "${SIGN_IDENTITY:--}" "$bundle"
codesign --verify --strict "$bundle"
