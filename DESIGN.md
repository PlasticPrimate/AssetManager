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
- **Interface text** uses SF Pro (Geist in Figma). Titles are 13.5pt medium, top-bar parent labels 13pt, sidebar items 12.5pt, and controls 12pt.
- **Metadata** uses SF Mono with even-width digits for sizes, paths, speeds and shortcuts, at 10.5–11.5pt. Sidebar section headers (`LIBRARY`, `SOURCES`) stay uppercase SF Mono (`eyebrow`) in `textMuted` at 12.5pt to match the sidebar items beneath them while staying visually distinct (owner's preference).

## Shapes
- Cards and controls have a 6pt corner radius. Menus have 10pt.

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
