# Handoff: open work

Only work that isn't finished. Delete an entry when it ships. Lasting lessons go in ARCHITECTURE.md.

**Updated:** 2026-12-08 by Claude, at v0.5.94. One release each; the owner picks the order.

1. **Double NAS reads** *(found by Antigravity)*.
   - **Problem:** background preparation (`"prep|"+key`) and a grid card can read the same file at once.
   - **Fix:**
     - Share one load key.
     - Move a queued background job to the grid lane when a card asks for it.
     - Have preparation return its image.
2. **Screen sharpness** *(found by Antigravity)*. `GridContent` reads `NSScreen.main`, so a second non-Retina monitor gets oversized copies. Use `@Environment(\.displayScale)`.
3. **Folder-only scans** *(found by Antigravity)*. After a crop or download, scan just that folder, not the whole drive. Then recount the top-level folders from the merged list.
4. **Two copy sizes, then transparency.** The Inspector (640) and viewer (1,200 / 1,600 / 1,800) still ask for their own sizes. Then save PNG copies for pictures with see-through areas.
5. **Clean up old copies** left on disk.
6. **Custom sort fallback:** pictures without a custom position should follow `dateAdded`.
7. **Maybe:** ask the owner whether the grid's columns reflowing after entering full screen still looks glitchy.
