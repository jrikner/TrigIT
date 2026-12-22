#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds the Resolume plugin (ffgl-plugin/) for the Mac, signs it with your
# Developer ID, notarizes it and staples the ticket.
# Result: build/TrigIT-Resolume-plugin-macOS.zip. Same setup as
# sign-and-notarize.sh: see docs/release.md. TRIGIT_VERSION is the version, digits only.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${TRIGIT_SIGNING_IDENTITY:?Set TRIGIT_SIGNING_IDENTITY to your Developer ID Application identity (see docs/release.md)}"
: "${TRIGIT_VERSION:?Set TRIGIT_VERSION, such as 2.0.0}"
PROFILE="${TRIGIT_NOTARY_PROFILE:-TrigIT}"
WORK=build/resolume
FOLDER=build/TrigIT-Resolume
ZIP=build/TrigIT-Resolume-plugin-macOS.zip

cmake -S ffgl-plugin -B "$WORK" -DCMAKE_BUILD_TYPE=Release \
    "-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64" "-DTRIGIT_VERSION=$TRIGIT_VERSION"
cmake --build "$WORK" --config Release
ctest --test-dir "$WORK" -C Release --output-on-failure
rm -rf "$FOLDER"
cmake --install "$WORK" --config Release --prefix "$FOLDER"

BUNDLE="$FOLDER/TrigIT.bundle"
codesign --force --timestamp --options runtime --sign "$TRIGIT_SIGNING_IDENTITY" "$BUNDLE"
codesign --verify --strict --verbose=2 "$BUNDLE"
rm -f "$ZIP"
ditto -c -k --keepParent "$BUNDLE" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$BUNDLE"

# Re-zip: the stapled plugin with its guide and licences.
rm -f "$ZIP"
ditto -c -k --keepParent "$FOLDER" "$ZIP"
echo "Signed, notarized and stapled: $ZIP"
