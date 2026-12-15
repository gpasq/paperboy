#!/bin/bash
# Builds the Paperboy installer for other people's Macs:
#   build/Paperboy-<version>.dmg   (universal, signed, notarized, stapled)
#
#   scripts/make-dmg.sh
#
# The version comes from Resources/Info.plist.
#
# Needs a Mac with:
#   - Xcode or the Command Line Tools
#   - a "Developer ID Application" certificate in the keychain (SIGN_IDENTITY overrides)
#   - notarytool credentials stored in the keychain. NOTARY_PROFILE names them
#     (default dataworx-notary, the profile NovaMail's release also uses).
# It stops rather than produce an installer that Gatekeeper would block.
set -euo pipefail
trap 'echo "make-dmg.sh: failed at line $LINENO: $BASH_COMMAND" >&2' ERR
cd "$(dirname "$0")/.."

[[ "$(uname)" == Darwin ]] || { echo "The installer can only be built on a Mac." >&2; exit 1; }

NOTARY_PROFILE="${NOTARY_PROFILE:-dataworx-notary}"
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | sed -n 1p)
fi
[[ -n "$SIGN_IDENTITY" ]] || { echo "No Developer ID Application certificate in the keychain." >&2; exit 1; }
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null ||
    { echo "Can't use the notarytool profile \"$NOTARY_PROFILE\"." >&2; exit 1; }

# Same SDK fallback as build.sh: without Xcode, the macOS 27 SDK lacks the SwiftUI macro plugin.
if [[ -z "${SDKROOT:-}" && "$(xcode-select -p)" == *CommandLineTools* ]]; then
    SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk 2>/dev/null | sort -V | tail -1 || true)
    if [[ -n "$SDK" ]]; then export SDKROOT="$SDK"; fi
fi

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
DMG="build/Paperboy-$VERSION.dmg"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Paperboy.app"
echo "==> Paperboy $VERSION, signing as $SIGN_IDENTITY"

# One build per architecture, joined with lipo: `swift build --arch a --arch b` needs full Xcode.
BINARIES=()
for arch in arm64 x86_64; do
    echo "==> Building for $arch"
    swift build -c release --triple "$arch-apple-macosx14.0"
    BINARIES+=("$(swift build -c release --triple "$arch-apple-macosx14.0" --show-bin-path)/Paperboy")
done

mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/Paperboy"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --strict --verbose=1 "$APP"

# notarytool can exit 0 for a rejected upload; stapler then fails, which stops the script.
echo "==> Notarizing the app"
ditto -c -k --keepParent "$APP" "$STAGE/notarize.zip"
xcrun notarytool submit "$STAGE/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
rm "$STAGE/notarize.zip"
xcrun stapler staple "$APP"

echo "==> Making the disk image"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Paperboy $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"

echo "==> Checking"
spctl --assess --type execute --verbose "$APP"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
lipo -archs "$APP/Contents/MacOS/Paperboy"
shasum -a 256 "$DMG"
echo "Built $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '))"
