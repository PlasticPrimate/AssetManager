# Handoff: open work

Only work that isn't finished lives here. Lasting lessons go in [AGENTS.md](AGENTS.md) or [ARCHITECTURE.md](ARCHITECTURE.md). When something ships, delete its entry.

**Last updated:** 2026-12-08, by Claude (app at v0.5.94).

## Next up (one release each, owner picks the order)

1. **Stop double NAS reads.** *(Antigravity found this.)* Background preparation (`prepareSavedCopy`, key `"prep|"+key`) and a grid card can read the same file at once.
   - Plan: share one load key.
   - If a grid card asks for a queued background job, move that job to the grid lane.
   - Have preparation return its image.
2. **Screen sharpness per window.** *(Antigravity found this.)* `GridContent` reads `NSScreen.main`. Use `@Environment(\.displayScale)` instead.
3. **Folder-only scans.** *(Antigravity found this.)* After a crop or download, scan just the changed folder, not the whole drive. Then recount the top-level folders from the merged list.
4. **Two copy sizes, then transparency.**
   - Move the Inspector and viewer to the shared small/large sizes (ARCHITECTURE decision 2).
   - Then save PNG copies for pictures with see-through areas.
5. **Clean up old copies** left behind on disk.
6. **Custom sort fallback:** pictures with no custom position should fall back to `dateAdded` order.
7. **Maybe:** check with the owner whether the grid's columns reflowing after entering full screen still looks glitchy.

## Failed attempts (don't repeat)

- **Sliders:** styling a SwiftUI `Slider` or a shared `StudioSlider` to match the other slider can't work, because of the macOS knob rule (ARCHITECTURE decision 11). Overriding only `drawTickMarks` still draws marks; override `drawInterior`.
- **Traffic lights:** correcting their position asynchronously (`queue: .main`, or a moment later) jitters. Correcting them during the full-screen animation makes them jump.
