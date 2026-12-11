# How AssetManager Works

The main parts, how a picture gets on screen, and **why** things were built this way. Rules for agents are in [AGENTS.md](AGENTS.md), and open work is in [HANDOFF.md](HANDOFF.md).

## The big picture

AssetManager browses pictures and videos **where they already are**, on the Mac or a ZimaOS NAS, like a smarter Finder.

- **Nothing is imported.** There's one copy of everything on the NAS, and a library would double storage and drift out of step.
- **The cost:** the app has to cope with folders changing and the drive going offline. It watches for drives connecting.

## The main parts (`AssetManager/Sources/`)

| File / Folder | What it does |
|---|---|
| `Services/Library/` | `LibraryStore` split by topic: core state (`LibraryStore.swift`), `+VirtualFolders`, `+Devices`, `+BoardSync`, `+Filtering`, `+Actions`, `+Scanning`, `+Persistence`. |
| `Services/CatalogStore.swift` | Single local SQLite catalog (`catalog.sqlite`, WAL mode, serialized writes) migrating legacy JSON/defaults. |
| `Services/LibraryScanner.swift` | Background folder enumerator, image/video metadata reader, and sidecar parser. |
| `Services/ThumbnailCache.swift` | Two-tier local preview cache (560 / 1,600 px, PNG for transparent assets, JPEG for opaque). |
| `Services/MicroThumbnailStore.swift` | Packed local SQLite cache of ~112 px micro-thumbnails derived from local 560 px previews. |
| `Services/PreviewLoader.swift` | Runs slow NAS reads a few at a time in lanes with shared keys and priority promotion. |
| `Services/DownloadManager.swift` | `gallery-dl` / `yt-dlp` downloads. Stages locally, copies safely with unique names; never overwrites. |
| `Views/MainWindow/` | `MainWindowView`, `MainWindowChrome` (menus/toasts/divider), `MainWindowSheets`, and `KeyboardNavigationMonitor`. |
| `Views/Grid/` | Grid subsystem split into focused files: `GridDragController` (+ `+Reorder`), `AssetGridContainer`, `GridScroller` (+ `+Transitions`), `GridMotion`, `AssetGalleryLayout`, `AssetTileView`, `GridInteractionOverlay`. |
| `Views/LoadingViews.swift` | Loading screen and the "preparing previews" bar. |
| `Views/Lightbox/` | `LightboxView`, `LightboxView+CropAndFilmstrip`, and `LightboxMediaViews` (zoom scroll view, video, filmstrip). |
| `Design/WindowChrome.swift` | Hidden title bar and traffic lights. |

The app's own data lives in a single local SQLite database at `~/Library/Application Support/AssetManager/catalog.sqlite` (originals stay on the NAS; legacy JSON files are imported once on upgrade and kept as a backup). Roots track macOS `volumeUUID` so NAS remounts (`/Volumes/Media-1`) rebase cleanly, and overlapping folders are absorbed into the outermost parent so each file has one owner. Picture copies live in `~/Library/Caches/com.atelier.AssetManager/Thumbnails/`; macOS may clear them, and they're rebuilt when needed.

### Release build cache (`scripts/build.sh`) and offline safety net (`scripts/test.sh`)
Swift 6.4's `swiftbuild` engine on Command Line Tools alternates its synthesized `TOOLCHAINS` identifier between `com.apple.dt.toolchain.XcodeDefault` and `org.swift.CommandLineTools` across runs, invalidating `.build`'s build description and forcing a full ~28s recompile on unchanged code. `scripts/build.sh` hashes `Package.swift` and `AssetManager/Sources/` into `.build/<config>/.source-fingerprint` and reuses the existing binary when unchanged (`FORCE_BUILD=1` forces a recompile). `scripts/test.sh` compiles and runs `Tests/AssetManagerTests/TestMain.swift` offline on synthetic/isolated data (zero NAS or live-catalog access) to guard layout math, deep-scroll resize mapping, data/catalog/scanner/downloader safety, viewer/crop/HeroZoom invariants, and loader/cache/BoardSync correctness.

## Picture copies and loading

- **Adding a folder:**
  - The loading screen lists the files and reads each one's shape, including each video's real size and length.
  - It makes a 560-pixel copy of every picture, so the grid opens fully filled in.
- **Later refreshes** (after a download, a crop or a drive reconnecting) do the same quietly, with a slim bar over the grid. Only the affected drive is rescanned.
- **Two permanent local copy sizes (like Apple Photos):** small (`560` px) for grid cards, filmstrip, Inspector, and color palette; large (`1,600` px) for big grid tiles and fast viewer previews. Pre-v2 multi-tier cache files are swept quietly in the background.
- **Split RAM caches, Apple Photos–style micro-thumbnails & zero-placeholder scrolling (`ThumbnailCache`, `MicroThumbnailStore`, v0.5.192):**
  - Tiny `80` px micro-thumbnails live in a single local SQLite cache (`Caches/com.atelier.AssetManager/micro_thumbs.sqlite`), derived purely from local `560` px previews (zero NAS traffic). On launch, all compressed ~2 KB blobs load immediately into an in-memory `MicroBlobIndex` (~20 MB for 10,000 photos) alongside a `25,000`-entry `MicroImageMap` of decoded bitmaps. If a card's bitmap isn't decoded yet during a fast scrollbar drag, `cachedMicroThumbnail` decodes its 2 KB RAM blob synchronously (~0.15ms, zero disk/NAS I/O), eliminating gray scroll placeholders across both NAS and local folders.
  - `560` px (up to `2,400` / `750` MB in RAM) and `1,600` px (up to `64` / `240` MB) use separate memory caches AND separate background SSD decode lanes (`10` concurrent for `560`, `4` for `1,600`). `1,600` px viewer previews live in a bounded LRU disk cache (`ViewerPreviews/`, default 1 GB, configurable in Settings `⌘,`) separate from `560` px grid thumbnails (`Thumbnails/`) so capping or clearing heavy previews never wipes grid scrolling speed; `ThumbnailCache.cleanupLegacyFiles` performs a one-time header-only sweep (`>560` px) to clear pre-v0.5.182 large files left in `Thumbnails/` (v0.5.222).
- **Downloads (`DownloadManager`, `DownloaderViews`, v0.5.216–v0.5.220):**
  - Every submission opens `NSOpenPanel` pre-navigated to the last chosen folder (persisted in `UserDefaults`, falling back safely if unmounted/removed).
  - Automatic under-the-hood flags: per-destination `--download-archive` stored in `~/Library/Application Support/AssetManager/archives/<fnv1a>.txt` (skips duplicates per folder without placing dotfiles on the NAS), smart `--no-playlist` for single-video URLs carrying `&list=` (explicit `/playlist` URLs still grab all items), optional `--cookies-from-browser` configured once in Settings (including Arc's Chrome profile path), and quiet weekly background updates of managed `yt-dlp`/`gallery-dl` binaries (plus manual *Update tools* in Settings).
  - Rolling prefetch runs at `.userInitiated` priority (never starved on E-cores), triggers every `80` pt / `33` ms, warms **both** directions (`3.5` screens ahead + `1.5` screens behind so reversing scroll never hits cold cards), and prunes **both** `highQueue` and `lowQueue` of scrolled-past cards. Buffered cards above the screen (`initialZone == .behind`) also decode their `560` px SSD copy immediately instead of waiting to cross on screen.
- **Transparency preserved:** previews with real see-through pixels save as PNG; opaque images (including opaque PNG screenshots) save as 90% JPEG. Checking alpha uses an RGBA `CGContext` cleared to 0 with `.copy` blend mode (`.alphaOnly` with `DeviceGray` fails in Core Graphics).
- **Full screen & Crop:** full screen reads the original into a RAM-only viewer copy capped at `3,200` px (`280` MB cache, sized to hold the active photo + 4 preloaded neighbors without evicting the active photo). For local-drive photos, selection preloads full-res in the background and opening waits up to `150` ms if cold so Frame 0 of the zoom animation starts full-size; NAS photos zoom immediately and upgrade mid-flight. Saving a crop decodes the **full-resolution original** off the main thread, applies rotation and Quick Edit adjustments, preserves PNG transparency, and allocates a fresh filename with `.withoutOverwriting`.
- **`PreviewLoader`:**
  - Memory and saved copies are checked at once. Only reading the original waits, in lanes:
    - **Grid:** 3 at a time, the sweet spot for a NAS.
    - **The opened picture:** 2, so a click never waits behind cards.
    - **Background preparation:** 2.
  - Background prep and grid cards share the exact same load key; when a higher-priority screen asks for a queued item, `PreviewLoader` promotes it immediately so the NAS is never read twice.
  - Upgrading a `560` card to `1,600` decodes any already-saved local SSD copy with **0ms delay**, starts pre-warming visible large cards on Frame 0 of size/layout changes (`prewarmVisibleLarge`, v0.5.202), and only debounces (`120` ms) uncached original reads while actively scrolling fast so flings never flood the NAS.
  - A card's base `560` SSD load stays attached to `item.id` so crossing into view never cancels it mid-decode; cards scrolling off screen never kick off new SSD reads.

## Clicks and window focus
- **Never add and remove a view that takes clicks in response to its own click.** The toolbar menus' click-outside layer was inserted with each menu and removed by the click that closed it; SwiftUI then lost the next click, so Sort and Layout needed two clicks (v0.5.148). Keep such a layer in place and toggle `.allowsHitTesting` instead (v0.5.149, confirmed by the owner). The owner's earlier "freezing, can't click anything" report was this (owner confirmed).
- **Scope global `NSEvent` monitors to the main window:** always require `event.window === hostWindow && hostWindow.attachedSheet == nil && NSApp.modalWindow == nil` so clicking or typing in a Rename sheet, folder picker, or update dialog never clears grid selection or fires main-window shortcuts behind it.

## Grid

### Masonry: shorter of the nearest columns, columns remembered in Custom sort
Each picture goes into its Uniform column or the one beside it, whichever ends higher (v0.5.153). Pinterest and Eagle use any column, but they never switch layouts: here any column sent 46% of pictures two or more columns across on a Uniform <-> Masonry switch (the owner: "they fly all over the place"). One step is enough to keep columns nearly even (bottoms 545 vs 360pt apart in a 400-picture test, slides about the same). In Custom sort, the first move remembers every picture's column (per view and column count, `column_memory.json`): the moved picture joins its target's column, and nothing else changes column. New pictures go in the shortest column; another column count deals out afresh; View › Tidy Columns forgets the memory.
- **The shortest column is judged at a fixed 240-point width**, so resizing the window never moves a card to another column; only the column count does. Judged at the live width, the fixed 14-point gaps tipped near-ties one way or the other as pictures scaled, and cards hopped columns mid-resize (v0.5.123). Same fix as web masonry libraries: a card's column is decided from the order, never from live heights, and only the column count re-deals.
- **Why:** row by row let columns drift apart, so side-by-side pictures were 15+ places apart in the order and a one-spot move sent pictures across the screen jumping columns (v0.5.103). Shortest column first alone fixed that but reshuffled whole columns after every move (v0.5.104). Remembering columns (like Trello lists) keeps a move to the two columns involved; columns can drift uneven, hence Tidy Columns.
- **Full circle:** remembered columns is close to where the project started. The owner first disliked the uneven columns, then, after trying the reflowing layouts, preferred them to pictures jumping columns. Don't switch Masonry to a reflowing order again without asking the owner.
- **Rejected: a fixed spot per picture (v0.5.120).** A new column count deals every picture afresh, keeping only ~40% of each picture's neighbours per slider step (Uniform, Justified and Mosaic keep ~60%). Preferring each picture's spot from a 4-column deal raised that to ~62%, but the owner found the order shifts bad; reverted.
- **Rejected:** row by row with a bottom tidy-up; swapping only two pictures.
- **Rejected: keeping Uniform's column unless it falls a picture behind (v0.5.140).** Meant to calm Uniform <-> Masonry; the owner found it worse. Cause (measured): staying in a column lets each column drift up to a picture's height out of line, so on the switch every column slid a different distance, ~200pt vs ~110pt before. Sideways hops of one column read calmer than long up-and-down slides; fewer column changes is not the same as less motion.
- **Custom sort still jumps on a switch** (owner, v0.5.153): saved columns override the nearest-column rule, and every drag shifts later pictures one spot in Uniform while Masonry keeps its columns, so the two drift apart. Tidy Columns resets it. Auto-tidying on a switch was offered, not chosen.
- **Rejected: every picture keeping its Uniform column (measured, not built).** No column can hand a picture on, so tall pictures pile up: far down, slides averaged 620pt (max 1,608) vs 310 and column bottoms ended 2,459pt apart. Cropping shapes to 3:4–4:3 only cut that to 411pt.
- **Rejected: Uniform sharing Masonry's columns (built, not released).** It would make Uniform <-> Masonry only change heights, but Masonry evens columns by height, so a column of wide photos holds more pictures; as squares, rows partway down read e.g. 191, 192, 218, 214, 205. Layout switches now use the owner-approved glide described below.

### Justified (`FreeSizeLayouts.swift`)
Rows fill the width exactly, every picture whole at its true shape, one height per row (Flickr, Google Photos). Pictures join a row while that brings its height closer to the target (0.85 × a column's width, so the size slider still works); the last row isn't stretched. A drop reflows along rows like text, which Masonry can't do.

### Mosaic (`FreeSizeLayouts.swift`)
Every picture whole, sized by real pixel size (compared within the folder on a log scale, 5th–95th percentile, about 3× from smallest to biggest), interlocking with no gaps.
- **Variety:** the owner wants a varied *mix* (neighbours that differ), not a wider range or fewer middling cards. Pictures go in groups of 6–8 in order; each group's sharpest picture is big (1.9 columns), the next two medium, the rest small, like a magazine page. Ties (same camera) are settled by a seed from date added and file size, so renames don't change roles; a group of icons gets no big one. Tried first: pixel size alone left runs of alike cards; a fixed up-or-down nudge per picture (v0.5.112) cut middling cards from 40% to 27% but made lots of big, alike cards.
- **Choosing sizes (− and + in the name bar on hover):** steps a picture between small, medium and big; it takes a spot in its group's hierarchy and the automatic pictures share what's left. Saved per view in `mosaic_roles.json`; the size stays with the picture when moved and follows a rename; right-click › Automatic Size undoes it. The grid then scrolls by however far the picture moved up or down, so it stays in sight. The card's drag view catches the clicks at the spots `SizeStepMetrics` describes (SwiftUI buttons under it never get them).
- **How:** a slicing tree (HP's BRIC collages). Each section of 5–10 pictures is the full width, cut side-by-side or top-to-bottom until each picture has a slice, so there are never gaps. About 80 random cut patterns per length; the closest to target sizes wins. Seeded, so the same pictures always give the same layout. Choosing cuts takes ~0.1 s per 3,000 pictures, so it's cached per picture set and column count; a new width is instant.
- **Endless width:** SwiftUI sometimes asks the grid about an endless width; Mosaic turned it into a whole number and crashed (v0.5.99). It now answers for a normal width instead. Any new layout must handle that question.
- **Corner resizing, tried and removed (v0.5.108–111, rolled back to v0.5.107 on the owner's request):** with no gaps and whole pictures, each picture's spot is set by its neighbours' shapes, so resizing one always re-cuts and moves it. Re-cutting live made it jump about under the pointer; pinning its top-left corner left 15 of 20 test pictures unable to grow; holding the grid still and following on release worked better, but the sizes that fit are often 2× or more apart (closing the gaps ballooned neighbours). The owner's verdict: the dream is right, the drag was fundamentally flawed; three fixed sizes with − and + replaced it.
- **Why:** the owner wants whole pictures, true sizes and interlocking; they compete, and interlocking wins.
- **Rejected:** square cells with wide/tall/big tiles (v0.5.97: cropped, too uniform); rows with 1–3 stacked pictures (v0.5.98: sizes in three steps, "too much compromise"); a pinboard placing pictures in order (gaps); a Tetris best-fit Pinboard (v0.5.101: tested side by side, owner found it unnecessary); true proportion (icons became specks).

### Dragging
- **Picking up:** the app draws its own tilted, enlarged copy with a shadow. Other cards slide aside, with no landing highlight.
- **The carried picture is the card's own:** looking it up in the shared picture store failed once the store (about 600 pictures) had let go of it, and some drags showed an empty dark box.
- **Where a drop lands:** Masonry: the column under the pointer, above the first card whose middle is below it (a gap means between those two cards; a card's top half means above it). Mosaic and Uniform: the card under the pointer, its left half means before it. Nearest-centre-takes-its-place sent drops clearly between two cards into the next column or past the card.
- **Dropping outside the grid:** the copy flies home, sliding under the grid edge if home has scrolled away.
- **Dragging out of the window:** always copies, never moves. Near the left, right or top edge the picture shrinks into exactly macOS's own drag preview, so the swap is invisible.
- **Rejected:**
  - The system drag image looked cheap.
  - A landing highlight looked noisy.
  - A timed shrink-and-fade created a third thumbnail.

### Sort and fade-in
- **The menu:** Alphabetical, Date added or Custom (remembered per folder). Clicking the active option again flips the direction.
- **Each folder remembers its Layout and Sort** (owner, v0.5.154), like Finder's view options, in `view_settings.json`. Saved only when chosen there; an unset folder shows what was last on screen. Opening a folder puts them back without the layout glide (it would move the old folder's cards); the folder's fade-in covers it.
- **Instant folder switch & crisp whole-grid entrance (`GridRevealModifier`, per-view LRU, v0.5.203):** switching folders reuses a 16-view `filteredCacheLRU` (restoring the exact `listVersion` so `GridDragController`'s 16-entry `cachedLayoutLRU` and `cachedInputsLRU` hit in 0ms with zero re-sort or re-layout), scopes `GridWindow` by `viewKey` so Frame 1 mounts the top of the new folder immediately without a double rebuild, kicks off top-of-folder preheat inside `selection.didSet`, and plays ONE fast-start ease-out whole-grid reveal (`0.18s`, `opacity 0.28 -> 1`, `4pt` rise) instead of 80–150 per-card staggered `@State` animations (`0.55s + 150ms` delay).

### Arrangement saved in the folder (BoardSync.swift, v0.5.155)
Each folder keeps its Layout, Sort, custom order, remembered columns and Mosaic sizes in a hidden `.board/` folder, one `mac-<id>.json` per Mac, with paths relative to the folder (the NAS can mount elsewhere on another Mac). Plan: docs/board-layout-plan.md.
- **Newest wins per kind per folder** (Layout and Sort, order, columns, Mosaic sizes). Not yet per card: two Macs reordering the same folder within seconds keep the later order.
- **Checked every 4 seconds** while the app is in front, on opening a folder and on coming back to the app (a Mac isn't told when NAS files change). Skipped mid-drag. Another Mac's change fades in like a sort.
- **Never creates the folder itself**, only `.board` inside an existing one: with the NAS offline the mount point is missing, and creating it would write to the Mac's disk. Written a second after the last change.
- **Moving over:** this Mac's older arrangement is written into the folder on first visit, stamped as old so anything newer from the other Mac wins. Only arranged folders get a `.board`.
- Local copies (`custom_order.json` etc.) stay as the working copy and cache; `board_stamps.json` holds when each kind last changed.

### Only cards near the screen are built (v0.5.65)
- **Why:** building every card made scrolling crawl and jitter in big folders.
- **Building:** every position is worked out with cheap maths, but only cards within about 1.5 screens are built.
  - `GridScroller` turns the scroll position into a `GridWindow` that changes every half screen.
  - The dragged card is always built.
- **Resizing:** cards are picked from the settled-width layout using a hysteresis `GridWindow(low, high, basis)` mapped from the live scroll offset via exact O(1)/O(log N) layout indexing (`AssetGalleryLayout.settledVisibleBand` — eliminating linear `settled ÷ liveHeight` drift of 3,000+ pt deep in large folders caused by fixed 14pt spacing). Margins are capped so high column counts (6–8 cols) never accumulate 400+ offscreen SwiftUI views (`ThumbnailCache` continues warming 3.5 screens of images into RAM independently). `Equatable GridContent` avoids rebuilding cards when `keepTopCard` updates `scrollPosition` (keeping SwiftUI and AppKit scroll state 100% synced without bottom-jumps), `LibraryStore` defers `previewLayoutWidth` until `didEndLiveResizeNotification`, and `GridInteractionNSView` creates its `.inVisibleRect` tracking area once. On sudden jumps (maximize/full screen, `>80pt`), `keepTopCard` pins visible indices (`resizeKeepIndices`) and uses `followGlideScroll` retries so separate `contentSize`/`contentOffset` passes never black out the grid. To stay 60–120fps while dragging window edges in huge folders: toolbar button frames live in a non-observed box (zero `MainWindowView` rebuilds per resize frame), `GridContent` uses `.onGeometryChange` instead of a `GeometryReader`, Uniform and Masonry (`MasonryResizePlan`) evaluate height in O(1)/O(cols) and place only built cards without allocating N frames, and Mosaic/Justified share a single `LiveResizeLayoutBox` + cached `trueRatios` between `keepTopCard` and `AssetGalleryLayout`.
- **Arrow keys:** they scroll using layout maths (`computeFrames`), never by asking a card, which may not exist yet.
- **One rearrange per slider drag:** while the slider is held, the grid waits for a ~0.2s pause or the release; it used to rearrange at nearly every mark of one drag. Clicks and ⌘− / ⌘= still rearrange after 55 ms.
- **Rejected: size slider zooms, then settles (v0.5.118).** While held, the grid scaled as one piece and rearranged once on release, like pinching in Photos on iPhone. The owner didn't like it and it was reverted; the slider glides straight to each new arrangement.
- **The top card stays put (owner's choice):** when the window, a side panel or the size slider changes the width or column count, the first card in order showing at the top edge keeps its place, cut off by the same share. `keepTopCard` picks it once per resize (so it can't drift), then scrolls by layout maths: instantly per frame for widths; column changes crossfade (below). Before, the scroll distance stayed the same, so other cards slid into view. Rejected: keeping the selected or middle card (less predictable in Masonry and Mosaic).
- **Also on a new sort or layout:** the same top card is scrolled back into its place. A sort: `noteLayout` remembers the last layout and jumps straight there (the grid fades in, so no glide shows). A layout: `keepTopCard(fromMode:)` runs from `viewMode`'s didSet, so the scroll starts in the same frame and on the same spring as the cards' glide. Moves in Custom sort and new pictures don't scroll.
  - **No bounce (`GridMotion.layoutChange`, critically damped):** the menu, the shortcut, the cards and the scroll all use it. The menu's own springy animation (damping 0.78) used to drive the switch and overshot, so the cards and the scroll bar bounced (v0.5.122).
- **Layout switches glide again (owner's choice, v0.5.150):** glide near, fade far, top card held still, standard ease 0.55s (as in v0.5.139). The owner liked the glide all along; only the page scrolling wildly partway down bothered them, which the steady anchor fixed. Tried instead and dropped (v0.5.141–0.5.149): a plain crossfade (too quick, read as nothing), the whole grid zooming, cards resizing as they faded (popped, then ghostly expanding pictures), one slow dissolve, and Sort's fade-in. The size slider keeps its zoom-and-crossfade. Tried: keeping the page at the same distance down instead of holding the top card (v0.5.151); the owner went back to 0.5.150.
- **Audit of rearranging (2026-12-09, 400 mixed pictures, real layout code).**
  - **Any reflow moves cards far.** After one column step, the cards that stay on screen travel about half a screen on average, even in Uniform; a quarter wrap across more than half the width, and 14–26% move against the general flow.
  - **Gliding every card is what feels chaotic,** not one layout. Desktop apps (Finder, Lightroom, Eagle, Photos' zoom slider) reflow without flying cards, and iPhone Photos scales the grid around the anchor and crossfades.
  - **Mosaic is the most scrambled:** only about 30% of its section breaks survive a column step, because each section's length and cuts are searched afresh for the new size. 8% of paths cross, versus about 0 elsewhere.
  - **Masonry re-deals every card on a column change:** 42% of neighbours are kept, versus 63% for Uniform and Justified. That's inherent, not excess: picture shapes are read once at scan, so nothing else re-deals, and gentler rules ("next column in turn if nearly as short") kept 39–42% with up to 20× more crossing paths. Plain left-to-right dealing kept 11%.
  - **At the top of the page the glide looks great; further down it didn't (owner).** Uniform and Justified rearrange the same amount in both places, so the difference is how the motion is handled: at the top nothing scrolls and the top-left corner stays fixed. Further down, the grid also scrolls and the top card jumped sideways by about 40% of the width. Masonry and Mosaic do get messier further down (neighbours kept 52→42% and 70→53%), because pictures above the screen change shape.
  - **Gliding for size changes (v0.5.129–0.5.135), then dropped for scale-and-crossfade (owner, v0.5.136).** Even tuned, shrinking left a quarter to a third of the screen empty halfway (cards wrapping across rows leave both spots empty), at the top and further down alike. The fixes below still serve layout switches.
  - **Solid-underneath zoom dissolve & Mosaic/Justified unchanged-top-row fix (`CrossfadePlan`, v0.5.200–v0.5.201):** `GridFadeIn` stays at 100% opacity from Frame 0 underneath while `GhostGrid` flattens onto an opaque `bgCanvas` `.compositingGroup()` (with offscreen `ghostReach` cards when shrinking) and dissolves on a smoothstep curve — eliminating the double-fade brightness dip ("flash"), gap bleed, and shrinking bottom-edge pop. When the top anchor row keeps the same width in Mosaic/Justified (`k ≈ 1`) while lower rows resize, `CrossfadePlan` runs a neutral `1×` dissolve instead of snapping.
  - **Fix (v0.5.129), so further down behaves like the top (`glideRearrange`):**
    - **Held card:** the card held in place is the one near the top of the screen that moves sideways least, with its top edge kept. Its sideways move dropped from 28–46% of the width to 5–11%, so the eye has a fixed point like the top-left corner.
    - **Built cards:** every card on screen before or after the glide stays built for the whole glide, decided in the same moment as the change. Building only around the new scroll spot, a frame late, left cards missing at the start and made others pop in.
    - **The shift follows the real scroll (`followGlideScroll`, v0.5.131).** Until the scroll view lands, the shift always equals how far it really moved, and the landing spot is asked for again once the page has adopted its new height (`glideExpectedMaxY`). At large sizes the jump could pass the old page's bottom, which the scroll view refuses until it learns the new height; conversely, when shrinking, burning the single retry on the old `maxOffset`, reading a stale `scrollOffsetY` during rapid consecutive steps, or falling back to card `0` when `candidates` was empty (`new[0] - (old[0] - scroll) = scroll`) clamped the scroll straight to the very bottom of the page (fixed after v0.5.169). v0.5.130 blamed picture loading and the far-card fades, and both symptoms stayed.
    - **Fading cards are copies pinned to the screen (`GhostCards`, v0.5.132).** The real card is hidden in the grid for the glide, and a copy fades out at its old spot or in at its new one, outside the scrolling grid. Nothing glides across the top edge, because at the top of the page nothing comes from above. Before, fading cards were new cards inside the grid, offset against its shift by the amount known when they appeared. Once the shift followed the real scroll, they went out of step, slid in from above and left ghost trails.
    - **Copies without a picture load one at once** (often many when shrinking, from far below), and cards within 60pt of the edge count as on screen. Otherwise copies faded in blank, and edge cards were hidden with no copy (v0.5.133).
    - **A new card shows the picture already in memory from its first frame** (`AssetTileView.init`). It used to start empty, so cards made during a rearrange flashed their grey placeholder.
  - **Layout switches keep about a third of neighbours** (columns versus rows); the owner chose the anchored glide after trying crossfades (above).
  - **Window resizing without a column change keeps everything** (100%).
- **Column changes scale and crossfade (owner's choice, v0.5.136), like iPhone Photos' zoom.** The cards on screen are copied into a layer pinned over the grid (`GhostGrid`, pictures from memory). Underneath, the grid takes the new layout and scroll at once, scaled so the top card matches its copy (`GridFadeIn`). The held card is the one near the top that moves sideways least (as in `glideRearrange`), so the zoom doesn't swing sideways. Both scale around the one point that maps it onto its new spot, while the copy fades out and the grid fades in twice as fast, so the screen never dips. Gliding every card was the main source of chaos (see the audit). To keep scaling instant in multi-thousand-photo folders: per-list layout inputs (`ItemLayoutInputs`) and an 8-entry multi-column layout LRU are cached across steps, Mosaic reuses scratch buffers and pre-warms all 7 column steps into a 16-entry `MosaicCache` off the main thread, Masonry avoids per-item array allocations, and frame 1 of a crossfade mounts only the visible cards + zoom reach (matching `window` in the same transaction) before expanding back to the 3.5-screen scroll buffer once the crossfade ends.
- **Never animate the scroll view (`glideScroll`, v0.5.125).** On a rearrange the scroll view jumps to its final spot at once, the cards are drawn shifted back by the same distance, and that shift glides to zero on the cards' spring. This is the FLIP technique (jump to the end, invert, play), which iPhone Photos clones also use. The shift is driven by a counter that only counts up (`GlideShift`), so it always starts in the same frame as the cards. Setting a shift and clearing it in one moment was sometimes merged into no change and flashed (v0.5.125); clearing it a tick later put the glides a frame out of step and the top card wobbled (v0.5.126). SwiftUI applies a scroll and a content change in separate passes, and an animated scroll runs its own motion beside the cards' spring, so the two drifted apart and the grid and scroll bar wobbled.
  - **Failed:** an animated scroll a frame after the glide (v0.5.121). Then the same animated scroll started in the same event (v0.5.122), which was still bouncy because the curves differ. Then no-bounce springs alone (v0.5.123), which looked worse on the size slider because one big rearrange exposed the mismatch.
- **Closures go stale:** the grid hands closures (reveal, follow, keep-top) to the drag controller once, when it appears, so anything they read from the grid's own properties is frozen at that moment. `layoutFrame` used the frozen column count, so after the size slider moved, closing the viewer and Mosaic − / + scrolled to wrong places (v0.5.115–120). Read changing values from the library inside them.
- **Rejected:** Apple's collection view would have meant rewriting Masonry, dragging and the fade-in.

### Smoothness rules
Cards rebuild whenever something they watch changes. Scroll position (while edge scrolling) and grid width (while a panel slides) change **every frame**. If cards watch those, the grid rebuilds 60–120 times a second.

1. **Cards never watch per-frame values.** Keep them in a separate piece (`GridScroller`), mark them unwatched, or use a settled version (`previewLayoutWidth`).
2. **Cost grows with what's on screen, not folder size.** Never make every picture load, track or rebuild at once. Cache the settled layout (`CachedGridLayout`) and pass precomputed frames into `AssetGalleryLayout` so scrolling half a screen does zero full-folder layout math. Keep `AssetTileView` featherweight and `Equatable`—**zero per-card `NSViewRepresentable`, `.onHover`, `.contextMenu`, or `.onScrollVisibilityChange`**; one single `GridInteractionOverlay` `NSView` handles all clicks, hover, dragging, right-click menus, and HeroZoom frames for the whole grid via the cached frames array.
3. **Don't redo work on every read.** `filteredAssets`, `devices`, and `AssetItem.id` (stored path, avoiding repeated `URL.path` bridging) are cached; never check NAS reachability (`FileManager.fileExists`) on the main thread during rendering or startup, and skip `allAssets`/SQLite rewrites when a refresh finds zero changes.
4. **"Slightly less smooth" is an early warning.** Fix it while it's small.
5. **Every "what to check" for a grid change covers motion:**
   - edge scrolling with a picture in hand
   - sliding both panels
   - the size slider
   - All Assets

## Window and viewer

### Top bar spans the whole window
The Inspector used to squeeze the top bar, so buttons slid out from under the mouse. Its buttons are plain icons that show a box only while active.

### Sources: grouped by device with a collapsible folder tree
Added folders are grouped by physical or network device (e.g. ZimaOS Server, this Mac, external drives) using macOS volume metadata (`StorageDeviceResolver`), persisted on each root so offline NAS shares keep their device grouping and status dot. Clicking a device shows all its assets; clicking a chevron collapses or expands independently. The full nested folder tree is collected during the existing single directory enumerator pass (zero extra NAS round-trips) with folders collapsed by default and expand/collapse state + custom device names persisted locally.

### Library: virtual folders and editable built-in items
Custom folders in Library (`library_folders.json`) are virtual collections referencing asset paths without moving or duplicating originals on the NAS or Mac. They support collapsible nesting, drag-from-grid drops (grid drags expose `[.move, .copy]` within the app so reordering uses `.move` and dropping onto Library folders/Favorites uses `.copy`), right-click "Add to Folder", and built-in items (`All Assets`, `Recent`, `Favorites`) can be renamed, reordered alongside custom folders, and hidden (`Recent`/`Favorites`) with a restore menu on the Library header.

### Traffic lights and full screen (v0.5.88–v0.5.94)
- **Placement:** centered in the 48pt top bar, at x 16/36/56.
- **During resizes:** macOS resets them on every frame. `ChromeTrackingView` corrects them inside the same update.
  - **Failed:** correcting a moment later made them jitter.
- **Full screen:**
  - **During the animation:** hands off, buttons hidden, and the title bar gets its own height back.
  - **When the animation ends:** the buttons are placed while hidden, then faded in.
  - **In full screen:** the interface uses their space.
  - **Failed:** correcting them mid-animation caused jumps, flashes and pictures showing through at the top.

### Viewer (v0.5.75–v0.5.80)
- **Zoom:** an AppKit image view in a magnifying scroll view, like Preview.
  - SwiftUI's pinch gesture missed trackpad pinches and snapped to the corner.
  - Keys zoom by ×1.18, and the slider is logarithmic, so zoom speed feels even.
- **One click on the photo** hides all chrome.
- **The filmstrip** reuses the 560 copies and only builds a ±40 window around the active picture (`scrollTo` on a full `LazyHStack` synchronously laid out every thumbnail from 0..N, stalling Lightbox open for images deep in big folders).

### Viewer zoom (HeroZoom.swift)
- **What:** double-click, Space, Return or "Open Lightbox" zooms any visible card (`share >= 0.05`) to the viewer; closing shrinks it straight back.
- **Unified rule for partially off-screen cards (Option A, Apple Photos style):** once the open glide settles behind the opaque viewer (and whenever stepping left/right), the grid quietly scrolls the current card into full view behind it. Closing never polls or waits: it shrinks immediately into the card's current frame (mid-open Esc reverses into the exact unmoved card; a completely off-screen card scrolls in and fades). `HeroCardGap` clips to the grid viewport so partially cut-off cards never paint over the top bar.
- **How:** one flying copy keyed by a per-flight `flightID` (`.id(hero.flightID)`), reading card frames on demand from the single `GridInteractionOverlay` (`TileFrames`). Opening cancels any in-flight close first, triggers from both `LightboxView.onGeometryChange` and `.onChange(of: pendingHeroOpen?.id)`, and clears `lightboxStageFrame` on `onDisappear`. Full-res 3,200 px loading in `LightboxView` is completely decoupled from zoom (swaps silently onto the hidden `mediaStage` as soon as decoded).
- **Motion & handoff (locked in, v0.5.185–238):** Both `HeroZoomLayer` (`HeroLayerHostView.imageLayer`) and `ZoomableImageScrollView` (`ClickableImageView`) render the exact same `CGImage` directly onto a `CALayer` via the shared `ZoomableImageScrollView.configureLayerFiltering(_:gravity:)` (`minificationFilter = .trilinear`, `magnificationFilter = .linear`, `layerContentsRedrawPolicy = .never`, implicit CA actions disabled), with exact 4-edge Retina pixel snapping (`HeroLayerHostView.layerGeometry`, zero odd-width right/top catch) and GPU edge antialiasing (`allowsEdgeAntialiasing = true`) shared across `imageLayer` and `borderLayer`. Opening mounts `HeroZoomLayer` immediately at the card (`from`) with a sibling `borderLayer` (`2pt` centered selection stroke, `bounds + 2pt`, `cornerRadius + 1pt` matching `AssetTileView`'s `.stroke(lineWidth: 2)` so close landing has zero border nudge) and bottom title scrim (`CATextLayer`) that dissolve smoothly on lift-off (and fade softly back in during the second half of close so landing never pops in 1 frame), and runs a pure GPU render-server `CAAnimationGroup` of critically damped `CASpringAnimation`s (`position`, `bounds`, `cornerRadius`; `response: 0.28s`, `dampingFraction: 1.0`, zero initial velocity, zero bounce, `group.duration = 0.42s` = `99.92%` settled, `< 0.5pt` remaining) with explicit `fromValue`/`toValue`. Mid-flight reversals read live `.presentation()` on `imageLayer`, `borderLayer`, and `titleScrimLayer`; closing always reuses `activeLightboxImage` and ends immediately on grid scroll.
  - **Viewer chrome & single-backdrop rules (locked in via `HeroZoom.ChromeTiming` & `TestMain.swift`, v0.5.223–238):**
    1. **One steady texture in mid-air:** once `heroZoom.isAnimated == true` or `imageLayer.animation(forKey: "heroFlight") != nil`, both `upgradeHeroZoomImage` and `HeroLayerHostView.apply` refuse mid-glide texture swaps so background full-res decodes warm `ThumbnailCache` silently for landing without flashing or re-uploading mid-flight.
    2. **Single GPU-synced opening backdrop (`HeroBackdropLayer` at `zIndex(19.5)`):** runs `backdropFade` (`0 → 1`, `0.18s` ease-out) in the exact same Core Animation commit as `heroFlight` while `LightboxView`'s own single `bgDarkroom` stays `Color.clear` during `isHeroOpening` (clearing bright neighbors swiftly behind peak travel with zero 1–2 frame lag and no double-darkening snap).
    3. **Synced filmstrip + deferred heavy stage:** `LightboxView` mounts `topBar` and `filmstripView` (using `LazyHStack` with `deferDiskLoad: isHeroOpening` so zero disk I/O competes with flight, pre-centered invisibly at `offset(y: 28), opacity(0)`), then launches the filmstrip and nav chevrons on the exact same commit as `HeroZoom`'s lift-off using the identical `.spring(response: 0.28, dampingFraction: 1.0)` so the filmstrip rises and lands at the exact same moment as the expanding image. Heavy `ZoomableImageScrollView` (`isStageReady`) mounts alone at `350ms` (`disablesAnimations = true`, when the spring is `99.5%` settled so visible glide never drops a frame), and O(1) `preloadNeighbors()` runs at `460ms` after landing.
    4. **Never animate `mediaStage` insertion or opacity:** `isStageReady` flips inside `withTransaction(disablesAnimations = true)` with `.transition(.identity)` + `.animation(nil)` on `mediaStage`. Wrapping `mediaStage` in `withAnimation(.easeOut(duration: 0.14))` caused a 2-frame brightness dip when `HeroZoomLayer` unmounted before the fade finished.
    5. **Single continuous `bgDarkroom` surface below `topBar`:** Never duplicate `StudioTheme.bgDarkroom` inside `stageGeo` or behind `topBar`; the transparent filmstrip and stage share one background so close fades uniformly edge-to-edge without uneven top/bottom opacity bands (v0.5.232).
    6. **Staggered top-bar cross-dissolve & crisp close chrome (`HeroZoom.ChromeTiming`):** Outgoing top-bar content (and the pinned sidebar button) fades out in `0.07s` while incoming content waits `0.06s` then fades in over `0.13s`, preventing library/viewer text and icons from colliding mid-fade. On close, nav chevrons (`0.12s`), filmstrip (`40pt` downward glide + `0.18s` fade), and darkroom (`0.24s` ease-out, matched by `HeroBackdropHostView` reversals) all clear cleanly ahead of the spring landing while the card's selection border and title scrim fade softly back in (`0.14s–0.30s`).
- **Failed (v0.5.166–188):** Main-thread SwiftUI `Animatable` resizing an `NSViewRepresentable` every frame dropped frames during Lightbox mount and made aggressive quint ease-out (`0.22, 1, 0.36, 1`) whip outer-column photos sideways; hardcoded 8ms `asyncAfter` raced Frame 0 commit; `spring` + `.removed` added a ~1s invisible tail; `spring` + `.logicallyComplete` on close cut off early and visibly skipped before settling; SwiftUI `Image(.interpolation(.high))` + `.scaleEffect` handing off to `NSImageView` produced a visible sharpness jump even on the exact same 3,200 px bitmap; coupling full-res swaps to `waitForHeroFlightToSettle()` stalled photo display; close-time scroll polling (`attempt(12)`) raced on quick closes; relying only on `LightboxView.onGeometryChange` silently skipped opens when SwiftUI reused a fading-out viewer.
- **Keyboard opens zoom too:** Emil's rule says don't animate keyboard actions, but the owner wants Space to match a click, as Quick Look does.
- **Skipped on purpose:** videos, zoomed/cropped/rotated pictures, and Reduce Motion.

### Sliders (v0.5.91)
- **The two sliders:**
  - Grid size uses SwiftUI's `Slider` (mini, 7 visible marks).
  - Zoom uses `MarkFreeZoomSlider`: an `NSSlider` with 7 marks, whose cell overrides `drawInterior` to draw only the bar and knob.
- **Why:**
  - macOS gives a slider with marks a narrower knob, so a marked slider and an unmarked one can never match by styling.
  - SwiftUI overrides the control size of AppKit views, so `.controlSize(.mini)` is also set on the SwiftUI side.
- **Failed:**
  - styling either slider to match
  - a shared slider
  - overriding only `drawTickMarks`, which still draws the marks

  It took about 7 releases until an offscreen render found both causes.

## Thinking ahead: merging with Atelier

- **Freeform resizes pictures to any size,** so one shared copy system should pick copies by drawn size. Atelier makes one 1,400-pixel PNG; AssetManager makes JPEGs.
- **Transparent PNGs and stickers must stay see-through.** AssetManager now saves PNG copies when real alpha exists and JPEG otherwise.
- **Only load what's visible.** A big board makes this essential.
