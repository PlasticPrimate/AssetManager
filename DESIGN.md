# AssetManager design system: Studio Dark

The Figma source is at https://www.figma.com/design/ma6nSyZ6tA7BBXMHOi1scX. It draws on Cosmos, Are.na, CRL, Linear, Transmit and Impeccable.

## Principles
- **Content is the UI.** Surfaces are true-neutral charcoal, with no blue or warm tint, so photos keep their real colors.
- **Hairlines, not shadows.** Structure comes from 1px borders, never from heavy shadows or cards nested in cards.
- **One of everything.** There's one full-page Download Center instead of stacked popovers, one icon to switch layouts and one size slider.
- **The window is one surface.** The title bar is hidden, and a 48pt top bar holds the traffic lights.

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

## Shapes
- Strict 2-radius system: `6pt` (`radiusCard` / `radiusControl`) for cards, inputs, tooltips, and buttons; `10pt` (`radiusMenu`) for floating menus.

## Settings & Downloads
- Both share the exact `48pt` top bar rhythm (`16pt` horizontal padding, `13.5pt` medium title, `topBarLeadingClearance` when sidebar collapses) and use `StudioSectionHeader` (`12.5pt` uppercase SF Mono + `12pt` icon in `textMuted`, matching sidebar `LIBRARY`/`SOURCES`).
- **Settings:** flat hairline-separated rows directly on `bgCanvas` (zero heavy boxed cards), custom Studio Dark segmented cache limit picker, and a `4pt` hairline storage meter.
- **Downloads:** single-line URL bar with destination picker + condensed `↓` action, all technical options hidden behind a collapsible `Options` disclosure, and a `QUEUE` with `Active` / `Done` tabs, inline `Clear Finished`, and embedded `2pt` progress rules.

## Toolbar
- **Top-right buttons** are bare 30×26 icons, 8pt apart, in both the grid (Layout, Sort, Inspector) and the viewer (Edit, Crop, Inspector).
  - A button shows a box (`bgChip` fill, hairline border) only while it's active: Inspector while open, Layout or Sort while its menu is open, Edit or Crop while on.
  - Layout and Sort have no hover tooltip (the owner's call): the icon says it. Others show a tooltip on hover.
  - Layout and Sort menus stay open after a pick; any click outside closes them, but a click on the other one's button switches straight to it (one click, v0.5.148).
  - The Layout icon is drawn by the app (outlined tiles), shows the current layout, and morphs when it changes. Masonry is three plain columns and Justified three plain rows, so the direction reads at a glance (owner's pick over uneven tiles).
- **Sliders** sit 8pt left of the icons.
  - The grid's size slider shows 7 marks.
  - The viewer's zoom slider shows none, but its knob matches. See ARCHITECTURE "Sliders".
- **Layout and Sort menus** look and move the same: a `bgSurface` fill with a `borderStrong` edge. The active row uses `bgChip`, and a hovered row uses `bgSurfaceHover`.
- **Total Full Screen** (a click on the photo in the viewer) hides everything except a bare × where the Inspector button was.

## Loading
- **Adding a folder** shows the folder name, one thin bar that fills from 0 to 100% without restarting, and a quiet status line in 12pt `textMuted`: *Scanning folder…*, then *Loading assets…*, then *Preparing previews…*. There are no ticking numbers.
- **Background preparation** shows a 2pt line along the top of the grid and a small "Preparing previews · X of Y" pill, which fades when done.
