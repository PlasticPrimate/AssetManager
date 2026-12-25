import AppKit
import SwiftUI

/// Command Line Tools omit SwiftUI's macro plugin (`SwiftUIMacros`), and macOS 27's SDK declares
/// `@State` as a macro. Aliasing the underlying property-wrapper type sidesteps the macro so
/// AssetManager compiles locally with `swift build` in ~5s (and still compiles in Xcode).
typealias ViewState = SwiftUI.State

/// Shared motion curves and Reduce Motion helpers (Emil Kowalski / Apple craft standards).
enum StudioMotion {
    /// Strong ease-out curve `(0.23, 1, 0.32, 1)` for responsive UI entrances, exits, and state changes.
    static func easeOut(duration: Double = 0.16) -> Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    /// Always returns an animation (fading opacity cleanly under Reduce Motion while keeping curve strong otherwise).
    static func opacityOrEaseOut(duration: Double = 0.18, reducedDuration: Double = 0.12) -> Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeOut(duration: reducedDuration)
            : .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    static var shouldReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

/// Subtle pointer-down tactile feedback (`scale(0.97)` on `:active`, 140ms strong ease-out;
/// subtle opacity dim under Reduce Motion so pointer-down still responds without movement).
struct StudioPressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        let reduce = StudioMotion.shouldReduceMotion
        let activeScale = configuration.isPressed && !reduce
        configuration.label
            .scaleEffect(activeScale ? pressedScale : 1.0)
            .opacity(configuration.isPressed && reduce ? 0.8 : 1.0)
            .animation(StudioMotion.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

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

    // Spacing (owner-approved v0.5.291). Use these instead of new one-off numbers so screens can't drift apart.
    static let controlHeight: CGFloat = 30   // every regular button, field and dropdown
    static let panelInset: CGFloat    = 20   // text inset from the edge of the sidebar and Inspector
    static let pageMaxWidth: CGFloat  = 780  // Settings and Downloads content column (shared layout)
    static let cardRowInset: CGFloat  = 18   // text inset inside Settings / Downloads cards
    static let menuInset: CGFloat     = 4    // gap between a floating menu's edge and its rows (Layout, Sort, dropdowns)
    static let menuRowPadding: CGFloat = 8   // top/bottom padding of every menu row, one- or two-line (owner, spacing audit)
    static let menuGap: CGFloat       = 4    // gap between a button and the menu it opens (owner, spacing audit)
    // Pills and badges come in two sizes only (spacing audit, stage 2).
    static let pillSmall   = EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8) // counts and file badges
    static let pillRegular = EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8) // chips, tabs, tooltips, crop-bar options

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

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
