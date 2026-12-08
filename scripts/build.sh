#!/bin/bash
# Fast local build of build/AssetManager.app using only Command Line Tools (no Xcode.app required).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
VERSION="${VERSION_OVERRIDE:-0.3.1}"
BUILD_NUM="${BUILD_NUMBER:-100}"

./scripts/fetch_sparkle.sh
swift build -c "$CONFIG"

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
