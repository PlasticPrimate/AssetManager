# Handoff: open work

Open work only; maintenance rules are in AGENTS.md. One release each; the owner picks the order.

**Reviewed:** 2026-12-10 at v0.5.174.

1. **Window resizing is still slow on large folders** (owner, v0.5.173). Measure per-frame resize ms locally on synthetic data first; top suspect: `keepTopCard` calling `scrollPosition.scrollTo` mutates `@State scrollPosition` on `GridScroller`, rebuilding non-`Equatable` `GridContent` 60–120×/sec.
2. **Cards near the top or bottom edge flash while the window resizes** (owner, v0.5.123). Suspects: the window picks cards from the settled-width layout, or SwiftUI applies the per-frame scroll a pass after the content. Not yet tested.
3. **Folder-only scans** *(found by Antigravity)*. After a crop or download, scan just that folder, not the whole drive. Then recount the top-level folders from the merged list.
4. **Custom sort fallback:** pictures without a custom position should follow `dateAdded`.
5. **Maybe:** ask the owner whether the grid's columns reflowing after entering full screen still looks glitchy.
6. **Folder layouts saved on the NAS**, plan in [docs/board-layout-plan.md](docs/board-layout-plan.md) (owner approved). Done: real folders save to `.board` (v0.5.155). Next, one release each: All Assets and other views; favourites; files renamed in Finder (size + date); newest wins per card instead of per kind.
7. **Show the app as "Asset Manager"** (two words) in the Dock, menus and installer; keep the internal name so updates and saved data keep working.
8. **Remove display-only names:** renames should be real renames (owner).
9. **Test folder sharing between two Macs (v0.5.155), not yet done.** The Studio needs Asset Manager installed, the NAS connected and the library added (owner's steps: login and clicks). Then arrange a folder on the Air and check it matches on the Studio within ~4 seconds.
