#!/bin/bash
# Builds a Developer ID–signed FolderVault, packages it as a disk image (drag to Applications),
# notarizes it when a notarytool profile exists, and copies the disk image to ~/Downloads.
#
#   scripts/make-installer.sh
#
# Notarization uses the keychain profile named by NOTARY_PROFILE (default "FolderVault").
# Create it once with:
#   xcrun notarytool store-credentials FolderVault --apple-id "<your Apple ID>" --team-id 52CH463JMS
# Without it, the disk image is signed but not notarized, and other Macs block the app on first open
# until you click Open Anyway in System Settings › Privacy & Security.
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE="${NOTARY_PROFILE:-FolderVault}"
OUT=build/installer
ARCHIVE="$OUT/FolderVault.xcarchive"
APP="$ARCHIVE/Products/Applications/FolderVault.app"

step() { printf '\n==> %s\n' "$*"; }

if xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
    NOTARIZE=1
else
    NOTARIZE=0
fi

step "Building and signing (Release, Developer ID)"
rm -rf "$OUT"
mkdir -p "$OUT"
xcodebuild archive \
    -project FolderVault.xcodeproj -scheme FolderVault -configuration Release \
    -destination "generic/platform=macOS" \
    -archivePath "$ARCHIVE" -derivedDataPath build/DerivedData \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO -quiet

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")
CLIENT_ID=$(/usr/libexec/PlistBuddy -c "Print :GoogleClientID" "$APP/Contents/Info.plist" 2>/dev/null || true)
DMG="$OUT/FolderVault-$VERSION.dmg"

step "Checking the app"
case "$CLIENT_ID" in
    *.apps.googleusercontent.com) echo "Google client ID: present" ;;
    *) echo "error: no Google client ID in the build. Add it to Config/Secrets.xcconfig." >&2; exit 1 ;;
esac
codesign --verify --deep --strict "$APP"
SIGNATURE=$(codesign -dvv "$APP" 2>&1)
grep -q "Authority=Developer ID Application" <<<"$SIGNATURE" || { echo "error: not signed with Developer ID" >&2; exit 1; }
grep -q "Timestamp=" <<<"$SIGNATURE" || { echo "error: signature has no secure timestamp" >&2; exit 1; }
grep -q "flags=.*runtime" <<<"$SIGNATURE" || { echo "error: hardened runtime is off" >&2; exit 1; }
if codesign -d --entitlements - "$APP" 2>/dev/null | grep -q "get-task-allow"; then
    echo "error: the debugging entitlement is present, so notarization would fail" >&2; exit 1
fi
echo "Signed with Developer ID, hardened runtime, secure timestamp. Architectures: $(lipo -archs "$APP/Contents/MacOS/FolderVault")"

if [ "$NOTARIZE" = 1 ]; then
    step "Notarizing the app (usually 1–5 minutes)"
    ditto -c -k --keepParent "$APP" "$OUT/FolderVault.zip"
    xcrun notarytool submit "$OUT/FolderVault.zip" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$APP"
    rm "$OUT/FolderVault.zip"
fi

step "Making the disk image"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/FolderVault.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "FolderVault $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG" -quiet
rm -rf "$STAGE"
codesign --sign "Developer ID Application" --timestamp "$DMG"

if [ "$NOTARIZE" = 1 ]; then
    step "Notarizing the disk image"
    xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$DMG"
fi

step "Gatekeeper check"
spctl --assess --type open --context context:primary-signature -vv "$DMG" 2>&1 || true
spctl --assess --type execute -vv "$APP" 2>&1 || true

step "Copying to Downloads"
cp -f "$DMG" "$HOME/Downloads/"
echo "$HOME/Downloads/$(basename "$DMG")  (version $VERSION, build $BUILD_NUMBER)"
if [ "$NOTARIZE" = 0 ]; then
    echo
    echo "Not notarized: no notarytool profile named \"$PROFILE\". See the top of this script."
fi
