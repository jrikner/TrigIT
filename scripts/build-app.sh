#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds build/TrigIT.app: a universal release build of the TrigIT executable
# in a proper app bundle, ad-hoc signed so it runs on this Mac.
# For a Developer ID signed and notarized build, use sign-and-notarize.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID="${TRIGIT_BUNDLE_ID:-com.ncoab.trigit}"
# The version people see (TRIGIT_VERSION, default the latest v* tag, or 1.0
# with no tags) and a build number that goes up with every commit.
TAG="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
VERSION="${TRIGIT_VERSION:-${TAG:-v1.0}}"
VERSION="${VERSION#v}"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
APP=build/TrigIT.app
HELPER_BUILD=ffgl-plugin/build/mac-dashboard

cmake -S ffgl-plugin -B "$HELPER_BUILD" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 '-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64'
cmake --build "$HELPER_BUILD" --target TrigITDashboard --parallel 3
swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/TrigIT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
install -m 755 "$HELPER_BUILD/TrigITDashboard" "$APP/Contents/Helpers/TrigITDashboard"
install -m 644 "$HELPER_BUILD/TrigIT-Notices.txt" "$APP/Contents/Resources/TrigIT-Notices.txt"
codesign --force --sign - --options runtime "$APP/Contents/Helpers/TrigITDashboard"
# SwiftPM links against the current SDK but records the deployment target
# (13.0) as the SDK version, so AppKit would draw the app in its macOS 13 look,
# with small control labels (#28). Record the SDK it was really built with.
vtool -set-build-version macos 13.0 "$(xcrun --show-sdk-version)" -replace \
    -output "$APP/Contents/MacOS/TrigIT" "$BIN"
# The Icon Composer icon (Assets.car for macOS 26, AppIcon.icns for older macOS)
# and the neutral accent colour.
xcrun actool Resources/AppIcon.icon Resources/Assets.xcassets --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 13.0 --app-icon AppIcon --accent-color AccentColor \
    --output-partial-info-plist build/icon-partial.plist >/dev/null
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>TrigIT</string>
    <key>CFBundleDisplayName</key><string>TrigIT</string>
    <key>CFBundleExecutable</key><string>TrigIT</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>NSAccentColorName</key><string>AccentColor</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>© 2026 Jonathan Rikner. Licensed under GPL-3.0-or-later.</string>
    <key>NSMicrophoneUsageDescription</key><string>TrigIT reads LTC timecode from an audio input.</string>
    <key>NSLocalNetworkUsageDescription</key><string>TrigIT sends show cues, receives Art-Net Timecode and discovers and receives Dante multicast audio for LTC.</string>
    <key>NSBonjourServices</key>
    <array><string>_netaudio-bund._udp</string></array>
</dict>
</plist>
PLIST

codesign --force --sign - --entitlements scripts/TrigIT.entitlements --options runtime "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"
