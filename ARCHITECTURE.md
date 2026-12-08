# How AssetManager Works

A plain-English map of the app: what the main parts are, how a picture gets on screen, and **why** things were built the way they are. Read this before changing anything big.

- For what the app does and its shortcuts, see [README.md](README.md).
- For colors, fonts and visual style, see [DESIGN.md](DESIGN.md).

---

## The big picture

AssetManager is a Mac app for browsing pictures and videos. They live in folders you already have, either on your Mac or on a network drive (a ZimaOS NAS).

It never copies or moves your files into a library of its own. You point it at folders and it **browses them where they are**, like a smarter Finder. Everything it remembers about your library is kept separately on your Mac.

```
 Your folders (Mac or NAS)          AssetManager                         You
 ─────────────────────────          ───────────────────────────          ───
 photos, videos, designs   ──scan──▶ Library list (names, sizes, dates)
                           ──read──▶ Picture copies (previews)  ──────▶  Grid, Inspector,
                           ──open──▶ Real file (full screen)    ──────▶  Full-screen viewer
```

---

## The main parts

All code is in `AssetManager/Sources/`.

| Part | File | What it does |
|---|---|---|
| **Library** | `Services/LibraryStore.swift` | The app's memory. It knows your folders and the files in them, what's selected, the sort order, your custom arrangements, and which panels are open. Most other parts read from it. |
| **Picture copies** | `Services/ThumbnailCache.swift` | Makes and stores the smaller copies of pictures that the app shows (see "How a picture gets on screen" below). |
| **Downloader** | `Services/DownloadManager.swift` | Downloads images and videos from web links using the `gallery-dl` and `yt-dlp` tools, then files them into your library. |
| **Updates** | `Services/SparkleUpdater.swift` | Checks for and installs new versions of the app. |
| **File info** | `Models/AssetModels.swift` | The description of a file (name, size, dates, shape) and the sort options. |
| **Main window** | `Views/MainWindowView.swift` | Lays out the window (sidebar, top bar, grid, Inspector), plus the Sort menu, tooltips and keyboard handling. |
| **Grid** | `Views/AssetGridViews.swift` | The picture grid: Masonry and Uniform layouts, the cards, drag-to-rearrange, edge scrolling and the fade-in. The biggest and most delicate file. |
| **Sidebar** | `Views/SidebarView.swift` | Folder list, All / Recent / Favorites, and the Downloads entry. |
| **Inspector** | `Views/InspectorView.swift` | The right-hand panel showing details about the selected file. |
| **Full-screen viewer** | `Views/LightboxView.swift` | The dark full-screen view with zoom, video playback and the strip of small pictures along the bottom. |
| **Download Center** | `Views/DownloaderViews.swift` | The screen for pasting links and watching downloads. |
| **Look and feel** | `Design/StudioTheme.swift`, `Design/WindowChrome.swift` | Colors, fonts and the window's hidden title bar. |

**Where the app keeps its own data on your Mac:**

- `~/Library/Application Support/AssetManager/` holds:
  - the library list (`library_index.json`)
  - your custom arrangements (`custom_order.json`)
  - renamed titles (`custom_names.json`)
- `~/Library/Caches/com.atelier.AssetManager/Thumbnails/` holds the picture copies. macOS may clear this folder when your disk is nearly full. That's harmless: the copies are just rebuilt.

---

## How a picture gets on screen

1. **Scan & upfront previews.** When you add a folder, the app shows a calm loading screen with **one continuous progress bar** and plain-English status labels (no ticking numbers): *Scanning folder…* → *Loading assets…* (10%–45%) → *Preparing previews…* (45%–100%). It lists the files, reads each picture's shape, and makes the small copy (560 pixels) of every new picture right away (keeping the first screenful hot in memory and saving the rest to your Mac's drive) so the grid opens completely filled in and scrolls instantaneously.
2. **Background updates.** On later refreshes (after a download, crop, or drive reconnect), the loading screen never interrupts you: new small copies are made quietly in the background with a slim progress line at the top of the grid. Each copy is only ever made once.
3. **Save the copy.** The copy is kept in memory for speed and saved as a file on your Mac. Next time it loads from your Mac's own drive in milliseconds, instead of fetching from the NAS again.
4. **Full screen** opens the real file, so you see full quality.

---

## Key decisions (and why)

Each entry says what we chose, why, and what we decided against. If you want to change one of these, read its "why" first.

### 1. Browse folders in place, no importing

- **What:** you point the app at your existing folders, and nothing is copied into an app library.
- **Why:** your files live on a NAS and you want one copy of everything. Importing would double the storage and keep the app's files out of step with the real folders.
- **Trade-off:** the app has to handle folders changing behind its back and a network drive going offline, which it does by watching for drives connecting and disconnecting.

### 2. Picture copies (previews)

- **What happened:** at first, every picture had one copy, at most 560 pixels on its longest side. On a Retina screen that's too small for most cards, and tall pictures looked especially soft. No reason was ever written down for that number.
- **Now (v0.5.49):** each card picks a copy sized for how big it is on screen, from 560, 1,024, 1,600 or 2,400 pixels. Large copies are only kept while a card is on screen. Copies are saved at 90% JPEG quality.
- **Agreed direction (not built yet):** simplify to **two copies per picture**:
  - a **small** one (about 560 pixels) for tiny cards and the full-screen strip
  - a **large** one (about 1,600 pixels, JPEG) for everything else
  - the **real file** for full-screen view

  Keep both copies on your Mac permanently, and make the small one as soon as a file is added (when you add a folder, or when a refresh finds new files). **Built (v0.5.67–v0.5.74):** when adding a new folder, all missing small copies are prepared upfront on the loading screen on one continuous progress bar (the owner tested both and strongly prefers one calm wait upfront so the grid opens 100% filled in with instant scrolling, rather than empty boxes popping in). Subsequent background refreshes still use `LibraryStore.prepareSmallCopies` in the background lane (2 at a time) so browsing is never interrupted.
- **Why:**
  - **Two sizes is what Apple Photos does,** and it's the sweet spot. Apps with many sizes, like Lightroom, end up with huge preview folders that users complain about.
  - **Wiping copies to save space makes browsing slow again,** which is the main complaint about Adobe Bridge. A small copy is only about 40 KB, so keeping it permanently is cheap.
  - **Keeping copies on the Mac is the standard fix for slow network drives.** That's also the advice of the digiKam developers.
- **Loading (v0.5.62):** memory and the Mac's saved copies are checked straight away. Only making a new copy from the original file (slow on a NAS) waits its turn, in `PreviewLoader`:
  - **3 at a time for grid cards.** That's the usual sweet spot for network drives; more at once makes each one slower.
  - **A separate lane (2 at a time) for the picture you opened** in full screen or the Inspector, so a click never waits behind a screenful of cards.
  - **Shared loads:** two screens asking for the same picture load it once.
  - **Cancelling:** a card that scrolls away stops waiting at once; its load is dropped if nobody else wants it and it hasn't started.
  - **Only on-screen cards fetch new copies.** Cards built just off screen only use small copies already saved on the Mac, so they're ready when you scroll to them without competing with the ones you're looking at.
- **Space estimate:** about 380 KB per picture for both copies, so roughly 380 MB per 1,000 pictures. Atelier's single PNG copy is about 2–3 MB per picture.
- **Known gaps:**
  - Several parts of the app still ask for their own sizes: the Inspector uses 640 pixels, and the viewer uses 1,200, 1,600 and 1,800. They should move to the shared two.
  - Old sizes are never cleaned up.
  - JPEG can't store see-through backgrounds, so transparent PNGs may show a solid background in the grid. This hasn't been checked yet.

### 3. Masonry fills row by row

- **What:** picture 1 goes in column 1, picture 2 in column 2, and so on, wrapping to the next row like reading a page. If one column ends up much taller, the last picture or two may move to fill the gap at the bottom.
- **Why:** the old method always placed each picture into whichever column was shortest. When you dragged one picture, faraway pictures would swap columns for no visible reason. Filling row by row makes rearranging predictable: things move like rows of text, the way you'd expect.
- **Decided against:**
  - pinning pictures to columns
  - swapping only the two pictures involved
  - Trello-style lists

  All were tried or discussed, and all were more complex and less natural.

### 4. Dragging pictures

- **What:**
  - When you pick up a card, the app draws its own copy of it, slightly tilted, enlarged and with a shadow, which follows your mouse.
  - The other cards slide out of the way.
  - Nothing highlights the spot where it will land.
  - When you let go, the copy springs into its new spot. If you let go somewhere that isn't the grid, like the sidebar or top bar, it flies back home. If its home spot has scrolled out of view (for example after edge scrolling), it flies toward it and slides under the top (or bottom) edge of the grid, like a picture being scrolled away, rather than drawing across the top bar. (A fade-out was tried and rejected.)
  - Dragging out of the window gives a small preview for dropping into other apps. This always copies the file, never moves it. As the pointer nears the window's left, right or top edge, the picture gradually shrinks into exactly the small file preview macOS shows outside (same size, spot and border), so the swap at the edge is invisible. Coming back in, it grows again. The bottom edge is left out because that's where the grid scrolls; there the swap is instant. (A timed shrink-and-fade was tried first and rejected: it created a third in-between thumbnail.)
- **Why:**
  - The system's own drag image shrank the picture and looked cheap. Drawing our own copy matches how Atelier feels.
  - A landing highlight looked noisy.
  - The fly-back is only clipped to the grid when landing in the grid, so it never half-disappears.
- **Delicate parts:**
  - If you scroll while a dropped card is still springing into place, the app hands over to the real card at once. Otherwise the copy would stay stuck to the screen for a moment.
  - Near the top or bottom edge, the grid scrolls smoothly on its own: a short pause, then it speeds up gradually.
  - The same rule applies to the grid's width. It changes on every frame while the sidebar or Inspector slides, so the live width isn't watched by the cards. They use a "settled" width that updates a quarter-second after resizing stops (v0.5.59 fix for sluggish panel animations).
  - Edge scrolling changes the scroll position on every frame. That position is kept in a separate piece (`GridScroller`) from the cards (`GridContent`), so scrolling never rebuilds the cards. Keep it that way: putting per-frame values next to the cards made dragging stutter (v0.5.49–v0.5.54).

### 5. Sort menu and the fade-in

- **What:**
  - The Sort menu has three options: **Alphabetical**, **Date** (when the file was added) and **Custom** (your own drag arrangement, remembered separately for each folder).
  - Clicking the active option again flips its direction, shown by an arrow: ↓ is A→Z or newest first, ↑ is the reverse.
  - The menu stays open while you pick, and closes when you click outside it or press Esc.
  - When the order on screen changes (a new sort or a new folder), the cards don't fly to their new spots. Picks that leave the order as it is, like clicking Custom when it's already on, don't replay the fade. They fade in softly, row by row from the top. Dragging still uses the springy slide.
- **Why:**
  - Hundreds of cards flying across the screen at once looked chaotic and bouncy.
  - Following Emil Kowalski's animation guidance: when the whole order is new, show it fresh rather than moving the old one around.
  - The cards themselves are kept during the fade, so their pictures don't reload.

### 6. Top bar spans the whole window

- **What:** the top bar runs across the full width, including above the Inspector. The Inspector opens underneath it.
- **Why:** before, opening the Inspector squeezed the top bar, so all the buttons slid left and the Inspector button moved out from under your mouse. Now nothing in the top bar moves.
- **Also:** the top-right buttons are plain icons. They show a box only while active: Inspector while it's open, Sort while its menu is open, and a brief flash for Layout.

### 7. How changes are tested and shipped

- The owner tests every change by hand by installing updates. The developer only checks that the app builds (`swift build -c release`); there are no automated visual tests.
- **One change per release,** each with a short "what to check" note, so it's clear which change helped or hurt.
- Releases go out with `./scripts/release.sh`, which publishes a public GitHub release and a Sparkle update.

---

### 8. Only cards near the screen are built (v0.5.65)

- **What happened:** the grid built every card in a folder at once. With thousands (All Assets, or a big NAS folder), every scroll frame checked every card, frames ran long and scrolling crawled and jittered.
- **Now:** `GridContent` still works out every card's position (cheap maths, so the scroll height and Masonry order are unchanged), but only builds cards within about 1½ screens above and below the view. `AssetGalleryLayout` places those at their spots among all the pictures (`builtIndices`).
- **The scroll position isn't watched every frame:** `GridScroller` turns it into a `GridWindow` that only changes every half screen, so the cards are rebuilt then, not on every frame (see Smoothness rules).
- **Resizing (v0.5.68):** cards are picked using the settled-width layout, but while the window or a sidebar is resizing the live cards are bigger or smaller, so they sit further up or down the page. `GridScroller` scales the live scroll position by the ratio of the settled and live page heights (cards scale with the width), and `GridContent` rescales if the settled layout has changed since (`GridWindow.basis`). Without this, cards far down the page showed as black gaps while resizing.
- **Always built:** the dragged card (it runs the drag, including flying home).
- **Arrow keys** scroll using the card's position from the layout maths, not by asking the card, which may only just have been built (v0.5.66; asking the card made the scroll jump now and then).
- **Fade-in:** only plays when you sort or open a folder. Cards built later, as you scroll, just appear (`gridRevealDate`).
- **Why not Apple's collection view?** It would mean rewriting the Masonry layout, dragging and the fade-in. This keeps all of them as they are.

### 9. Full-screen viewer: native AppKit zoom, Total Full Screen & shared filmstrip (v0.5.75–v0.5.80)

- **Zooming (`ZoomableImageScrollView`):** uses a pure GPU layer-backed AppKit `NSImageView` inside `NSScrollView` (`allowsMagnification = true`, centered via `CenteringClipView`), matching macOS Preview.
  - **Why not SwiftUI `MagnifyGesture` or `NSHostingView`?** SwiftUI's `MagnifyGesture` misses macOS trackpad pinch events, swapping between `ZStack` and `ScrollView` at 1.02× snapped to the top-left corner, and wrapping `NSHostingView` inside `NSScrollView` caused a startup hitch on pinch when SwiftUI re-laid out the image. A direct layer-backed `NSImageView` gives 0ms pinch start, cursor-centered 120Hz zoom, and native inertia panning.
  - **Consistent zoom feel:** `⌃+`/`⌃-` and `⌘+`/`⌘-` scale multiplicatively (`×1.18`), and the top-bar zoom slider uses a logarithmic scale (`log2(0.5...4.0)`) so speed feels uniform from 50% to 400%. Slider sync is throttled during live pinch (and skipped in Total Full Screen) so SwiftUI never fights AppKit.
- **Total Full Screen:** single-clicking a photo hides all chrome and expands it edge-to-edge, placing a bare `×` button in the exact top-right slot where the Info icon sat. Clicking the photo again, pressing `Esc`, or clicking `×` returns to normal full-screen view.
- **Filmstrip:** reuses the already-preloaded `560px` copies synchronously on Frame 0 and warms ±30 neighbors in RAM, with full `68pt`-tall hit targets so clicking anywhere on the strip selects that photo immediately.
- **Videos:** `scanRoots` reads real video pixel dimensions (applying `preferredTransform` so vertical/rotated MP4s render tall) and duration via `AVURLAsset`.

---

## Smoothness rules

The cards are rebuilt whenever something they watch changes. A few values change on **every frame** (scroll position while edge scrolling, grid width while the sidebar or Inspector slides). If the cards watch those, the whole grid is rebuilt 60–120 times a second and animations stutter. This crept in gradually from v0.5.49 to v0.5.58 as each card did a little more work.

1. **Never let the cards watch a value that changes every frame.** Keep it in a separate piece (like `GridScroller` for the scroll position), mark it as not watched, or give the cards a "settled" version that only updates after movement stops (like `previewLayoutWidth`).
2. **Before adding work to each card, ask:** does this depend on anything that changes while scrolling, dragging, resizing or animating? If yes, base it on a settled value.
3. **Check grid changes in motion, not just on a still screen.** Every "what to check" note for a grid change should include edge scrolling with a picture in hand, sliding the sidebar and Inspector, and moving the size slider.
4. **Treat "slightly less smooth" as an early warning.** It's usually this pattern starting, and it's easiest to fix while small.
5. **Cost must grow with what's on screen, not with the size of the folder.** Anything done per card (watching, tracking, loading) is multiplied by every card that exists. Only cards near the screen are built (decision 8); keep it that way, and never make every picture in a folder load, track or rebuild at once. Test changes in a folder of thousands, such as All Assets, not just a small one.
6. **Don't ask a card where it is.** Cards come and go as you scroll. Positions come from `AssetGalleryLayout.computeFrames`, the same maths the layout uses.
7. **Don't redo the same work on every read.** The sorted, filtered picture list (`filteredAssets`) and the ID and per-drive count lookups are saved in `LibraryStore` and rebuilt only when one of their inputs changes: each input bumps a change counter. If you add something new that affects which pictures show or their order, bump `listVersion` when it changes, and read it in the `filteredAssets` getter.

---

## Known weak spots

- **Video sizes aren't read during the scan,** so every video card is wide (16:9) and tall phone videos are cropped. Planned: read each video's shape and length while scanning.
- **Screen sharpness is read from the main screen only.** On a second, non-Retina monitor the app loads larger copies than it needs. That wastes memory but doesn't look worse.

---

## Thinking ahead: merging with Atelier

The long-term plan is to bring AssetManager and Atelier, including Atelier's Freeform canvas, together. Keep these in mind:

- **Use one shared way of making picture copies.** A card just says how big it's being drawn and gets the right copy back. Atelier currently makes a single 1,400-pixel PNG copy when a file is added. AssetManager makes JPEG copies when they're first seen. These should become one system.
- **Freeform lets you make pictures any size,** not just a few grid sizes, which is why the copy has to be chosen by size rather than fixed.
- **Keep see-through backgrounds see-through.** Atelier does, AssetManager may not.
- **Only load pictures you can see.** A big Freeform board makes this essential.
