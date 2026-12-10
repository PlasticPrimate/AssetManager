# Handoff: open work

Open work only; maintenance rules are in AGENTS.md. One release each; the owner picks the order.

**Reviewed:** 2026-12-10 at v0.5.160.

0. **Cards near the top or bottom edge flash while the window resizes** (owner, v0.5.123). Suspects: the window picks cards from the settled-width layout, or SwiftUI applies the per-frame scroll a pass after the content. Not yet tested.
1. **Double NAS reads** *(found by Antigravity)*: preparation (`"prep|"+key`) and a grid card can read the same file at once. Share one load key, promote queued work to the grid lane, and return the prepared image.
2. **Screen sharpness** *(found by Antigravity)*. `GridContent` reads `NSScreen.main`, so a second non-Retina monitor gets oversized copies. Use `@Environment(\.displayScale)`.
3. **Folder-only scans** *(found by Antigravity)*. After a crop or download, scan just that folder, not the whole drive. Then recount the top-level folders from the merged list.
4. **Two copy sizes, then transparency.** The Inspector (640) and viewer (1,200 / 1,600 / 1,800) still ask for their own sizes. Then save PNG copies for pictures with see-through areas.
5. **Clean up old copies** left on disk.
6. **Custom sort fallback:** pictures without a custom position should follow `dateAdded`.
7. **Maybe:** ask the owner whether the grid's columns reflowing after entering full screen still looks glitchy.
8. **Folder layouts saved on the NAS**, plan in [docs/board-layout-plan.md](docs/board-layout-plan.md) (owner approved). Done: real folders save to `.board` (v0.5.155). Next, one release each: All Assets and other views; favourites; files renamed in Finder (size + date); newest wins per card instead of per kind.
9. **Show the app as "Asset Manager"** (two words) in the Dock, menus and installer; keep the internal name so updates and saved data keep working.
10. **Remove display-only names:** renames should be real renames (owner).
11. **Test folder sharing between two Macs (v0.5.155), not yet done.** The Studio needs Asset Manager installed, the NAS connected and the library added (owner's steps: login and clicks). Then arrange a folder on the Air and check it matches on the Studio within ~4 seconds.

12. **Audit — crop overwrite (high):** `LightboxView.saveCroppedCopy` always writes `<base>_cropped.jpg`, replacing an existing file silently; allocate a fresh name and prevent replacement at write time.
13. **Audit — overlapping sources crash (high):** adding both parent and child folders produces duplicate paths; `scanRoots` later traps in `Dictionary(uniqueKeysWithValues:)`. Deduplicate files and define source ownership.
14. **Audit — download completion (high):** `handleCompletion` keeps an array index across the awaited copy; adding jobs or clearing completed ones shifts it, so completion updates the wrong job or crashes. Find the job by ID again after waiting.
15. **Audit — stale refresh results:** scan tokens protect only progress; older scans can replace newer results, and preview preparation holds a precomputed library snapshot across waits. Merge at completion with per-source freshness checks.
16. **Audit — saved changes can regress:** independent detached writes to the same settings/sidebar/order files can finish out of order; serialize saves and surface failures so earlier snapshots cannot replace later edits.
17. **Audit — crop quality:** crops use the viewer's image capped at 3,200 pixels, losing original detail; decode the original for export.
18. **Audit — unused code:** `SidebarView.sidebarRow`, `glideRearrange.onScreen`, `GridMotion.columnSpring`, and `ThumbnailCache.fullImage(for: URL)` have no callers; remove after the safety fixes.
