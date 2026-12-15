# AssetManager

A minimal native macOS app (Swift and SwiftUI, macOS 15+) for browsing photos, videos and design references. They stay in your own folders, on the Mac or on a **ZimaOS NAS**. The app adds a built-in **gallery-dl / yt-dlp** download center and **Sparkle** auto-updates.

How it works and why is in [ARCHITECTURE.md](ARCHITECTURE.md). The visual style is in [DESIGN.md](DESIGN.md).

## Features

- **Browse in place.** Add local folders or NAS shares (`/Volumes/...`). Nothing is imported, and the app shows whether each drive is connected.
- **Fast with big folders.** Small previews are made when a folder is added and saved on the Mac. Only the cards on screen are built, so folders of thousands scroll smoothly.
- **Grid:**
  - Uniform, Masonry, Justified or Mosaic layout (make any Mosaic picture smaller or bigger with − and + on its card), a size slider and instant search.
  - Drag to rearrange, with edge scrolling. Dragging out of the window copies the file into other apps.
  - Sort by name, date added, file size, color, or your own arrangement (remembered per folder). Click the active option again to reverse it.
  - Favorites and Recent.
  - Rename, or Move to Trash with Undo. NAS files are renamed inside the app only.
  - Move to Trash hides files in the app and leaves originals in place. Empty Trash verifies whole files, which can take time for large videos. Local files go to macOS Trash. Network files stay protected by default. Turning off NAS read-only allows permanent deletion after confirmation.
  - Files that cannot be verified stay in Trash. For entries from older versions, restore and review the file before moving it to Trash again.
- **Inspector:** size, format, path, Reveal in Finder, Copy Path, source info and a 5-color palette.
- **Full-screen viewer:**
  - Shows the original file, with trackpad zoom and video playback.
  - Arrow keys move between pictures, and a filmstrip runs along the bottom.
  - One click hides everything but the picture.
  - Crop saves a cropped copy.
- **Download Center:**
  - Paste a link and the app picks gallery-dl or yt-dlp for you.
  - It installs the tools itself, with no Homebrew needed.
  - Downloads are staged on the Mac, then copied to the NAS without overwriting anything.
  - It shows real progress and can keep source info.
  - Gentle Speed avoids rate limits.

## Keyboard shortcuts

| Keys | Action |
|---|---|
| `⌘D` | Download Center |
| `⌘K` / `⌘F` / `⌃F` | Search |
| `I` / `⌘I` | Inspector |
| `F` | Favorite / unfavorite |
| `⌘C` | Copy the selected file's path |
| `⌘⇧G` | Next layout (Uniform → Masonry → Justified → Mosaic) |
| `⌘-` / `⌘=` | Smaller / larger cards (zoom out / in when full screen) |
| `⌃-` / `⌃=` / `⌃0` | Zoom out / in / reset, full screen |
| `⌘⇧O` | Add a folder |
| `⌘R` | Refresh |
| `⌘\` | Sidebar |
| `Space` | Open / close full screen |
| `Return` | Open full screen |
| Arrows | Move the selection, or go to the next picture when full screen |
| `Esc` | Close a menu, clear the selection, or leave full screen |

## Build and release (no Xcode needed)

```bash
./scripts/build.sh release                 # -> build/AssetManager.app
RELEASE_NOTES="..." ./scripts/release.sh   # bump, sign, publish a GitHub release and Sparkle update
./scripts/release.sh 0.6.0                 # explicit version
```

- Builds use Command Line Tools and SwiftPM (`Package.swift`, which also opens directly in Xcode if preferred) plus a copy of Sparkle in `Vendor/Sparkle`. That folder isn't in git: `scripts/fetch_sparkle.sh` downloads and verifies it, and the build and release scripts call it.
- The Sparkle signing key is stored outside the repo, in `~/.config/asset-manager/`. A copy is kept as a GitHub Actions secret for the cloud fallback (`.github/workflows/release.yml`).

## Roadmap

- **Done:** local and NAS browsing, two-tier preview caching with PNG transparency and an offline-capable SQLite catalog, Uniform, Masonry, Justified and Mosaic grids, Inspector, full-screen viewer, interactive crop, Download Center, auto-updates.
- **Next:** tags, smart collections and ratings.
- **Later:** on-device auto-tagging, text search inside images, visual similarity, and merging with Atelier's Freeform canvas.
