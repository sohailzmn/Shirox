#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

sources=(Sources/*.swift)
case "${1:-device}" in
    device)
        sdk=iphoneos
        platform=iPhoneOS
        arch=arm64
        target=arm64-apple-ios16.0
        flags=(-O -whole-module-optimization)
        ;;
    simulator)
        sdk=iphonesimulator
        platform=iPhoneSimulator
        arch="$(uname -m)"
        target="$arch-apple-ios16.0-simulator"
        flags=(-D ORBIT_SMOKE)
        sources+=(Tests/Smoke.swift)
        ;;
    *)
        echo "Usage: bash build.sh [device|simulator]" >&2
        exit 2
        ;;
esac

sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
sdk_version="$(xcrun --sdk "$sdk" --show-sdk-version)"
mkdir -p build
stage="$(mktemp -d "$PWD/build/orbit.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Payload/Orbit.app"
mkdir -p "$app"

xcrun --sdk "$sdk" swiftc -swift-version 5 -parse-as-library -module-name Orbit \
    -sdk "$sdk_path" -target "$target" "${flags[@]}" "${sources[@]}" -o "$app/Orbit"
xcrun lipo "$app/Orbit" -verify_arch "$arch"
test -x "$app/Orbit"

xcrun --sdk "$sdk" actool "$PWD/Assets.xcassets" --compile "$app" \
    --platform "$sdk" --minimum-deployment-target 16.0 \
    --target-device iphone --target-device ipad --app-icon AppIcon \
    --output-partial-info-plist "$stage/icons.plist" --warnings --errors
test -s "$app/Assets.car"
cp Sources/PlayerScript.js AdAway.txt Alps.jpg "$app/"
test -s "$app/PlayerScript.js"
test -s "$app/AdAway.txt"

python3 - "$stage/icons.plist" "$app/Info.plist" "$sdk" "$platform" "$sdk_version" <<'PY'
import plistlib, sys
from pathlib import Path

icons, dest, sdk, platform, version = sys.argv[1:]
info = plistlib.loads(Path("Info.plist").read_bytes())
info.update(plistlib.loads(Path(icons).read_bytes()))
info.update(CFBundleSupportedPlatforms=[platform], DTPlatformName=sdk, DTSDKName=sdk + version)
assert info["CFBundleIdentifier"] == "com.ahmad.orbit"
assert info["CFBundleExecutable"] == "Orbit"
assert (info["CFBundleShortVersionString"], info["CFBundleVersion"]) == ("1.1.0", "2")
assert info["CFBundleIcons"]["CFBundlePrimaryIcon"]
Path(dest).write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
PY
plutil -lint "$app/Info.plist"

if [[ "$sdk" == iphonesimulator ]]; then
    cp Tests/sample.mp4 "$app/"
    test -s "$app/sample.mp4"
    codesign --force --sign - --timestamp=none "$app"
    codesign --verify "$app"
    mkdir -p build/Simulator
    rm -rf build/Simulator/Orbit.app
    mv "$app" build/Simulator/Orbit.app
    echo "Simulator build/Simulator/Orbit.app ($arch)"
else
    # Some linkers apply an ad-hoc signature even without an identity.
    if codesign -d "$app/Orbit" 2>/dev/null; then
        codesign --remove-signature "$app/Orbit"
    fi
    if codesign -d "$app/Orbit" 2>/dev/null; then
        echo "Unexpected device signature" >&2
        exit 1
    fi
    test ! -e "$app/embedded.mobileprovision"
    test ! -e "$app/_CodeSignature"
    test ! -e "$app/sample.mp4"
    (cd "$stage" && /usr/bin/zip -q -X -r Orbit.ipa Payload)
    /usr/bin/unzip -tq "$stage/Orbit.ipa"
    mv -f "$stage/Orbit.ipa" build/Orbit.ipa
    shasum -a 256 build/Orbit.ipa
fi
