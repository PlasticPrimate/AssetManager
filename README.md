# AssetManager

A minimalist, native macOS creative asset manager built in Swift & SwiftUI for managing photos, videos, and design references across **local folders** and **ZimaOS SMB shares**, with a built-in **`gallery-dl`** + **`yt-dlp`** Download Center and **Sparkle 2** auto-updates.

**New here?** Read [ARCHITECTURE.md](ARCHITECTURE.md) for how the app works and why it was built this way.

---

## Features (Current — v0.5.x)

- **Hybrid Storage (Local + ZimaOS SMB):** Mount any local folder or ZimaOS SMB share (`/Volumes/...`) side-by-side with live online/offline volume monitoring and a local disk + memory thumbnail cache so network browsing stays snappy.
- **Studio Dark Gallery:** True-neutral charcoal surfaces (`#0A0A0C` → `#0E0E10` → `#131316`) so photography and design assets stay color-accurate.
  - Switch between **Aspect-Ratio Masonry** and **Uniform Square Grid** with a single animated toolbar icon (`⌘⇧G`).
  - Smooth **thumbnail scale slider** (`⌘-` / `⌘=`) and instant search (`⌘K`).
  - **Drag to rearrange:** pick up a card and drop it anywhere; the grid scrolls when you drag near the top or bottom edge. Drag out of the window to copy the file into other apps.
  - **Sort menu:** Alphabetical, Date added, or Custom (your own drag arrangement, remembered per folder). Click the active option again to flip its direction.
  - **Sharp previews:** each card loads a picture copy sized for how big it is on screen.
- **Collapsible Inspector (`⌘I`):** File dimensions, size, format, SMB/local path, `Reveal in Finder` / `Copy Path`, source attribution, and an auto-extracted 5-swatch **Dominant Color Palette**.
- **Darkroom Lightbox:** Full-window `#0A0A0C` focus viewer with zoomable photos, native `AVKit` video playback, arrow-key navigation, and a bottom filmstrip scrubber.
- **Full-Page Download Center (`⌘D`):**
  - Unified URL composer with automatic **`gallery-dl`** vs. **`yt-dlp`** routing.
  - **Zero-Homebrew Standalone Tool Installer:** Downloads official standalone macOS binaries (`yt-dlp`, `gallery-dl`, Apple Silicon `ffmpeg`) directly into `~/Library/Application Support/AssetManager/bin/`.
  - **Safe SMB Transfer:** Stages downloads locally first, then moves cleanly to your ZimaOS SMB share on completion and auto-ingests into the library.
  - **Real Determinate Progress:** Runs a lightweight 1-item metadata probe for `gallery-dl` albums (e.g., Flickr) to show `X / Total · %` progress bars, live unbuffered logs, **Keep Source Info** (`.info.json`), and **Gentle Speed** (anti-429 pacing + 60s backoff).
- **Sparkle 2 Auto-Updates:** Native **`AssetManager → Check for Updates…`** backed by EdDSA-signed `appcast.xml` releases.

---

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘D` | Open Download Center & focus URL bar |
| `⌘K` / `⌘F` | Focus library search |
| `I` or `⌘I` | Toggle Inspector panel |
| `⌘⇧G` | Toggle Masonry / Uniform grid |
| `⌘-` / `⌘=` | Scale thumbnails smaller / larger |
| `⌘⇧O` | Add Local or ZimaOS SMB folder |
| `⌘R` | Refresh library |
| `⌘\` | Show / hide sidebar |
| `Space` | Open / close the selected picture full screen |
| Arrow keys | Move the selection in the grid (or between pictures full screen) |
| `Esc` | Close the Sort menu, clear the selection, or close full screen |

---

## Building & Releasing Locally (No Xcode Required)

Builds run natively on Apple Silicon using Command Line Tools (`swift build`) and a vendored Sparkle 2 framework (`Vendor/Sparkle`):

```bash
# Build Release app bundle -> build/AssetManager.app
./scripts/build.sh release

# Bump version, build, sign with EdDSA, and publish DMG + ZIP + appcast.xml to GitHub Releases (~10s)
./scripts/release.sh          # patch bump (e.g. 0.3.2 -> 0.3.3)
./scripts/release.sh 0.4.0    # explicit version
```

- **Xcode Project:** [AssetManager.xcodeproj](AssetManager.xcodeproj) is also kept in sync via Xcode’s synchronized folder group if you prefer opening/debugging in Xcode.
- **Sparkle Signing Key:** Stored locally at `~/.config/asset-manager/sparkle_ed25519.key` (`chmod 600`) and mirrored in GitHub Actions Secrets (`SPARKLE_PRIVATE_KEY`) for manual cloud fallback via `.github/workflows/release.yml`.

---

## Roadmap

- **Phases 1–3 (Done):** Hybrid Local/ZimaOS SMB storage, thumbnail caching, Masonry & Uniform gallery, Inspector, Darkroom Lightbox, Full-Page Download Center (`gallery-dl` + `yt-dlp`), Sparkle 2 auto-updates.
- **Phase 4 (Next):** Persistent SQLite index (for offline ZimaOS browsing), hierarchical tags, smart collections, and ratings.
- **Phase 5:** On-device Apple Vision / CoreML auto-tagging, OCR text search, and visual similarity search.
- **Phase 6:** Seamless **Atelier** integration.
