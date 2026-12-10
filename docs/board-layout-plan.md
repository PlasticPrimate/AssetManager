# Saving layout in each folder: plan for the combined Assets + Atelier app

Written Dec 9, 2026. A plan only: nothing in Assets or Atelier has been changed yet.

## The idea
The folder on the share is the source of truth. Each real folder keeps its own arrangement in a hidden `.board/` folder, so the layout travels with the files and both Macs see the same thing. This matches what Finder (.DS_Store), Bridge (.BridgeSort) and TagSpaces (.ts) do.

## Where it lives
- Each real folder gets a hidden `.board/` folder.
- Each Mac writes only its own file, such as `.board/mac-studio.json` and `.board/macbook-air.json` (write to a temp file, then rename). It reads the others and merges them. One file per Mac avoids the conflict copies a single shared file gets.
- Views with no folder (All, Recent, Favorites, Downloads) keep their Mosaic sizes in a board at the top of the share: `.board/views/<view>/<mac>.json`.

## Folder settings (shared between Macs)
- View: Freeform, Grid, Masonry, Justified, Mosaic or Flow
- Snapping and sort
- Atelier's Fixed grid tile size: Small, Medium or Large

## One entry per file (shared between Macs)
Keyed by the file name, with JSON Canvas field names:
- Freeform spot and size: `x`, `y`, `width`, `height`
- Place in the order: a sortable label shared by all non-freeform views, so a drop changes one entry
- Stacking: its own `z` label (JSON Canvas uses list order, which can't merge between Macs)
- Mosaic size: `mosaicSize` S, M or L
- Masonry column, if set
- Heading and sticky text size, from Atelier
- Fingerprint: file size plus a quick hash, so a file renamed in Finder is found again

```json
{ "id": "beach-04.jpg", "type": "file", "file": "beach-04.jpg",
  "x": 412, "y": 96, "width": 320, "height": 214,
  "order": "a0V", "z": "a3", "mosaicSize": "M",
  "fp": "2481920:9c1e", "clock": "1765327500:0" }
```

## Kept on each Mac only
- Zoom. It lives in that Mac's own settings and is never written to the share.

## Existing controls
Every current control stays, including Assets' 2 to 8 column slider. Nothing is replaced.

## How two Macs merge
- Newest change wins, per card and per kind of change (position, order, size), like Figma. A move on the Air and a resize on the Studio both survive.
- Times use a hybrid clock with a counter, so a Mac whose clock runs off can't beat a newer change.
- Order labels get a small random part so two new cards never get the same label.
- Deleted files leave a marker for 90 days, as Atelier's iCloud sync does today.
- If the share is offline, nothing is written. Missing files keep their spots for 90 days.

## Content stays out of the board
Notes, stickies and links are their own Markdown files and show up as file cards. Photos and videos are never touched.

## Moving over from today
- One-time move of Assets' per-Mac files (custom order, Masonry columns, Mosaic sizes in Application Support) into the folder boards. This is the one behaviour change: these become shared instead of per Mac.
- Atelier's Freeform sizes, text sizes and tile size already sync today, and move into the boards.

## Choices not taken
- One sidecar file per photo (XMP, TagSpaces): too many files on the share. Tags and ratings could still go into XMP later.
- One central library (Lightroom, Eagle): breaks the rule that the folder is the source of truth. A local index can still be a speed cache.

## Sources
- JSON Canvas spec 1.0: https://jsoncanvas.org/spec/1.0/
- How Figma's multiplayer works: https://madebyevan.com/figma/how-figmas-multiplayer-technology-works/
- Figma, ordered sequences: https://www.figma.com/blog/realtime-editing-of-ordered-sequences/
- fractional-indexing: https://github.com/rocicorp/fractional-indexing/
- Local, first, forever: https://tonsky.me/blog/crdt-filesync/
- TagSpaces file formats: https://docs.tagspaces.org/dev/metafileformats/
- Apple, SMB and .DS_Store: https://support.apple.com/en-us/HT208209
