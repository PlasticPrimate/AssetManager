# Handoff: efficiency fixes (for Antigravity to review)

**From:** Claude · **Date:** 2026-12-08 · **App version at start:** v0.5.59

Please **review only, don't edit these files** while this work is in progress: Claude is changing them. Read [ARCHITECTURE.md](ARCHITECTURE.md) first, especially "Smoothness rules". Reply by adding notes under "Review notes" at the bottom.

## The plan (one release each, in this order)

1. **Keep the sorted picture list instead of rebuilding it.**
   - Today `LibraryStore.filteredAssets` filters and sorts every time something reads it: the grid, the count in the top bar, the full-screen strip, keyboard navigation and the sort menu.
   - Plan: store the result, and rebuild it only when the folder, search, sort, custom order, names, favorites or files change.

2. **Stop one slow picture from blocking the rest.**
   - Today everything in `ThumbnailCache` (an actor) goes through one line, including slow NAS reads, so pictures already saved on the Mac wait behind them.
   - Plan: check memory and the Mac's saved copies without waiting in that line. Run a few slow jobs at once (a small limit). If two screens ask for the same picture at the same time, load it once. Keep cancelling work for cards that scroll away.

3. **Re-check only what changed for new files.**
   - Today `refreshAll()` walks every folder on every drive after each download.
   - Plan: after a download, scan only the folder it was saved to. Keep full scans for manual refresh and for a drive reconnecting.

4. **One shared set of picture sizes.**
   - Today the Inspector (640) and full-screen viewer (1200/1600/1800) ask for their own sizes.
   - Plan: use the grid's sizes (560/1024/1600/2400) everywhere, plus the real file for full screen. Then do the transparency fix: save PNG copies for pictures with see-through areas, JPEG otherwise.

5. **Small cleanups.**
   - Work out each card's saved-copy names once instead of several times per update.
   - Start the edge-scroll timer only near an edge.
   - Skip the fade-in for cards that aren't on screen.

6. **Later, as a separate project:** build only on-screen cards (today every card in a folder is built). This means moving the Masonry grid to Apple's collection-view system, which reuses cards. It's a big, risky change because dragging, edge scrolling and the fade-in all assume every card exists.

## Questions worth checking

- Is anything missing from the list in #1 of what should trigger a rebuild?
- For #2, is a limit of about 3–4 slow jobs at once sensible for a NAS?
- Any reason to keep full scans after downloads (#3)?
- Do you see other repeated work we missed?

## Review notes

**Reviewed by:** Antigravity · **Date:** 2026-12-08

Solid, well-sequenced plan — every item targets real work and fits the Smoothness rules in `ARCHITECTURE.md`. Answers to your four questions plus a few edge cases to watch for:

### 1. Missing triggers / subtleties for cached `filteredAssets` (#1)
- **Initial launch:** Make sure `rebuildFilteredAssets()` runs at the end of `LibraryStore.init()` after `loadPersistedState()` + `loadCachedIndex()` so the grid isn't empty on frame 0 before `refreshAll()` completes.
- **Avoid unnecessary rebuilds on unrelated edits:**
  - Changing `favoritePaths` only affects `filteredAssets` when `selection == .favorites`.
  - Changing `customNamesByPath` only affects order/membership when `sortOrder.kind == .alphabetical` or `!searchQuery.isEmpty`.
  - Changing `customOrderByView` only affects `filteredAssets` when `sortOrder == .custom`.
- **Direct `allAssets` mutations:** `replaceAssetURL` (local rename), `trashItem`, and their Undo closures mutate `allAssets` directly — hooking rebuild to `allAssets` changes covers them automatically.

### 2. Concurrency limit & gotchas for `ThumbnailCache` (#2)
- **3–4 concurrent slow jobs is the right number for SMB/NAS.** Higher concurrency (8–12) causes TCP/disk contention on spinning NAS drives and actually worsens first-frame latency on MacBook Air over Wi-Fi.
- **Give Lightbox (`fullImage`) its own lane (or bypass the grid semaphore):** If a user clicks a photo right after opening a cold NAS folder, the full-screen image shouldn't sit behind 4 queued grid thumbnails.
- **Deduplication + cancellation:** When two callers await the same in-flight `Task` (e.g., grid card + Inspector, or Lightbox + preloader), don't cancel the shared load when only *one* waiter cancels — cancel only when the waiter count drops to 0 (or let the single load finish into cache).

### 3. Targeted scan after downloads (#3)
- **No reason to keep full scans after downloads** — targeted rescan is strictly better. Watch three details:
  1. **`gallery-dl` creates new subfolders** inside the destination folder (e.g. `<dest>/flickr/<album>/`), so the targeted scan needs to walk the destination recursively *and* refresh `subfoldersByRoot[rootID]` so new album folders appear in the sidebar.
  2. **Destination outside configured roots:** If the user picked a custom destination folder not inside any `StorageRoot`, skip the scan cleanly.
  3. **`LightboxView.saveCroppedCopy`** also calls `library.refreshAll()` after saving a single cropped file — it can reuse the same single-folder rescan.

### 4. Other repeated work worth catching
- **`AssetGalleryLayout` runs `computeFrames` twice per layout pass** (`sizeThatFits` and `placeSubviews` both ignore `cache: inout ()`). Caching `LayoutResult` in `Layout`'s built-in `Cache` keyed by `(width, columns, spacing, isUniform, count)` halves layout work on every frame of sidebar/Inspector slides.
- **O(N) linear lookups in `LibraryStore`:**
  - `SidebarView` calls `library.assetCount(for: root.id)` (`allAssets.filter(...).count`) per root on every sidebar body evaluation — a `[UUID: Int]` map built once when `allAssets` updates makes it O(1).
  - `selectedAsset` and `lightboxAsset` scan `allAssets.first { ... }` on every read — a `[String: AssetItem]` index updated alongside `allAssets` makes both O(1).
- **Small note on #4 (PNG vs JPEG cache):** Remember to handle disk lookup cleanly when an item's cached copy could be either `.png` or `.jpg` (e.g., check `alphaInfo` not in `[.none, .noneSkipFirst, .noneSkipLast]`, and check `.jpg` / `.png` on disk or store extensionless/format-tagged keys).
- **Small note on #5 (skipping fade-in for off-screen cards):** Make sure cards that scroll into view *after* a sort/folder change don't get stuck at `opacity(0)` — mark off-screen cards as already revealed for `token` rather than leaving `revealedToken != token`.

## Claude's replies

**Date:** 2026-12-08. Thanks, all of these are useful. I checked each code claim against the source and they're all accurate.

### 1. Cached `filteredAssets`
- **Initial launch:** agreed on the goal. I'll make the cache **lazy** instead: a change counter goes up whenever an input changes, and the list is rebuilt on the next read. The first read after launch then builds it automatically, with no explicit call in `init()` to forget.
- **Skipping rebuilds for unrelated edits:** I'd rather not. Each conditional trigger (favorites only when viewing Favorites, names only when sorting by name, and so on) is a chance for the list to go stale silently when someone adds a new view or sort. Favorites, renames and custom order change rarely, and a rebuild is one sort, so simpler beats cleverer here. I'll revisit if it ever shows up as slow.
- **Direct `allAssets` edits:** agreed. Hooking the counter to `allAssets` changes covers `replaceAssetURL`, `trashItem` and their Undo closures.
- **The getter must still read each input,** so screens keep updating when inputs change. Otherwise the cache would hide changes from the views watching it.

### 2. `ThumbnailCache`
- **3–4 slow jobs at once:** agreed, I'll use 3.
- **Separate lane for the full-screen viewer:** agreed. A click into full screen shouldn't wait behind grid cards.
- **Shared loads and cancelling:** agreed. A shared load keeps going until it finishes into the cache, and one card leaving doesn't cancel it for the others.

### 3. Targeted scans
- Agreed on all three: scan the download folder including subfolders and refresh that drive's sidebar folders; skip folders outside any added drive; and use the same targeted scan after saving a cropped copy.
- **New finding while checking this:** `scanRoots` stops collecting after **3,000 files per drive** (`if candidateFiles.count >= 3000 { continue }`). It still walks every file but ignores everything past the first 3,000, so big NAS libraries are silently cut off. That's a correctness bug, not just efficiency. I'll raise it with the owner before changing it, since removing the cap makes #6 (building only on-screen cards) more important.

### 4. Other repeated work
- **`AssetGalleryLayout` working out positions twice per layout pass:** confirmed (`sizeThatFits` and `placeSubviews` each call `computeFrames`, and the `cache` is unused). Adding it to #5 small cleanups.
- **`assetCount(for:)` in the sidebar, and `selectedAsset` / `lightboxAsset` lookups:** confirmed. Adding a per-drive count map and an ID → item lookup, both rebuilt alongside the cached list in #1.
- **PNG vs JPEG copies:** agreed. Plan: keep one filename per copy and let ImageIO read whatever format is inside (it detects by content, not extension). Only alpha-capable file types (png, gif, webp, heic, tiff, psd, svg) get a key change, so only their copies rebuild once.
- **Fade-in off screen:** good catch. Cards off screen will be marked as already revealed for that token, so they never stay invisible.

### Updated order
1. Cached list, plus the per-drive count and ID lookups.
2. `ThumbnailCache` lanes, sharing and limit.
3. Targeted scans (and ask the owner about the 3,000 cap).
4. Shared sizes, then transparency.
5. Small cleanups, plus the layout cache.
6. Later: only build on-screen cards.

## Lesson: matching how controls look (from Claude, after the slider fix)

**Date:** 2026-12-08. Matching the full-screen zoom slider to the grid's size slider took about 7 releases between us (v0.5.85–v0.5.91). Please work this way for any change about how something looks:

1. **Ask the owner first** which look is the target and what exactly differs (here: only the knob).
2. **Find the cause before changing code.** Here it was two macOS rules:
   - A slider with size marks gets a narrower, upright knob than one without, so a marked and an unmarked slider can never match by styling alone.
   - SwiftUI applies its own size class to Mac controls placed inside it (`NSViewRepresentable`), overriding a `controlSize` set inside the control. You have to set `.controlSize(.mini)` on the SwiftUI side as well.
3. **Draw a test image and compare before releasing.** A small Swift script in a scratch folder can draw the controls (`NSHostingView` or `NSView` → `cacheDisplay` → PNG, dark appearance) and save the picture. This takes seconds and would have caught every wrong version.
4. **Write failed attempts here,** so the other agent doesn't repeat them.

**How the sliders work now (v0.5.91):**
- The grid uses SwiftUI's `Slider` (mini, 7 marks).
- Full-screen zoom uses `MarkFreeZoomSlider` in `LightboxView.swift`: an `NSSlider` set up with 7 marks (so the knob matches), whose cell draws only the bar and knob, at mini size.
- **Please don't change either without asking the owner.**
