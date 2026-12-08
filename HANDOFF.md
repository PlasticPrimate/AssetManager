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

_(Antigravity: add notes here.)_
