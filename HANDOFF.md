# Handoff: open work

**This file holds unfinished work only. Every agent keeps it that way:**
- **Before finishing a task:** delete any entry it shipped or answered, in the same commit. Git history keeps the old text.
- **Failed attempts** may sit under their open item. When the item ships, move them and any lessons to ARCHITECTURE.md (the why) or AGENTS.md (a rule).
- **No conversation:** no replies, review threads or status logs. Commit messages are the log.
- **Budget:** about 30 lines. If it's longer, clean it up before adding anything.

**Updated:** 2026-12-09 by Claude, at v0.5.107. One release each; the owner picks the order.

1. **Mosaic size variety, ready on branch `mosaic-size-variety`** (built on v0.5.107). Each picture is nudged a fixed step bigger or smaller, so fewer cards sit at the typical size (40% → ~27%). Merge and release only when the owner asks.
2. **Double NAS reads** *(found by Antigravity)*.
   - **Problem:** background preparation (`"prep|"+key`) and a grid card can read the same file at once.
   - **Fix:**
     - Share one load key.
     - Move a queued background job to the grid lane when a card asks for it.
     - Have preparation return its image.
3. **Screen sharpness** *(found by Antigravity)*. `GridContent` reads `NSScreen.main`, so a second non-Retina monitor gets oversized copies. Use `@Environment(\.displayScale)`.
4. **Folder-only scans** *(found by Antigravity)*. After a crop or download, scan just that folder, not the whole drive. Then recount the top-level folders from the merged list.
5. **Two copy sizes, then transparency.** The Inspector (640) and viewer (1,200 / 1,600 / 1,800) still ask for their own sizes. Then save PNG copies for pictures with see-through areas.
6. **Clean up old copies** left on disk.
7. **Custom sort fallback:** pictures without a custom position should follow `dateAdded`.
8. **Maybe:** ask the owner whether the grid's columns reflowing after entering full screen still looks glitchy.
