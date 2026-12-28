#!/bin/bash
# Prepares a release in dist/release, in four steps. The certificate and the notarization
# profile may live on different Macs: copy dist/release between them.
#
#   ./release.sh build            universal app and agents, signed with SIGN_IDENTITY
#   ./release.sh notarize-app     notarizes the app and the macOS agent, staples the app
#   ./release.sh image            packs the app into a DMG signed with SIGN_IDENTITY
#   ./release.sh notarize-image   notarizes and staples the DMG, writes SHA256SUMS
#
# Notarizing uses the notarytool profile NOTARY_PROFILE from the login keychain.
set -euo pipefail
cd -- "$(dirname -- "$0")"
version="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
output="dist/release"
app="$output/Tyto.app"
dmg="$output/Tyto-$version.dmg"
agent="$app/Contents/Helpers/Tyto Agent.app"
work=""
trap 'if [[ -n "$work" ]]; then rm -rf -- "$work"; fi' EXIT

need_identity() { : "${SIGN_IDENTITY:?Set SIGN_IDENTITY to a Developer ID Application certificate}"; }

notarize() {
    local answer
    xcrun notarytool history --keychain-profile "${NOTARY_PROFILE:?Set NOTARY_PROFILE}" --output-format json \
        --keychain "$HOME/Library/Keychains/login.keychain-db" >/dev/null
    answer="$(xcrun notarytool submit "$1" --keychain-profile "${NOTARY_PROFILE:?Set NOTARY_PROFILE}" \
        --keychain "$HOME/Library/Keychains/login.keychain-db" --wait --timeout 30m --output-format json)"
    if [[ "$(plutil -extract status raw - <<<"$answer")" != Accepted ]]; then
        echo "Apple did not accept $1: $answer" >&2
        exit 1
    fi
}

case "${1:-}" in
build)
    need_identity
    rm -rf "$output"
    mkdir -p "$output"
    UNIVERSAL=1 ./build-app.sh
    ditto "dist/Tyto.app" "$app"
    Agent/build.sh macos linux
    cp dist/agent/memory-lens-agent-* "$output/"
    ;;
notarize-app)
    work="$(mktemp -d "$output/.work.XXXXXX")"
    # A program outside a bundle cannot carry a ticket, but Apple knows its hash afterwards.
    mkdir "$work/upload"
    ditto "$app" "$work/upload/Tyto.app"
    cp "$output/memory-lens-agent-macos" "$work/upload/"
    ditto -c -k "$work/upload" "$work/upload.zip"
    notarize "$work/upload.zip"
    xcrun stapler staple -q "$agent"
    xcrun stapler validate -q "$agent"
    spctl -a -vv "$agent"
    ditto -c -k --keepParent "$agent" "$output/Tyto-Agent-macOS.zip"
    xcrun stapler staple -q "$app"
    xcrun stapler validate -q "$app"
    codesign --verify --deep --strict "$app"
    spctl -a -vv "$app"
    ;;
image)
    need_identity
    work="$(mktemp -d "$output/.work.XXXXXX")"
    ditto "$app" "$work/Tyto.app"
    ln -s /Applications "$work/Applications"
    hdiutil create -quiet -ov -volname "Tyto" -srcfolder "$work" -format UDZO "$dmg"
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$dmg"
    ;;
notarize-image)
    notarize "$dmg"
    xcrun stapler staple -q "$dmg"
    xcrun stapler validate -q "$dmg"
    spctl -a -t open --context context:primary-signature -vv "$dmg"
    # The ticket changes the image, so its checksum comes last.
    (cd "$output" && shasum -a 256 *.dmg Tyto-Agent-macOS.zip memory-lens-agent-* | tee SHA256SUMS)
    ;;
*) echo "Usage: ./release.sh build | notarize-app | image | notarize-image" >&2; exit 2 ;;
esac
