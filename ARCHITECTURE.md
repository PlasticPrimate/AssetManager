# How AssetManager Works

The main parts, how a picture gets on screen, and **why** things were built this way. Rules for agents are in [AGENTS.md](AGENTS.md), and open work is in [HANDOFF.md](HANDOFF.md).

## The big picture

AssetManager browses pictures and videos **where they already are**, on the Mac or a ZimaOS NAS, like a smarter Finder.

- **Nothing is imported.** There's one copy of everything on the NAS, and a library would double storage and drift out of step.
- **The cost:** the app has to cope with folders changing and the drive going offline. It watches for drives connecting.

## The main parts (`AssetManager/Sources/`)

| File | What it does |
|---|---|
| `Services/LibraryStore.swift` | The app's memory: folders, files, selection, sort, custom order, scanning. |
| `Services/ThumbnailCache.swift` | Makes and stores picture copies. |
| `Services/PreviewLoader.swift` | Runs slow reads a few at a time, in lanes. |
| `Services/DownloadManager.swift` | `gallery-dl` / `yt-dlp` downloads. Copies files in; never overwrites. |
| `Views/MainWindowView.swift` | Window layout, top bar, Sort menu, keys. |
| `Views/AssetGridViews.swift` | Grid layout, cards, dragging, edge scrolling, fade-in. The most delicate file. |
| `Views/LoadingViews.swift` | Loading screen and the "preparing previews" bar. |
| `Views/LightboxView.swift` | Full-screen viewer: zoom, video, filmstrip. |
| `Design/WindowChrome.swift` | Hidden title bar and traffic lights. |

The app's own data lives in `~/Library/Application Support/AssetManager/`. Picture copies live in `~/Library/Caches/com.atelier.AssetManager/Thumbnails/`; macOS may clear them, and they're rebuilt when needed.

## Picture copies and loading

- **Adding a folder:**
  - The loading screen lists the files and reads each one's shape, including each video's real size and length.
  - It makes a 560-pixel copy of every picture, so the grid opens fully filled in.
- **Later refreshes** (after a download, a crop or a drive reconnecting) do the same quietly, with a slim bar over the grid. Only the affected drive is rescanned.
- **Card sizes:** each card uses a copy sized for how big it's drawn: 560, 1,024, 1,600 or 2,400 pixels, as JPEG. Copies are saved on the Mac, so after the first time they load in milliseconds.
- **Full screen** opens the real file.
- **Agreed direction:** two copies only, small (about 560) and large (about 1,600), kept permanently.
  - This is what Apple Photos does.
  - Lightroom's many sizes bloat its preview folder. Bridge wipes its cache, and browsing gets slow again.
- **`PreviewLoader`:**
  - Memory and saved copies are checked at once. Only reading the original waits, in lanes:
    - **Grid:** 3 at a time, the sweet spot for a NAS.
    - **The opened picture:** 2, so a click never waits behind cards.
    - **Background preparation:** 2.
  - When two screens ask for the same picture, it's loaded once.
  - A card that scrolls away stops waiting.
  - Cards just off screen only use copies that are already saved.

## Grid

### Masonry: shortest column first, columns remembered in Custom sort
Each picture goes into the column that currently ends highest, like Pinterest and Eagle. In Custom sort, the first move remembers every picture's column (per view and column count, `column_memory.json`): the moved picture joins its target's column, and nothing else changes column. New pictures go in the shortest column; another column count deals out afresh; View › Tidy Columns forgets the memory.
- **Why:** row by row let columns drift apart, so side-by-side pictures were 15+ places apart in the order and a one-spot move sent pictures across the screen jumping columns (v0.5.103). Shortest column first alone fixed that but reshuffled whole columns after every move (v0.5.104). Remembering columns (like Trello lists) keeps a move to the two columns involved; columns can drift uneven, hence Tidy Columns.
- **Full circle:** remembered columns is close to where the project started. The owner first disliked the uneven columns, then, after trying the reflowing layouts, preferred them to pictures jumping columns. Don't switch Masonry to a reflowing order again without asking the owner.
- **Rejected:** row by row with a bottom tidy-up; swapping only two pictures.

### Justified (`FreeSizeLayouts.swift`)
Rows fill the width exactly, every picture whole at its true shape, one height per row (Flickr, Google Photos). Pictures join a row while that brings its height closer to the target (0.85 × a column's width, so the size slider still works); the last row isn't stretched. A drop reflows along rows like text, which Masonry can't do.

### Mosaic (`FreeSizeLayouts.swift`)
Every picture whole, sized by real pixel size (compared within the folder on a log scale, 5th–95th percentile, about 3× from smallest to biggest), interlocking with no gaps.
- **Variety:** the owner wants fewer cards at the typical size (not a wider range). Each picture is nudged a fixed step bigger or smaller, from a seed made of its date added and file size (a rename keeps both), so cards within 20% of the typical size fell from 40% to ~27% and same-camera photos differ. Spreading by rank, small random variations and stretching away from the middle each left ~35%.
- **How:** a slicing tree (HP's BRIC collages). Each section of 5–10 pictures is the full width, cut side-by-side or top-to-bottom until each picture has a slice, so there are never gaps. About 80 random cut patterns per length; the closest to target sizes wins. Seeded, so the same pictures always give the same layout. Choosing cuts takes ~0.1 s per 3,000 pictures, so it's cached per picture set and column count; a new width is instant.
- **Endless width:** SwiftUI sometimes asks the grid about an endless width; Mosaic turned it into a whole number and crashed (v0.5.99). It now answers for a normal width instead. Any new layout must handle that question.
- **Resizing (any picture's bottom-right corner, like a window; a two-line grip shows on hover):** sizes are saved per view in `mosaic_sizes.json` (Reset Size, View › Reset Picture Sizes). While dragging, the grid holds still and only the picture grows from its top-left corner, snapped to sizes that fit, drawn above its neighbours. On release the grid re-cuts once and scrolls by however far the picture moved up or down, so it keeps its height on screen and only slides sideways. Sections stay as grouped from pixel sizes; only the picture's own section re-cuts, optionally joined with the one before and/or after. When a drag starts, every size the picture can take is worked out once (steps of 12%+, ~10 ms; none beyond 4.5×, after an icon reached 10×) and the drag takes a size only once the pointer reaches it (0.2 ms); snapping to the nearest leapt ahead of the pointer ("boom"). Each step first looks for a size within 20% before any bigger one. Cuts that keep the picture near its old left edge are preferred. Neighbours stay between half and 1.8× their size. Some pictures still have gaps of 2× or more between sizes: allowing neighbours 0.4–2.5× closed them to ~1.3× but ballooned neighbours again; letting neighbours only shrink further didn't help.
- **Resize lessons:** solving each drag step on its own gave coarse steps, jumps on release, shrinking while dragging outward, and ×4 smaller than ×3; an icon was once blown up to full width. The fixed list of sizes cures all of these. v0.5.108 only let the *selected* picture's corner resize (marked by a white dot), so the owner pressed other corners and moved pictures instead.
- **Can't grow in place:** pinning the resized picture's top-left corner (so it stays under the pointer) left 15 of 20 test pictures unable to grow at all; preferring the nearest spot still moved most 400–1,300 pt. With no gaps and whole pictures, each picture's spot is set by its neighbours' shapes, so a resize re-cut can always move it. Re-cutting live (v0.5.108–109) made it jump about under the pointer; hence the still grid while dragging. Preferring the old left edge only kept a few more in place: a big picture near the right edge has to move left.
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
- **A new order fades in row by row** instead of cards flying, which looked chaotic with hundreds of cards (Emil Kowalski's guidance).

### Only cards near the screen are built (v0.5.65)
- **Why:** building every card made scrolling crawl and jitter in big folders.
- **Building:** every position is worked out with cheap maths, but only cards within about 1.5 screens are built.
  - `GridScroller` turns the scroll position into a `GridWindow` that changes every half screen.
  - The dragged card is always built.
- **Resizing:** cards are picked from the settled-width layout, with the live scroll position scaled by settled ÷ live page height. Without this, cards showed as black gaps.
- **Arrow keys:** they scroll using layout maths (`computeFrames`), never by asking a card, which may not exist yet.
- **Rejected:** Apple's collection view would have meant rewriting Masonry, dragging and the fade-in.

### Smoothness rules
Cards rebuild whenever something they watch changes. Scroll position (while edge scrolling) and grid width (while a panel slides) change **every frame**. If cards watch those, the grid rebuilds 60–120 times a second.

1. **Cards never watch per-frame values.** Keep them in a separate piece (`GridScroller`), mark them unwatched, or use a settled version (`previewLayoutWidth`).
2. **Cost grows with what's on screen, not folder size.** Never make every picture load, track or rebuild at once.
3. **Don't redo work on every read.** `filteredAssets` is cached, so anything that changes which pictures show, or their order, must bump `listVersion`.
4. **"Slightly less smooth" is an early warning.** Fix it while it's small.
5. **Every "what to check" for a grid change covers motion:**
   - edge scrolling with a picture in hand
   - sliding both panels
   - the size slider
   - All Assets

## Window and viewer

### Top bar spans the whole window
The Inspector used to squeeze the top bar, so buttons slid out from under the mouse. Its buttons are plain icons that show a box only while active.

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
- **The filmstrip** reuses the 560 copies.

### Viewer zoom (HeroZoom.swift, on trial)
- **What:** double-click, Space, Return or "Open Lightbox" zooms the picture out of its card; closing shrinks it back if the card is on screen, otherwise fades.
- **How:** one flying copy on its own layer; the viewer's picture hides and a blank patch covers the card while it flies, so there's never a double. The landing spot comes from `HeroZoom.fittedRect`, which must match `mediaStage`'s margins.
- **Why no per-card tracking:** a card's position is read from its click view only at open/close (`TileFrames`), per the smoothness rules.
- **Smoothness:** the copy is drawn once at viewer size and only scaled, moved and cropped. Resizing it every frame, and hiding the card through card state (every card rebuilt as the zoom began), were the likely causes of the first version feeling less smooth.
- **Motion (Emil Kowalski's animate skill, saved in `~/Reference/Design/emil-skills`):** a no-bounce 0.32s spring so a close mid-flight turns around smoothly; backdrop fades 0.25s with a strong ease-out.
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
- **Transparent PNGs and stickers must stay see-through.** AssetManager's JPEG copies don't do this yet.
- **Only load what's visible.** A big board makes this essential.
