# Saving each folder's layout in the folder

A plan for Asset Manager only (Atelier is out of scope for now). Nothing is built yet. Decisions below are the owner's (Dec 9, 2026).

## The idea
The folder on the NAS is the source of truth. Each folder keeps its own arrangement in a hidden `.board/` folder, so the layout travels with the files and both Macs see the same thing. Finder (.DS_Store) and Bridge (.BridgeSort) work the same way. The scanner already skips hidden folders.

## Where it lives
- Each folder gets a hidden `.board/` folder.
- Each Mac writes only its own file (`.board/mac-studio.json`, `.board/macbook-air.json`): write to a temp file, then rename. It reads the others and merges them. One file per Mac avoids conflict copies.
- Views with no folder (All Assets, Recent, Favorites, Downloads) save to `.board/views/<view>/<mac>.json` at the top of the first library folder.
- A folder the app can't write to keeps its layout on this Mac only.

## Saved per folder, shared between Macs
- Layout (Uniform, Masonry, Justified, Mosaic) and Sort. *Approved behaviour change:* today Sort is one app-wide setting and Layout always starts as Masonry.
- Favourites.

## Saved per card, shared between Macs
- **Spot:** column and place in that column, saved for each column count. Uniform and Masonry both use it, so switching between them keeps every card in its column (cards slide up or down, never sideways), and a drag in one layout shows in the other. Masonry's columns may end unevenly at the bottom; the owner accepts this. The old "shortest column first" rule is used only for cards with no saved spot (new files), never mixed with saved spots. See ARCHITECTURE.md, Masonry, for why the earlier middle way failed.
- Mosaic size: S, M or L.
- Recognising a file renamed in Finder: file size plus date modified (the standard quick check rsync and backup apps use). If two files match, fall back to the name.

```json
{ "file": "beach-04.jpg", "spots": { "4": [2, 5], "6": [1, 3] },
  "mosaicSize": "M", "favorite": true,
  "fp": "2481920:1765327500", "clock": "1765327500:0" }
```

## Kept on each Mac only
- The size slider (column count) and zoom.

## Not included
- Custom display names. Renames are real renames; removing today's display-name feature is its own update.

## How the Macs see each other's changes
- Within a few seconds: while a folder is open, the app re-reads that folder's small `.board` files every few seconds, plus on opening a folder and on switching back to the app. (Macs aren't told when a file on the NAS changes, so they must look.)
- Newest change wins, per card and per kind (spot, size, favourite), like Figma. A move on the Air and a resize on the Studio both survive.
- Times use a clock with a counter, so a Mac whose clock runs off can't beat a newer change.
- If the NAS is offline, nothing is written and nothing is treated as deleted. A file gone for 90 days loses its saved spot.

## Moving over from today
- One-time copy of this Mac's custom order, remembered columns and Mosaic sizes (in Application Support) into the folder boards.

## Choices not taken
- One sidecar file per photo (XMP, TagSpaces): too many files on the NAS.
- One central library (Lightroom, Eagle): breaks the rule that the folder is the source of truth. A local index can still be a speed cache.
- Instant updates (Figma): needs a program running on the NAS.

## Sources
- How Figma's multiplayer works: https://madebyevan.com/figma/how-figmas-multiplayer-technology-works/
- Local, first, forever: https://tonsky.me/blog/crdt-filesync/
- Apple, SMB and .DS_Store: https://support.apple.com/en-us/HT208209
