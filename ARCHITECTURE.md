# How AssetManager Works

A plain-English map: the main parts, how a picture gets on screen, and **why** things were built this way. Rules for agents are in [AGENTS.md](AGENTS.md), features in [README.md](README.md), and the look in [DESIGN.md](DESIGN.md).

## The big picture

AssetManager browses pictures and videos **where they already are**, on the Mac or on a ZimaOS NAS, like a smarter Finder. It never imports or copies files into a library of its own. What it remembers is kept separately on the Mac.

```
 Your folders (Mac or NAS)          AssetManager                         You
 photos, videos, designs   ──scan──▶ Library list (names, sizes, dates)
                           ──read──▶ Picture copies (previews)  ──────▶  Grid, Inspector
                           ──open──▶ Real file                  ──────▶  Full-screen viewer
```

## The main parts (`AssetManager/Sources/`)

| Part | File | What it does |
|---|---|---|
| Library | `Services/LibraryStore.swift` | The app's memory: folders, files, selection, sort, custom order, scanning. Most parts read from it. |
| Picture copies | `Services/ThumbnailCache.swift` | Makes and stores the smaller copies the app shows. |
| Load queue | `Services/PreviewLoader.swift` | Runs slow reads a few at a time, in lanes. |
| Downloader | `Services/DownloadManager.swift` | `gallery-dl` / `yt-dlp` downloads, filed into the library. |
| Updates | `Services/SparkleUpdater.swift` | Sparkle updates. |
| Main window | `Views/MainWindowView.swift` | Sidebar, top bar, grid, Inspector, Sort menu, keys. |
| Grid | `Views/AssetGridViews.swift` | Masonry/Uniform layout, cards, dragging, edge scrolling, fade-in. The most delicate file. |
| Loading | `Views/LoadingViews.swift` | Loading screen and the slim "preparing previews" bar. |
| Full-screen viewer | `Views/LightboxView.swift` | Zoom, video, filmstrip, zoom slider. |
| Window | `Design/WindowChrome.swift` | Hidden title bar and traffic-light placement. |

**Data on the Mac:**
- `~/Library/Application Support/AssetManager/` holds `library_index.json`, `custom_order.json` and `custom_names.json`.
- Copies are in `~/Library/Caches/com.atelier.AssetManager/Thumbnails/`. macOS may clear them; they're rebuilt when needed.

## How a picture gets on screen

1. **Adding a folder:**
   - A calm loading screen shows one continuous bar: *Scanning folder…*, then *Loading assets…*, then *Preparing previews…*.
   - The app lists the files and reads each one's shape (and each video's real size and length).
   - It makes a small 560-pixel copy of every new picture, so the grid opens fully filled in.
2. **Later refreshes** (a download, a crop or a drive reconnecting) never show the loading screen. New copies are made quietly, with a slim bar at the top of the grid. Refreshes only rescan the affected drive.
3. **Copies are saved on the Mac.** After the first time they load in milliseconds instead of coming over the network.
4. **Full screen opens the real file.**

## Key decisions (and why)

If you want to change one of these, read its "why" first.

### 1. Browse in place, no importing
- **Why:** there's one copy of everything on the NAS, and importing would double storage and drift out of step.
- **Cost:** the app must cope with folders changing and the drive going offline. It watches for drives connecting and disconnecting.

### 2. Picture copies and loading
- **Now:**
  - Each card picks a copy sized for how big it's drawn: 560, 1,024, 1,600 or 2,400 pixels, saved as JPEG at 90%.
  - The 560 copy is made ahead of time. Larger ones are made when a card first needs them.
- **Agreed direction:** two copies per picture, small (about 560) and large (about 1,600), both kept on the Mac permanently, plus the real file in full screen.
  - **Why:** two sizes is what Apple Photos does. Lightroom's many sizes bloat its preview folders, and Bridge's cache-wiping makes browsing slow again. A small copy is about 40 KB.
- **Loading (`PreviewLoader`):**
  - Memory and saved copies are checked immediately. Only reading the original file waits its turn.
  - It waits in one of three lanes: grid 3 at a time (the NAS sweet spot), the picture you opened 2 (so a click never waits behind cards), and background preparation 2.
  - Two screens asking for the same picture share one load.
  - A card that scrolls away stops waiting at once.
  - Cards just off screen only use copies already saved, never trigger new ones.
- **Known gaps:**
  - The Inspector (640) and viewer (1,200 / 1,600 / 1,800) still ask for their own sizes.
  - Old copies are never cleaned up.
  - JPEG loses see-through backgrounds.

### 3. Masonry fills row by row
- **What:** picture 1 goes in column 1, picture 2 in column 2, and so on, like reading a page.
- **Why:** "shortest column first" made faraway pictures swap columns when you dragged one. Rows move predictably.
- **Rejected:** pinning to columns, swapping only two pictures, Trello-style lists.

### 4. Dragging
- **What:** the app draws its own tilted, enlarged copy with a shadow, and the other cards slide aside.
  - There's no landing highlight.
  - Dropping outside the grid flies the copy home. If home has scrolled away, it slides under the grid edge.
- **Dragging out of the window** always copies, never moves. Near the left, right or top edge the picture shrinks into exactly macOS's own drag preview, so the swap is invisible.
- **Why:** the system drag image looked cheap, a highlight looked noisy, and a timed shrink-and-fade created a third thumbnail.
- **Delicate:**
  - Scrolling mid-spring hands over to the real card at once.
  - Edge scrolling pauses, then speeds up.
  - Edge scrolling lives in `GridScroller`, apart from the cards (see Smoothness rules).

### 5. Sort menu and fade-in
- **What:**
  - Alphabetical, Date added, or Custom (remembered per folder). Clicking the active option again flips direction (↓/↑).
  - A new order fades in row by row instead of cards flying. Dragging still springs.
- **Why:** hundreds of cards flying looked chaotic. When the whole order is new, show it fresh (Emil Kowalski's guidance).

### 6. Top bar spans the whole window
- **Why:** the Inspector used to squeeze the top bar, so buttons slid out from under the mouse. Now nothing in it moves.
- **Buttons** are plain icons and show a box only while active.

### 7. Testing and shipping
- See AGENTS.md. In short: the owner tests releases by hand, agents only build, and each release carries one change.

### 8. Only cards near the screen are built (v0.5.65)
- **Problem:** building every card meant thousands of checks per scroll frame in big folders, so scrolling crawled and jittered.
- **Now:**
  - `GridContent` works out every position (cheap maths) but builds only cards within about 1.5 screens.
  - `GridScroller` turns the scroll position into a `GridWindow` that changes every half screen, not every frame.
- **Resizing:** cards are picked from the settled-width layout. While resizing, the live scroll position is scaled by settled ÷ live page height. Without this, cards showed as black gaps.
- **Always built:** the dragged card.
- **Arrow keys** scroll using layout maths, not by asking the card, which may not exist yet. That made scrolling jump.
- **Why not Apple's collection view:** it would mean rewriting Masonry, dragging and fade-in.

### 9. Full-screen viewer (v0.5.75–v0.5.80)
- **Zoom:** an AppKit `NSImageView` in an `NSScrollView` with magnification, like Preview.
  - SwiftUI's `MagnifyGesture` missed trackpad pinches and snapped to the corner.
  - Zoom is multiplicative (×1.18), and the slider is logarithmic, so speed feels even.
- **Total Full Screen:** one click on the photo hides all chrome. Click, Esc or × brings it back.
- **Filmstrip:** reuses the 560 copies and keeps ±30 neighbors in memory.

### 10. Traffic lights and full screen (v0.5.88–v0.5.94)
- **What:** the window buttons sit centered in the 48pt top bar, at x 16/36/56.
- **How:**
  - macOS moves them back on every frame of a resize, so `ChromeTrackingView` listens for that and corrects them in the same update.
  - It used to correct them a moment later, which made them jitter.
- **Full screen:**
  - Hands off during the animation: the buttons are hidden and the title bar gets its own height back, so macOS animates exactly what it expects.
  - Leaving full screen, they're placed while hidden, then faded in.
  - In full screen the interface takes over their space.
- **Why:** correcting mid-animation caused jumps, flashes and pictures showing through at the top.

### 11. Sliders (v0.5.91)
- **What:**
  - Grid size uses SwiftUI `Slider` (mini, 7 visible marks).
  - Zoom uses `MarkFreeZoomSlider`: an `NSSlider` with 7 marks whose cell draws only the bar and knob.
- **Why:**
  - macOS gives sliders with marks a narrower knob, so a marked and an unmarked slider can never match by styling.
  - SwiftUI also overrides the control size of AppKit views inside it, so `.controlSize(.mini)` must be set on the SwiftUI side too.
  - Matching took about 7 releases across two agents until an offscreen render found both causes.

## Smoothness rules

Cards are rebuilt whenever something they watch changes. Some values change on **every frame**: scroll position while edge scrolling, and grid width while a panel slides. If cards watch those, the grid rebuilds 60–120 times a second.

1. **Cards never watch per-frame values.** Keep them in a separate piece (`GridScroller`), mark them unwatched, or use a settled version (`previewLayoutWidth`).
2. **Before adding work per card,** ask whether it depends on anything that changes while scrolling, dragging or resizing. If so, use a settled value.
3. **Check grid changes in motion.** Every "what to check" includes edge scrolling with a picture in hand, sliding both panels, and the size slider.
4. **"Slightly less smooth" is an early warning.** Fix it while it's small.
5. **Cost grows with what's on screen, not folder size.** Never make every picture load, track or rebuild at once. Test in All Assets.
6. **Don't ask a card where it is.** Use `AssetGalleryLayout.computeFrames`.
7. **Don't redo work on every read.** `filteredAssets` and its lookups are cached and rebuilt when `listVersion` changes. Anything new that affects which pictures show, or their order, must bump it.

## Known weak spots

- **Screen sharpness comes from the main screen only** (`NSScreen.main` in the grid). On a second, non-Retina monitor the app loads bigger copies than needed. That wastes memory but looks fine.
- **Background preparation can read a NAS file twice** if a card asks for the same picture at the same moment (different load keys).

## Thinking ahead: merging with Atelier

- **One shared copy system:** a card says how big it's drawn and gets the right copy. Atelier makes one 1,400-pixel PNG; AssetManager makes JPEGs.
- **Freeform resizes pictures to any size,** so copies are chosen by size, not fixed steps.
- **Keep transparency.** Atelier does; AssetManager doesn't yet.
- **Only load what's visible.** A big Freeform board makes this essential.
