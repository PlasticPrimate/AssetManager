# Handoff: open work

Open work only; maintenance rules are in AGENTS.md. The owner picks the order.

1. **Custom sort fallback:** pictures without a custom position should follow `dateAdded`.
2. **Maybe:** ask the owner whether the grid's columns reflowing after entering full screen still looks glitchy.
3. **Folder layouts saved on the NAS** (owner approved; design details in `ARCHITECTURE.md` → *Arrangement saved in the folder*; lower priority for now). Done: real folders save layout, order, columns, Mosaic sizes, and favorites to `.board` (v0.5.155–v0.5.266). Next: All Assets and other virtual views; files renamed in Finder (`size:mtime`) inside `.board`; newest wins per card instead of per kind.
4. **Show the app as "Asset Manager"** (two words) in the Dock, menus and installer; keep the internal name so updates and saved data keep working.
5. **Remove display-only names:** renames should be real renames (owner; lower priority for now).
6. **Test folder sharing between two Macs (v0.5.155), not yet done.** The Studio needs Asset Manager installed, the NAS connected and the library added (owner's steps: login and clicks). Then arrange a folder on the Air and check it matches on the Studio within ~4 seconds.
7. **Retire legacy SwiftUI grid & v1 16 KB strip fallback** once `v0.5.342` native GPU grid + ASTC v2 strip is soaked in daily use (removes reversible `AssetManager.useNativeGrid.v1` fallback and reclaims ~270 MB local SSD cache).
8. **Real Sources folder drag-and-drop (Phase 2):** pending owner decision on move vs copy behavior for Mac/NAS folders.
