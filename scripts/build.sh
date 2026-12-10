#!/bin/bash
# Fast local build of build/AssetManager.app using only Command Line Tools (no Xcode.app required).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
# Local builds carry the current version and a timestamp build number (like releases), so Sparkle
# never sees them as older than the public release and silently replaces them with it.
VERSION="${VERSION_OVERRIDE:-$(cat VERSION)}"
BUILD_NUM="${BUILD_NUMBER:-$(date +%s)}"

./scripts/fetch_sparkle.sh

# Swift 6.4's swiftbuild on Command Line Tools alternates its synthesized TOOLCHAINS ID
# between XcodeDefault and CommandLineTools across runs, invalidating the build description
# and forcing a full ~28s recompile even when zero source files changed. Skip swift build
# when the existing binary matches a content fingerprint of all Swift sources.
SOURCE_FINGERPRINT="$(
  {
    shasum -a 256 Package.swift scripts/fetch_sparkle.sh
    find AssetManager/Sources -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
  } | shasum -a 256 | awk '{print $1}'
)"
FINGERPRINT_FILE=".build/$CONFIG/.source-fingerprint"
if [ "${FORCE_BUILD:-0}" != "1" ] \
   && [ -x ".build/$CONFIG/AssetManager" ] \
   && [ -f "$FINGERPRINT_FILE" ] \
   && [ "$(cat "$FINGERPRINT_FILE")" = "$SOURCE_FINGERPRINT" ]; then
  echo "Reusing up-to-date $CONFIG binary (sources unchanged)"
else
  swift build -c "$CONFIG"
  printf '%s\n' "$SOURCE_FINGERPRINT" > "$FINGERPRINT_FILE"
fi

APP="build/AssetManager.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

cp ".build/$CONFIG/AssetManager" "$APP/Contents/MacOS/AssetManager"
cp "AssetManager/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
ditto "Vendor/Sparkle/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp "AssetManager/Info.plist" "$APP/Contents/Info.plist"

/usr/libexec/PlistBuddy \
  -c "Set :CFBundleDevelopmentRegion en" \
  -c "Set :CFBundleExecutable AssetManager" \
  -c "Set :CFBundleIdentifier com.atelier.AssetManager" \
  -c "Set :CFBundleName AssetManager" \
  -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $BUILD_NUM" \
  -c "Set :LSMinimumSystemVersion 15.0" \
  "$APP/Contents/Info.plist"

# Inside-out ad-hoc signing preserving Sparkle XPC entitlements
SP="$APP/Contents/Frameworks/Sparkle.framework/Versions/Current"
for item in \
  "$SP/XPCServices/Installer.xpc" \
  "$SP/XPCServices/Downloader.xpc" \
  "$SP/Autoupdate" \
  "$SP/Updater.app" \
  "$APP/Contents/Frameworks/Sparkle.framework" \
  "$APP"; do
  [ -e "$item" ] && codesign --force --preserve-metadata=entitlements --sign - "$item" >/dev/null
done

echo "Built $VERSION ($BUILD_NUM): $(pwd)/$APP"
