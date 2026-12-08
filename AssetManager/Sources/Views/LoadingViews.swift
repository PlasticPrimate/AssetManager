import SwiftUI

/// Strong ease-out (from the animation guidance we follow): quick to respond, gentle to settle.
private let calmEaseOut = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.35)

/// Shown in the grid while a newly added folder is scanned: the folder's name, a thin bar and a quiet count.
/// Fades in after a short pause, so a scan that finishes almost at once never flashes it.
struct ScanLoadingView: View {
    let library: LibraryStore
    @ViewState private var isShown = false

    var body: some View {
        let progress = library.scanProgress
        VStack(spacing: 16) {
            Text(library.breadcrumbTitle.current)
                .font(StudioTheme.ui(15, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)

            LoadingBar(fraction: progress.flatMap(Self.fraction))
                .frame(width: 220)

            Text(Self.status(progress))
                .font(StudioTheme.ui(12))
                .foregroundStyle(StudioTheme.textMuted)
                .animation(calmEaseOut, value: progress?.phase)
        }
        .padding(.bottom, 40) // sits slightly above centre, where the eye rests
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.bgCanvas)
        .opacity(isShown ? 1 : 0)
        .task {
            try? await Task.sleep(for: .milliseconds(200))
            withAnimation(calmEaseOut) { isShown = true }
        }
    }

    private static func fraction(_ p: ScanProgress) -> Double? {
        switch p.phase {
        case .finding:
            return nil
        case .reading:
            guard p.total > 0 else { return 0.10 }
            let pct = Double(p.done) / Double(p.total)
            return 0.10 + 0.35 * min(1, max(0, pct))
        case .preparing:
            guard p.total > 0 else { return 0.45 }
            let pct = Double(p.done) / Double(p.total)
            return 0.45 + 0.55 * min(1, max(0, pct))
        }
    }

    private static func status(_ p: ScanProgress?) -> String {
        guard let p else { return " " }
        switch p.phase {
        case .finding:
            return "Scanning folder…"
        case .reading:
            return "Loading assets…"
        case .preparing:
            return "Preparing previews…"
        }
    }
}

/// Thin progress line. With no fraction (total not known yet), a short segment glides across instead.
struct LoadingBar: View {
    let fraction: Double?
    @ViewState private var sweep = false

    var body: some View {
        Capsule()
            .fill(Color.white.opacity(0.08))
            .frame(height: 2)
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    if let fraction {
                        Capsule()
                            .fill(StudioTheme.textPrimary)
                            .frame(width: max(2, geo.size.width * min(1, max(0, fraction))))
                            .animation(calmEaseOut, value: fraction)
                    } else {
                        Capsule()
                            .fill(StudioTheme.textSecondary)
                            .frame(width: geo.size.width * 0.28)
                            .offset(x: sweep ? geo.size.width : -geo.size.width * 0.28)
                            .onAppear {
                                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: false)) {
                                    sweep = true
                                }
                            }
                    }
                }
            }
            .clipShape(Capsule())
    }
}

/// Slim line along the top of the grid while small copies are made for newly added pictures, with a
/// quiet count at the right. You can browse meanwhile; it fades away when done.
struct PreviewPrepBar: View {
    let library: LibraryStore

    var body: some View {
        let prep = library.previewPrep
        VStack(alignment: .trailing, spacing: 6) {
            if let prep, prep.total > 0 {
                let fraction = Double(prep.done) / Double(prep.total)
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .frame(height: 2)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(StudioTheme.textSecondary)
                            .scaleEffect(x: max(0.005, fraction), anchor: .leading)
                            .animation(calmEaseOut, value: fraction)
                    }

                Text("Preparing previews · \(prep.done.formatted()) of \(prep.total.formatted())")
                    .font(StudioTheme.mono(10))
                    .monospacedDigit()
                    .foregroundStyle(StudioTheme.textSecondary)
                    .contentTransition(.numericText())
                    .animation(calmEaseOut, value: prep.done)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(StudioTheme.bgCanvas.opacity(0.88), in: Capsule())
                    .padding(.trailing, 20)
                    .help("Small copies of new pictures are being saved on this Mac, so browsing them is instant from now on.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(calmEaseOut, value: prep == nil)
        .allowsHitTesting(prep != nil)
    }
}
