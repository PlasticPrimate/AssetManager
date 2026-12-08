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

    // Radii
    static let radiusCard: CGFloat    = 6
    static let radiusControl: CGFloat = 6

    // Typography helpers (macOS native SF Pro + SF Mono tabular figures)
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

/// The app's one slider, used by both the grid's size control and the Lightbox's zoom, so they look
/// identical (same knob, bar, colour and size). It's the native Mac slider (`NSSlider`, mini size).
///
/// - `tickCount`: shows that many size marks below the bar and snaps to them (the grid's size control).
///   The marks hang below without moving the bar, so the bar and knob sit exactly where they do on a
///   slider without marks.
/// - `onDoubleClick`: e.g. reset the zoom to 100%.
struct StudioSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var tickCount: Int = 0
    var onEditingChanged: ((Bool) -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil

    /// Shared width, so both sliders match.
    static let width: CGFloat = 88

    var body: some View {
        let plainHeight = NativeSlider.height(tickCount: 0)
        let height = NativeSlider.height(tickCount: tickCount)
        NativeSlider(
            value: $value,
            range: range,
            tickCount: tickCount,
            onEditingChanged: onEditingChanged,
            onDoubleClick: onDoubleClick
        )
        .frame(width: Self.width, height: height)
        // Lay out as tall as a slider without marks, bar at the same spot; the marks hang below.
        .frame(width: Self.width, height: plainHeight, alignment: .top)
    }
}

private struct NativeSlider: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let tickCount: Int
    var onEditingChanged: ((Bool) -> Void)?
    var onDoubleClick: (() -> Void)?

    /// Natural height of a mini slider, with or without marks.
    @MainActor static func height(tickCount: Int) -> CGFloat {
        if let cached = heights[tickCount > 0] { return cached }
        let probe = NSSlider()
        configure(probe, tickCount: tickCount)
        let h = probe.intrinsicContentSize.height
        heights[tickCount > 0] = h
        return h
    }
    @MainActor private static var heights: [Bool: CGFloat] = [:]

    @MainActor private static func configure(_ slider: NSSlider, tickCount: Int) {
        slider.controlSize = .mini
        slider.isContinuous = true
        slider.trackFillColor = NSColor(StudioTheme.textSecondary)
        slider.numberOfTickMarks = tickCount
        slider.tickMarkPosition = .below
        slider.allowsTickMarkValuesOnly = tickCount > 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(value: $value, onEditingChanged: onEditingChanged, onDoubleClick: onDoubleClick)
    }

    func makeNSView(context: Context) -> DoubleClickNSSlider {
        let slider = DoubleClickNSSlider()
        Self.configure(slider, tickCount: tickCount)
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.valueChanged(_:))
        slider.onDoubleClick = onDoubleClick == nil ? nil : { context.coordinator.onDoubleClick?() }
        return slider
    }

    func updateNSView(_ slider: DoubleClickNSSlider, context: Context) {
        context.coordinator.value = $value
        context.coordinator.onEditingChanged = onEditingChanged
        context.coordinator.onDoubleClick = onDoubleClick
        if (onDoubleClick == nil) != (slider.onDoubleClick == nil) {
            slider.onDoubleClick = onDoubleClick == nil ? nil : { context.coordinator.onDoubleClick?() }
        }
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        if slider.numberOfTickMarks != tickCount {
            Self.configure(slider, tickCount: tickCount)
        }
        if abs(slider.doubleValue - value) > 0.001 {
            slider.doubleValue = value
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Double>
        var onEditingChanged: ((Bool) -> Void)?
        var onDoubleClick: (() -> Void)?
        private var isTracking = false

        init(
            value: Binding<Double>,
            onEditingChanged: ((Bool) -> Void)?,
            onDoubleClick: (() -> Void)?
        ) {
            self.value = value
            self.onEditingChanged = onEditingChanged
            self.onDoubleClick = onDoubleClick
        }

        @objc func valueChanged(_ sender: NSSlider) {
            if abs(value.wrappedValue - sender.doubleValue) > 0.0001 {
                value.wrappedValue = sender.doubleValue
            }
            let eventType = NSApp.currentEvent?.type
            if eventType == .leftMouseDown || eventType == .leftMouseDragged {
                if !isTracking {
                    isTracking = true
                    onEditingChanged?(true)
                }
            } else if eventType == .leftMouseUp {
                if isTracking {
                    isTracking = false
                    onEditingChanged?(false)
                }
            }
        }
    }

    final class DoubleClickNSSlider: NSSlider {
        var onDoubleClick: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            // Only sliders given a double-click action treat a double-click specially.
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
                return
            }
            super.mouseDown(with: event)
        }
    }
}
