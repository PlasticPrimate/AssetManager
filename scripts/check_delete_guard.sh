#!/bin/sh
# Blocks any raw FileManager removeItem/trashItem calls outside the audited allowlist.
# Called by BOTH .githooks/pre-commit AND scripts/test.sh (which scripts/release.sh runs)
# so bypassing git hooks with --no-verify can never ship an unguarded deletion call.
set -eu

cd "$(dirname "$0")/.."

ALLOWLIST='^(AssetManager/Sources/Services/CacheSettings\.swift|AssetManager/Sources/Services/ThumbnailCache\+Disk\.swift|AssetManager/Sources/Services/MicroThumbnailStore\.swift|AssetManager/Sources/Services/MicroStripStore\+Storage\.swift|AssetManager/Sources/Services/ASTCStripStore\+Storage\.swift|AssetManager/Sources/Services/DownloadManager\.swift|AssetManager/Sources/Services/Library/LibraryStore\+Trash\.swift)$'

bad=0
while IFS= read -r file; do
  [ -z "$file" ] && continue
  if ! printf '%s\n' "$file" | grep -qE "$ALLOWLIST"; then
    echo "❌ Blocked: unguarded removeItem/trashItem call in '$file'." >&2
    echo "   Originals must ONLY be deleted through LibraryStore+Trash.swift's verified Soft Trash gate." >&2
    bad=1
  fi
done <<EOF
$(grep -rlE '\b(removeItem|trashItem)\(' AssetManager/Sources 2>/dev/null || true)
EOF

exit "$bad"
