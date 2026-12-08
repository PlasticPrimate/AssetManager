#!/bin/bash
# Downloads official Sparkle 2 framework + sign_update into Vendor/Sparkle if missing.
set -euo pipefail
cd "$(dirname "$0")/.."

SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
[ -d Vendor/Sparkle/Sparkle.framework ] && exit 0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ARCHIVE="$TMP/Sparkle-$SPARKLE_VERSION.tar.xz"
curl -fsSL --max-time 300 \
  "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz" \
  -o "$ARCHIVE"
echo "$SPARKLE_SHA256  $ARCHIVE" | shasum -a 256 -c - >/dev/null

mkdir -p Vendor/Sparkle
tar -xJf "$ARCHIVE" -C Vendor/Sparkle
