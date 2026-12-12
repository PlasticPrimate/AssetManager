#!/bin/bash
# Fast offline automated safety-net test suite (synthetic/isolated data only, zero NAS or live-catalog access).
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/check_delete_guard.sh
./scripts/fetch_sparkle.sh

mkdir -p .build/tests
FINGERPRINT="$(
  {
    find AssetManager/Sources -name '*.swift' ! -name 'AssetManagerApp.swift' -print0
    find Tests/AssetManagerTests -name '*.swift' -print0
  } | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}'
)"
FP_FILE=".build/tests/.source-fingerprint"
BIN=".build/tests/AssetManagerTests"

if [ "${FORCE_TEST_BUILD:-0}" != "1" ] && [ -x "$BIN" ] && [ -f "$FP_FILE" ] && [ "$(cat "$FP_FILE")" = "$FINGERPRINT" ]; then
  echo "Reusing up-to-date test binary"
else
  echo "Compiling AssetManagerTests..."
  # shellcheck disable=SC2046
  swiftc -Onone -parse-as-library \
    -F Vendor/Sparkle -framework Sparkle -lsqlite3 \
    $(find AssetManager/Sources -name '*.swift' ! -name 'AssetManagerApp.swift' | LC_ALL=C sort) \
    $(find Tests/AssetManagerTests -name '*.swift' | LC_ALL=C sort) \
    -o "$BIN"
  printf '%s\n' "$FINGERPRINT" > "$FP_FILE"
fi

DYLD_FRAMEWORK_PATH="Vendor/Sparkle" "$BIN"
