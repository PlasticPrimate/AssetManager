#!/bin/bash
# Fast ~10s local Sparkle 2 release from this Mac Studio (no Xcode.app or cloud VM needed).
# Usage:
#   ./scripts/release.sh           # bump patch (0.3.2 -> 0.3.3)
#   ./scripts/release.sh 0.4.0     # explicit version
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="PlasticPrimate/AssetManager"
KEY_FILE="${SPARKLE_KEY_FILE:-$HOME/.config/asset-manager/sparkle_ed25519.key}"
GH="$(command -v gh || echo "/opt/homebrew/bin/gh")"

./scripts/fetch_sparkle.sh
SIGN_UPDATE="Vendor/Sparkle/bin/sign_update"

[ -f "$KEY_FILE" ] || { echo "Missing Sparkle private key at $KEY_FILE" >&2; exit 1; }
[ -x "$SIGN_UPDATE" ] || { echo "sign_update not found at $SIGN_UPDATE" >&2; exit 1; }

# Release gate: refuse to ship uncommitted tracked edits or failing tests.
# Untracked scratch files are allowed; set SKIP_TESTS=1 only for an explicit emergency override.
if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "Refusing to release: you have uncommitted edits in tracked files. Commit them first so the shipped build matches Git." >&2
  git status -s -uno >&2
  exit 1
fi
if [ "${SKIP_TESTS:-0}" != "1" ]; then
  ./scripts/test.sh
fi

CUR="$(tr -d '[:space:]' < VERSION)"
if [ -n "${1:-}" ]; then
  NEW="$1"
else
  IFS=. read -r MA MI PA <<< "$CUR"
  NEW="$MA.$MI.$((PA + 1))"
fi
echo "$NEW" > VERSION

# Strictly monotonic build number (timestamp minutes since epoch > all prior GitHub run_numbers)
BUILD_NUM="$(date +%s)"

VERSION_OVERRIDE="$NEW" BUILD_NUMBER="$BUILD_NUM" ./scripts/build.sh release

mkdir -p dist dmg-stage
rm -rf dmg-stage/* dist/AssetManager.dmg dist/AssetManager.app.zip dist/appcast.xml

cp -R "build/AssetManager.app" dmg-stage/
ln -s /Applications dmg-stage/Applications
hdiutil create \
  -volname "AssetManager" \
  -srcfolder dmg-stage \
  -ov \
  -format UDZO \
  dist/AssetManager.dmg >/dev/null
rm -rf dmg-stage

ditto -c -k --sequesterRsrc --keepParent "build/AssetManager.app" dist/AssetManager.app.zip

SIG_ATTRS="$("$SIGN_UPDATE" --ed-key-file "$KEY_FILE" dist/AssetManager.app.zip)"
URL="https://github.com/$REPO/releases/download/v$NEW/AssetManager.app.zip"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

cat > dist/appcast.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>AssetManager Updates</title>
    <link>https://github.com/$REPO</link>
    <description>Most recent releases of AssetManager for macOS.</description>
    <language>en</language>
    <item>
      <title>Version $NEW</title>
      <pubDate>$PUB_DATE</pubDate>
      <sparkle:version>$BUILD_NUM</sparkle:version>
      <sparkle:shortVersionString>$NEW</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="$URL" type="application/octet-stream" $SIG_ATTRS />
    </item>
  </channel>
</rss>
EOF

git add VERSION
if ! git diff --cached --quiet; then
  git commit -qm "Release v$NEW"
fi
git push -q origin HEAD

NOTES="${RELEASE_NOTES:-AssetManager v$NEW (local Mac Studio Sparkle build)}"
"$GH" release create "v$NEW" dist/AssetManager.dmg dist/AssetManager.app.zip dist/appcast.xml \
  --repo "$REPO" \
  --title "AssetManager v$NEW" \
  --notes "$NOTES" \
  --latest

echo "Released v$NEW in seconds → https://github.com/$REPO/releases/tag/v$NEW"
