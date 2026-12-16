# Handoff: open work

Open work only; maintenance rules are in AGENTS.md. The owner picks the order.

1. **Cards near the top or bottom edge flash while the window resizes** (owner, v0.5.123). Suspects: the window picks cards from the settled-width layout, or SwiftUI applies the per-frame scroll a pass after the content. Not yet tested.
2. **Custom sort fallback:** pictures without a custom position should follow `dateAdded`.
3. **Maybe:** ask the owner whether the grid's columns reflowing after entering full screen still looks glitchy.
4. **Folder layouts saved on the NAS** (owner approved; design details in `ARCHITECTURE.md` → *Arrangement saved in the folder*). Done: real folders save layout, order, columns, Mosaic sizes, and favorites to `.board` (v0.5.155–v0.5.266). Next: All Assets and other virtual views; files renamed in Finder (`size:mtime`) inside `.board`; newest wins per card instead of per kind.
5. **Show the app as "Asset Manager"** (two words) in the Dock, menus and installer; keep the internal name so updates and saved data keep working.
6. **Remove display-only names:** renames should be real renames (owner).
7. **Test folder sharing between two Macs (v0.5.155), not yet done.** The Studio needs Asset Manager installed, the NAS connected and the library added (owner's steps: login and clicks). Then arrange a folder on the Air and check it matches on the Studio within ~4 seconds.
8. **Spacing scale, stage 2** (owner picked option B, v0.5.291). Stage 1 shipped the visible fixes and the `StudioTheme` spacing values. Next: move the remaining one-off numbers (7, 9, 11, 15, 1.5…) onto the 4pt scale screen by screen, and unify the ~6 slightly different small pill/badge paddings into one or two sizes; show the owner before/after, since it changes many small elements. Leave sliders, traffic lights, loading screen and the 14pt grid gap alone.
9. **File-format expansion, Release 2** (after owner checks Release 1 PDF Reader + native pro/modern formats): first-class vector SVGs (crisp thumbnails + infinite-zoom Lightbox with light/dark/checkerboard background toggle) and animated GIF / animated WebP (hover-to-play 1 card at a time in grid, live playback in Lightbox).
