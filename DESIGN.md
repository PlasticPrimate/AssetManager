# AssetManager — Design System (`Studio Dark`)

**Figma Source:** https://www.figma.com/design/ma6nSyZ6tA7BBXMHOi1scX

## Governing Principles (*Operate* Mode Restraint)
Inspired by **Cosmos**, **Are.na**, **Creative Reference Library (CRL®)**, **Linear**, **Transmit**, and **Impeccable** design craft:

- **Content is the UI:** True-neutral charcoal surfaces with zero blue/warm tint so photography, film stills, and design assets stay 100% color-accurate.
- **Border-Centric Structure:** `1px` architectural hairlines (`#24242B`) instead of heavy drop shadows or nested cards-in-cards.
- **Zero Redundancy:** One calm full-page **Download Center** instead of overlapping popovers and modals; compact single-icon animated **Masonry / Uniform** switcher paired with a minimal thumbnail scale slider.
- **Unified macOS Chrome:** Hidden titlebar with `.ignoresSafeArea(.container, edges: .top)` and `48pt` top bars so content starts cleanly right below the traffic lights.

## Color Tokens (`StudioTheme.swift`)

| Token | Hex | Role |
|---|---|---|
| `bgDarkroom` | `#0A0A0C` | Lightbox darkroom canvas & log drawers |
| `bgCanvas` | `#0E0E10` | Main gallery & Download Center background |
| `bgSidebar` | `#131316` | Sidebar & Inspector surface |
| `bgSurface` | `#18181C` | Toolbar controls, pills, elevated rows |
| `bgSurfaceHover` | `#202026` | Active sidebar row & hover state |
| `bgChip` | `#26262E` | Active toggle chips & keyboard hint badges |
| `borderHairline` | `#24242B` | Primary 1px dividers |
| `borderStrong` | `#383842` | Focused inputs & active overlays |
| `textPrimary` | `#F4F4F6` | Primary titles & active labels |
| `textSecondary` | `#9898A4` | Secondary labels & metadata |
| `textMuted` | `#5F5F6B` | Section eyebrows, counts, hints |
| `accentOnline` | `#34D399` | ZimaOS SMB mounted dot & completed checks |
| `accentOffline` | `#F59E0B` | Unmounted SMB volume / missing CLI tool |
| `accentDownload` | `#60A5FA` | Active transfer progress & indicators |
| `accentError` | `#F87171` | Failed downloads & error messages |
| `accentFocus` | `#E8E8EE` | Monochrome asset selection ring |

## Typography
- **UI Chrome:** Native macOS SF Pro (`Geist` in Figma spec) — `13.5pt` Medium view titles, `12.5pt` sidebar items, `12pt` controls.
- **Technical Metadata:** Monospace tabular figures (`Geist Mono` / SF Mono) — `10pt` tracked uppercase section eyebrows, `10.5–11.5pt` dimensions, file sizes, paths, transfer speeds, and keyboard shortcuts.

## Toolbar Controls
- Top-right controls in both the **Canvas** (Layout, Sort, Inspector) and **Lightbox** (Edit, Crop, Inspector) are **bare icons** (`30×26`, `8pt` spacing). Their box (`bgChip` fill + `borderHairline` stroke, `6pt` radius) shows only while active: Inspector while open, Sort while its menu is open, Edit/Crop while active, and a brief press flash for Layout.
- Both sliders (Canvas thumbnail size with notches, Lightbox logarithmic zoom without notches) sit `8pt` further left (`padding(.trailing, 8)`) for comfortable breathing room beside the icon group.
- Hover shows only the tooltip, with no visual change to the button.
- The Sort menu matches the app's surfaces (`bgSurface` + `borderStrong`, 10pt radius). The active row uses `bgChip`; hovered rows use `bgSurfaceHover`.
- In **Total Full Screen** (single-click photo in Lightbox), all chrome disappears and a bare `×` icon appears in the exact top-right slot where the Info button sat.

## Loading Screen
- Uses **one continuous 0% → 100% progress bar** across all phases (never resets to 0% between steps): indeterminate sweep during *Scanning folder…*, `10%–45%` during *Loading assets…*, and `45%–100%` during *Preparing previews…*.
- Status text is a calm, plain-English phrase (`12pt` UI font, `textMuted`) with **no rolling/ticking numbers**.

## Radii
- `radiusCard` / `radiusControl`: `6pt` for cards and controls.
