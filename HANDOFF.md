# Handoff: open work

**This file holds unfinished work only. Every agent keeps it that way:**
- **Before finishing a task:** delete any entry it shipped or answered, in the same commit. Git history keeps the old text.
- **Failed attempts** may sit under their open item. When the item ships, move them and any lessons to ARCHITECTURE.md (the why) or AGENTS.md (a rule).
- **No conversation:** no replies, review threads or status logs. Commit messages are the log.
- **Budget:** about 30 lines. If it's longer, clean it up before adding anything.

**Updated:** 2026-12-09 by Claude, at v0.5.124. One release each; the owner picks the order.

0. **Cards near the top or bottom edge flash while the window resizes** (owner, v0.5.123). Suspects: the window picks cards from the settled-width layout, or SwiftUI applies the per-frame scroll a pass after the content. Not yet tested.
0b. **Layout switch still slightly bouncy (v0.5.126).** The grid's glide starts a tick after the cards'. Failed (v0.5.127, reverted): starting both in the same instant let the glide animation take over the scroll view's jump too, so the grid scrolled far. Plan: jump and shift on one tick, then start the rearrange and the glide together on the next.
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
