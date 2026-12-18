# AssetManager design system: Studio Dark

The Figma source is at https://www.figma.com/design/ma6nSyZ6tA7BBXMHOi1scX. It draws on Cosmos, Are.na, CRL, Linear, Transmit and Impeccable.

## Principles
- **Content is the UI.** Surfaces are true-neutral charcoal, with no blue or warm tint, so photos keep their real colors.
- **Hairlines, not shadows.** Structure comes from 1px borders, never from heavy shadows or cards nested in cards.
- **One of everything.** There's one full-page Download Center instead of stacked popovers, one icon to switch layouts and one size slider.
- **The window is one surface.** The title bar is hidden, and a 48pt top bar holds the traffic lights.
- **One shell for every file type.** New formats (PDFs, vectors, video, audio, fonts, etc.) adapt the existing 48pt top bar, sidebar, and Studio Dark chrome instead of spawning separate viewer windows, floating toolbars, or mismatched sub-apps.

## Colors (`StudioTheme.swift`)

| Token | Hex | Role |
|---|---|---|
| `bgDarkroom` | `#0A0A0C` | Full-screen viewer, log drawers |
| `bgCanvas` | `#0E0E10` | Grid and Download Center |
| `bgSidebar` | `#131316` | Sidebar and Inspector |
| `bgSurface` | `#18181C` | Controls, pills, menus |
| `bgSurfaceHover` | `#202026` | Hover and active sidebar row |
| `bgChip` | `#26262E` | Active buttons, key hints |
| `borderHairline` | `#24242B` | Dividers |
| `borderStrong` | `#383842` | Focused inputs, menu borders |
| `textPrimary` | `#F4F4F6` | Titles, active labels |
| `textSecondary` | `#9898A4` | Labels, metadata |
| `textMuted` | `#5F5F6B` | Section labels, counts, hints |
| `accentOnline` | `#34D399` | NAS connected, finished |
| `accentOffline` | `#F59E0B` | NAS disconnected, tool missing |
| `accentDownload` | `#60A5FA` | Download progress |
| `accentError` | `#F87171` | Errors |
| `accentFocus` | `#E8E8EE` | Selection ring |

## Type
- **Interface text** uses SF Pro (Geist in Figma) on a tight 4-step scale: `13.5pt` medium (view & sheet titles), `12.5pt` (sidebar items, menu rows, inputs, controls; `13pt` for top-bar parent breadcrumbs), `11.5pt` (secondary helper copy & small buttons), and `11pt` (card hover scrims & tooltips).
- **Metadata** uses SF Mono with even-width digits on a 2-step scale: `11pt` (paths, stats, speeds, counts) and `10pt` (badges, shortcuts, inspector eyebrows). Sidebar section headers (`LIBRARY`, `SOURCES`) stay uppercase SF Mono (`eyebrow`) in `textMuted` at `12.5pt` to match the sidebar items beneath them while staying visually distinct (owner's preference).

- **Card badges:** animated GIF / WebP / APNG cards add a play mark to the usual format badge (`GIF ▸`, `WEBP ▸`, `APNG ▸`; same badge style); static ones keep the plain `GIF` / `WEBP`. Hovering plays the card in place, with no other chrome.

## Shapes
- Strict 2-radius system: `6pt` (`radiusCard` / `radiusControl`) for cards, inputs, tooltips, and buttons; `10pt` (`radiusMenu`) for floating menus. The only exception is `4pt` for tiny chips, checkboxes, filmstrip thumbnails, and segments nested 2pt inside a 6pt control (so the corners stay concentric).
- **All dropdowns use `StudioDropdown`** (`StudioDropdown.swift`), matching the Layout and Sort menus (`bgSurface` fill, `borderStrong` stroke, `10pt` radius, `0.2s` scale+opacity motion, `bgChip` active row, `bgSurfaceHover` hover row) — never native macOS pop-up menus.

## Spacing (`StudioTheme.swift`, owner-approved v0.5.291)
- Use the named values, never a new one-off number: every regular button, field and dropdown is `controlHeight` 30pt tall (so controls in one row always match); sidebar and Inspector text sits `panelInset` 20pt from the panel edge; Settings and Downloads share one `pageMaxWidth` 780pt column with text `cardRowInset` 18pt inside cards.
- New spacing goes on a 4pt scale (4, 8, 12, 16, 20, 24, 32; 2 for hairline nudges). The grid's 14pt gap is a fixed exception tied to the resize math.
- **Pills come in two sizes:** `pillSmall` 8×2 (counts, file badges) and `pillRegular` 8×4 (chips, tabs, tooltips, crop-bar options). Floating menus keep their rows `menuInset` 4pt from the edge; regular text buttons use 12pt side padding and `controlHeight`.
- **Owner's picks (spacing audit):** Settings and Downloads pages sit 32pt from the sides with 24pt top, bottom and between sections; every menu row has 8pt top/bottom (`menuRowPadding`, one- or two-line) and opens 4pt under its button (`menuGap`); Inspector Properties rows are 8pt apart; the Inspector's small Reveal in Finder / Copy Path buttons are `controlHeight` 30pt like every other button. The viewer's path uses the trail's 7pt gaps around `/`.
- **Sidebar footer:** Trash, Downloads and Settings are bare ~18pt outline icons, 45pt centre to centre (owner's reference, v0.5.292), with the toolbar's box only while that page is open and a 6pt dot for Trash items or running downloads.
- **The rest of the sidebar is the owner's v0.5.290 version, restored on purpose in v0.5.296** after trying a 6pt title gap, an always-on Library arrow column and raised icons. Don't re-apply those without asking.
- **Top-bar trail:** every name (clickable or current) carries the same 5pt hover cushion, so the gaps around `/` are always 7pt and the first name never moves (`BreadcrumbCrumb`, locked by a test).

## Settings & Downloads
- Both keep the main Library/Sources sidebar intact and share a T3 Code–inspired Studio Dark layout on `bgDarkroom` (`#0A0A0C`) with a `48pt` top bar (`13.5pt` medium title + `×` to return to the last library folder), crisp `14pt` medium sans section headings, and ultra-quiet `10pt` hairline-bordered row groups (`#101013` fill, `#1F1F26` stroke, `#1C1C22` internal row dividers).
- **Settings:** two cards — **Preview cache** (combined size cap `StudioDropdown` + `Clear` + `4pt` usage bar + photo count in one row, and `Location` with `Reveal` / `Change…` in the second; small `560 px` grid thumbnails stay invisible background plumbing like Apple Photos/Eagle, never surfaced in Settings) and **Downloads** (`Browser login` `StudioDropdown` + `Downloader tools` with `Update tools`). `Restore defaults` appears when any setting is customized.
- **Downloads:** single-line URL bar with a condensed `↓` button that prompts for the destination folder on each download (defaulting to the last used folder); collapsible `Options` row with `yt-dlp` / `gallery-dl` overrides, always-mounted Format and Quality `StudioDropdown`s (grayed out in place when inapplicable so nothing shifts), optional `Limit` field (dismisses on outside click, Return, or Esc), and `Avoid site blocks`; plus a `Queue` card with `Active` / `Done` tabs, inline `Clear finished`, `6px` status dots, and embedded `2pt` progress rules.

## Toolbar
- **Top-right buttons** are bare 30×26 icons, 8pt apart, in both the grid (Layout, Sort, Inspector) and the viewer (Edit, Crop, Inspector).
  - A button shows a box (`bgChip` fill, hairline border) only while it's active: Inspector while open, Layout or Sort while its menu is open, Edit or Crop while on.
  - Layout and Sort have no hover tooltip (the owner's call): the icon says it. Others show a tooltip on hover.
  - Layout and Sort menus stay open after a pick; any click outside closes them, but a click on the other one's button switches straight to it (one click, v0.5.148).
  - The Layout icon is drawn by the app (outlined tiles), shows the current layout, and morphs when it changes. Masonry is three plain columns and Justified three plain rows, so the direction reads at a glance (owner's pick over uneven tiles).
- **SVG background (viewer, SVGs only):** where Edit and Crop would be, a bare icon cycles checkerboard → light → dark behind the drawing. It never shows a box because it's a switch, not a mode, and the last choice is remembered (default checkerboard). Grid cards keep the normal card color.
- **Sliders** sit 8pt left of the icons.
  - The grid's size slider shows 7 marks.
  - The viewer's zoom slider shows none, but its knob matches. See ARCHITECTURE "Sliders".
- **Layout and Sort menus** look and move the same: a `bgSurface` fill with a `borderStrong` edge. The active row uses `bgChip`, and a hovered row uses `bgSurfaceHover`.
- **Total Full Screen** (a click on the photo in the viewer) hides everything except a bare × where the Inspector button was.

## Loading
- **Adding a folder** shows the folder name, one thin bar that fills from 0 to 100% without restarting, and a quiet status line in 12pt `textMuted`: *Scanning folder…*, then *Loading assets…*, then *Preparing previews…*. There are no ticking numbers.
- **Background preparation** shows a 2pt line along the top of the grid and a small "Preparing previews · X of Y" pill, which fades when done.
