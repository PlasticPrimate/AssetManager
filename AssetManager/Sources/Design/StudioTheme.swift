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

/// Shared Studio Dark toolbar slider used identically in both the Canvas top bar and Lightbox top bar.
/// Supports optional discrete step ticks (grid columns) and instant double-click reset (Lightbox 100%).
struct StudioSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var showTicks: Bool = false
    var onEditingChanged: ((Bool) -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil

    @ViewState private var isDragging: Bool = false
    @ViewState private var lastClickTime: TimeInterval = 0

    private var fraction: CGFloat {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return CGFloat(min(1, max(0, (value - range.lowerBound) / span)))
    }

    private var tickCount: Int {
        guard showTicks, let step, step > 0 else { return 0 }
        let span = range.upperBound - range.lowerBound
        return Int((span / step).rounded()) + 1
    }

    var body: some View {
        GeometryReader { geo in
            let thumbSize: CGFloat = 11
            let usableW = max(1, geo.size.width - thumbSize)
            let thumbX = thumbSize / 2 + usableW * fraction

            ZStack(alignment: .leading) {
                // Optional subtle step tick marks (Grid slider only)
                if tickCount > 1 {
                    ForEach(0..<tickCount, id: \.self) { i in
                        let t = CGFloat(i) / CGFloat(tickCount - 1)
                        Rectangle()
                            .fill(Color.white.opacity(0.22))
                            .frame(width: 1, height: 4)
                            .position(x: thumbSize / 2 + usableW * t, y: geo.size.height / 2 + 6)
                    }
                }

                // Unfilled track
                Capsule()
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 3)

                // Filled track
                Capsule()
                    .fill(StudioTheme.textSecondary)
                    .frame(width: max(thumbSize / 2, thumbX), height: 3)

                // Crisp monochrome circular thumb
                Circle()
                    .fill(StudioTheme.accentFocus)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onEditingChanged?(true)
                        }
                        let rawT = min(1, max(0, (gesture.location.x - thumbSize / 2) / usableW))
                        var next = range.lowerBound + Double(rawT) * (range.upperBound - range.lowerBound)
                        if let step, step > 0 {
                            next = (next / step).rounded() * step
                            next = min(range.upperBound, max(range.lowerBound, next))
                        }
                        if value != next {
                            value = next
                        }
                    }
                    .onEnded { gesture in
                        isDragging = false
                        onEditingChanged?(false)
                        if hypot(gesture.translation.width, gesture.translation.height) < 3 {
                            let now = ProcessInfo.processInfo.systemUptime
                            if now - lastClickTime <= NSEvent.doubleClickInterval {
                                lastClickTime = 0
                                onDoubleClick?()
                            } else {
                                lastClickTime = now
                            }
                        }
                    }
            )
        }
        .frame(width: 88, height: 26)
    }
}
