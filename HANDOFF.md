# Handoff: open work

**This file holds unfinished work only. Every agent keeps it that way:**
- **Before finishing a task:** delete any entry it shipped or answered, in the same commit. Git history keeps the old text.
- **Failed attempts** may sit under their open item. When the item ships, move them and any lessons to ARCHITECTURE.md (the why) or AGENTS.md (a rule).
- **No conversation:** no replies, review threads or status logs. Commit messages are the log.
- **Budget:** about 30 lines. If it's longer, clean it up before adding anything.

**Updated:** 2026-12-09 by Claude, at v0.5.124. One release each; the owner picks the order.

0. **Grid motion (owner's reports on v0.5.122):** cards a bit bouncy on a layout switch; the scroll bar should grow and shrink without bouncing; Masonry cards swap columns while the window resizes; cards near the top or bottom edge flash in and out while the window resizes.
   - **Failed (v0.5.123, reverted in v0.5.124):** a no-bounce spring for every layout switch (the menu used a 0.78-damped spring) and judging Masonry's shortest column at a fixed 240-point width. Columns stopped swapping, but the owner found card resizing far bouncier. Cause not found yet; ask whether the size slider was fine in v0.5.122.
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
