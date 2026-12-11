import SwiftUI

/// Command Line Tools omit SwiftUI's macro plugin (`SwiftUIMacros`), and macOS 27's SDK declares
/// `@State` as a macro. Aliasing the underlying property-wrapper type sidesteps the macro so
/// AssetManager compiles locally with `swift build` in ~5s (and still compiles in Xcode).
typealias ViewState = SwiftUI.State

/// Studio Dark design tokens matching the Figma "AssetManager — Studio Dark" specification.
/// True-neutral charcoal surfaces prevent any color cast on photography and design assets.
enum StudioTheme {
    // Surfaces
    static let bgDarkroom     = Color(hex: 0x0A0A0C)
    static let bgCanvas       = Color(hex: 0x0E0E10)
    static let bgSidebar      = Color(hex: 0x131316)
    static let bgSurface      = Color(hex: 0x18181C)
    static let bgSurfaceHover = Color(hex: 0x202026)
    static let bgChip         = Color(hex: 0x26262E)

    // Hairline Borders
    static let borderHairline = Color(hex: 0x24242B)
    static let borderStrong   = Color(hex: 0x383842)

    // Ink
    static let textPrimary    = Color(hex: 0xF4F4F6)
    static let textSecondary  = Color(hex: 0x9898A4)
    static let textMuted      = Color(hex: 0x5F5F6B)

    // Accents
    static let accentOnline   = Color(hex: 0x34D399)
    static let accentOffline  = Color(hex: 0xF59E0B)
    static let accentDownload = Color(hex: 0x60A5FA)
    static let accentError    = Color(hex: 0xF87171)
    static let accentFocus    = Color(hex: 0xE8E8EE)

    // Radii (strict 2-step system: 6pt cards & controls, 10pt floating menus)
    static let radiusCard: CGFloat    = 6
    static let radiusControl: CGFloat = 6
    static let radiusMenu: CGFloat    = 10

    // Typography helpers (macOS native SF Pro + SF Mono tabular figures)
    // Scale: UI 13.5 (titles) · 12.5 (rows/controls) · 11.5 (secondary/small buttons) · 11 (scrim/tooltips)
    //        Mono 11 (paths/stats/speeds) · 10 (badges/shortcuts/eyebrows) · 12.5 (sidebar section eyebrows)
    static func eyebrow(_ size: CGFloat = 10) -> Font {
        .system(size: size, weight: .medium, design: .monospaced)
    }

    static func mono(_ size: CGFloat = 11, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func ui(_ size: CGFloat = 13, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }
}

/// Shared uppercase SF Mono section header matching the sidebar's `LIBRARY` and `SOURCES` headings.
struct StudioSectionHeader<Trailing: View>: View {
    let title: String
    let icon: String
    var showDivider: Bool = true
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        icon: String,
        showDivider: Bool = true,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.icon = icon
        self.showDivider = showDivider
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(StudioTheme.textMuted)
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(StudioTheme.eyebrow(12.5))
                    .tracking(0.9)
                    .foregroundStyle(StudioTheme.textMuted)
            }

            Spacer(minLength: 12)

            trailing()
        }
        .padding(.bottom, showDivider ? 10 : 0)
        .overlay(alignment: .bottom) {
            if showDivider {
                Rectangle()
                    .fill(StudioTheme.borderHairline)
                    .frame(height: 1)
            }
        }
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
