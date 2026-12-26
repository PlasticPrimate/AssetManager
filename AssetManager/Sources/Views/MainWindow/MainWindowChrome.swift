import AppKit
import SwiftUI

struct NativePaneDivider: NSViewRepresentable {
    let isLeadingPane: Bool
    let currentWidth: () -> CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let defaultWidth: CGFloat
    var maxWidthForWindow: ((CGFloat) -> CGFloat)? = nil
    var onDragStart: (() -> Void)? = nil
    let onResize: (CGFloat) -> Void
    let onEnd: () -> Void

    func makeNSView(context: Context) -> DividerNSView {
        let view = DividerNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: DividerNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: DividerNSView) {
        view.isLeadingPane = isLeadingPane
        view.currentWidth = currentWidth
        view.minWidth = minWidth
        view.maxWidth = maxWidth
        view.defaultWidth = defaultWidth
        view.maxWidthForWindow = maxWidthForWindow
        view.onDragStart = onDragStart
        view.onResize = onResize
        view.onEnd = onEnd
    }

    final class DividerNSView: NSView {
        var isLeadingPane: Bool = true
        var currentWidth: () -> CGFloat = { 240 }
        var minWidth: CGFloat = 190
        var maxWidth: CGFloat = 380
        var defaultWidth: CGFloat = 240
        var maxWidthForWindow: ((CGFloat) -> CGFloat)?
        var onDragStart: (() -> Void)?
        var onResize: (CGFloat) -> Void = { _ in }
        var onEnd: () -> Void = {}

        private var isHovered = false {
            didSet { needsDisplay = true }
        }
        private var isDragging = false {
            didSet { needsDisplay = true }
        }
        private var trackingArea: NSTrackingArea?

        override var mouseDownCanMoveWindow: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseEntered(with event: NSEvent) {
            isHovered = true
        }

        override func mouseExited(with event: NSEvent) {
            isHovered = false
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if isHovered || isDragging {
                NSColor(white: 1.0, alpha: isDragging ? 0.28 : 0.16).setFill()
                let lineX = (bounds.width - 2) / 2
                NSRect(x: lineX, y: 0, width: 2, height: bounds.height).fill()
            }
        }

        private func effectiveMaxWidth() -> CGFloat {
            let windowWidth = window?.contentView?.bounds.width ?? 1440
            let dynamicMax = maxWidthForWindow?(windowWidth) ?? maxWidth
            return max(minWidth, min(maxWidth, dynamicMax))
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onDragStart?()
                let capped = min(max(defaultWidth, minWidth), effectiveMaxWidth())
                onResize(capped)
                onEnd()
                return
            }

            guard let window else { return }
            isDragging = true
            let startScreenX = NSEvent.mouseLocation.x
            let startWidth = currentWidth()
            var didStartDrag = false
            var dragMaxWidth = effectiveMaxWidth()
            NSCursor.resizeLeftRight.set()

            window.trackEvents(
                matching: [.leftMouseDragged, .leftMouseUp],
                timeout: NSEvent.foreverDuration,
                mode: .eventTracking
            ) { dragEvent, stop in
                guard let dragEvent else { return }
                if dragEvent.type == .leftMouseDragged {
                    let currentScreenX = NSEvent.mouseLocation.x
                    let delta = self.isLeadingPane
                        ? (currentScreenX - startScreenX)
                        : (startScreenX - currentScreenX)
                    if !didStartDrag {
                        guard abs(delta) >= 0.5 else { return }
                        didStartDrag = true
                        self.onDragStart?()
                        dragMaxWidth = self.effectiveMaxWidth()
                    }
                    let clamped = min(max(startWidth + delta, self.minWidth), dragMaxWidth)
                    self.onResize(clamped)
                } else if dragEvent.type == .leftMouseUp {
                    self.isDragging = false
                    if didStartDrag {
                        self.onEnd()
                    }
                    stop.pointee = true
                }
            }
        }
    }
}


@MainActor
@Observable
final class StudioTooltipCoordinator {
    static let shared = StudioTooltipCoordinator()

    var presentedID: UUID? = nil
    var isShown: Bool = false

    @ObservationIgnored private var pendingID: UUID?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var lastClosedAt: TimeInterval = 0

    private static let warmWindow: TimeInterval = 0.35

    init() {}

    func hoverEntered(id: UUID) {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        pendingID = id

        if presentedID == id && isShown {
            return
        }

        let isWarm = (presentedID != nil && presentedID != id)
            || (lastClosedAt > 0 && ProcessInfo.processInfo.systemUptime - lastClosedAt <= Self.warmWindow)

        if isWarm {
            openTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled, self.pendingID == id else { return }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    self.presentedID = id
                    self.isShown = true
                }
            }
        } else {
            openTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, self.pendingID == id else { return }
                withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.125, reducedDuration: 0.08)) {
                    self.presentedID = id
                    self.isShown = true
                }
            }
        }
    }

    func hoverExited(id: UUID) {
        if pendingID == id {
            openTask?.cancel()
            openTask = nil
            pendingID = nil
        }

        if let activeID = presentedID, activeID == id || (pendingID == nil && closeTask == nil) {
            scheduleClose(for: activeID)
        }
    }

    func dismissImmediately(id: UUID) {
        if pendingID == id {
            openTask?.cancel()
            openTask = nil
            pendingID = nil
        }
        guard presentedID == id else { return }
        closeTask?.cancel()
        closeTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        lastClosedAt = ProcessInfo.processInfo.systemUptime
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            isShown = false
            presentedID = nil
        }
    }

    private func scheduleClose(for id: UUID) {
        closeTask?.cancel()
        closeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, self.presentedID == id else { return }
            self.lastClosedAt = ProcessInfo.processInfo.systemUptime
            withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.08, reducedDuration: 0.06)) {
                self.isShown = false
            }
            self.cleanupTask?.cancel()
            self.cleanupTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, self.presentedID == id, !self.isShown else { return }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    self.presentedID = nil
                }
            }
        }
    }
}

struct StudioTooltipModifier: ViewModifier {
    let title: String
    let shortcut: String?
    let alignment: HorizontalAlignment
    var isSuppressed: Bool = false

    @ViewState private var tooltipID = UUID()

    func body(content: Content) -> some View {
        let coordinator = StudioTooltipCoordinator.shared
        let topAnchor: UnitPoint = alignment == .leading ? .topLeading : .topTrailing
        let reduce = StudioMotion.shouldReduceMotion

        content
            .simultaneousGesture(TapGesture().onEnded {
                coordinator.dismissImmediately(id: tooltipID)
            })
            .onChange(of: isSuppressed) { _, suppressed in
                if suppressed {
                    coordinator.dismissImmediately(id: tooltipID)
                }
            }
            .onDisappear {
                coordinator.dismissImmediately(id: tooltipID)
            }
            .onHover { hovering in
                if hovering {
                    guard !isSuppressed else { return }
                    coordinator.hoverEntered(id: tooltipID)
                } else {
                    coordinator.hoverExited(id: tooltipID)
                }
            }
            .overlay(alignment: alignment == .leading ? .topLeading : .topTrailing) {
                if coordinator.presentedID == tooltipID && !isSuppressed {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(StudioTheme.ui(11, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        if let shortcut, !shortcut.isEmpty {
                            Text(shortcut)
                                .font(StudioTheme.mono(10, weight: .medium))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(StudioTheme.bgChip, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    .fixedSize()
                    .padding(StudioTheme.pillRegular)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .fill(StudioTheme.bgSurface.opacity(0.98))
                            .overlay(
                                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                    .stroke(StudioTheme.borderStrong, lineWidth: 1)
                            )
                            .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
                    )
                    .scaleEffect((coordinator.isShown || reduce) ? 1.0 : 0.97, anchor: topAnchor)
                    .opacity(coordinator.isShown ? 1.0 : 0.0)
                    .offset(y: 34)
                    .allowsHitTesting(false)
                    .transition(
                        .asymmetric(
                            insertion: reduce
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.97, anchor: topAnchor)),
                            removal: .identity
                        )
                    )
                }
            }
    }
}

extension View {
    func studioTooltip(
        _ title: String,
        shortcut: String? = nil,
        alignment: HorizontalAlignment = .trailing,
        isSuppressed: Bool = false
    ) -> some View {
        modifier(StudioTooltipModifier(title: title, shortcut: shortcut, alignment: alignment, isSuppressed: isSuppressed))
    }
}


struct StudioToastPill: View {
    let toast: ToastNotice
    let onUndo: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let icon = toast.icon {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(toast.isError ? StudioTheme.accentError : StudioTheme.textSecondary)
                    .transition(.opacity)
            }

            Text(toast.message)
                .font(StudioTheme.ui(12.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(.identity)

            if let undoLabel = toast.undoLabel {
                HStack(spacing: 12) {
                    Rectangle()
                        .fill(StudioTheme.borderStrong)
                        .frame(width: 1, height: 12)

                    Button {
                        onUndo()
                    } label: {
                        Text(undoLabel)
                            .font(StudioTheme.ui(12.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(StudioPressButtonStyle())
                    .layoutPriority(1)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .clipShape(Capsule())
        .background(
            Capsule()
                .fill(StudioTheme.bgSurface.opacity(0.96))
                .overlay(
                    Capsule()
                        .stroke(StudioTheme.borderStrong, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 14, y: 6)
        )
        .onTapGesture {
            if toast.undoLabel == nil {
                onDismiss()
            }
        }
    }
}


/// Box behind a toolbar icon: full chip + border while active, subtle surface hover when hovered.
struct ToolbarActiveBox: View {
    let isActive: Bool
    var isHovered: Bool = false

    var body: some View {
        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
            .fill(isActive ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .stroke(isActive ? StudioTheme.borderHairline : Color.clear, lineWidth: 1)
            )
    }
}

/// Consistent Studio Dark toolbar icon button with quiet hover feedback and active box state.
struct StudioToolbarIconButton<Icon: View>: View {
    let isActive: Bool
    var width: CGFloat = 30
    var height: CGFloat = 26
    var idleColor: Color = StudioTheme.textSecondary
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon
    @ViewState private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let effectiveHovered = isEnabled && isHovered
        let foreground = !isEnabled
            ? StudioTheme.textMuted.opacity(0.65)
            : ((isActive || effectiveHovered) ? StudioTheme.textPrimary : idleColor)

        Button(action: action) {
            icon()
                .foregroundStyle(foreground)
                .frame(width: width, height: height)
                .background(ToolbarActiveBox(isActive: isActive, isHovered: effectiveHovered))
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

/// One name in the top-bar trail. Clickable parents and the current (non-clickable) folder share the same
/// hover cushion, so every gap around "/" is identical and the first name never shifts when it becomes a link.
struct BreadcrumbCrumb: View {
    /// Invisible cushion each side of a name (room for the hover highlight).
    static let hoverInset: CGFloat = 5
    /// Visible gap between a name's text and the next "/" or count pill.
    static let textGap: CGFloat = 7
    /// HStack spacing that yields `textGap` once the cushion is counted.
    static let itemSpacing: CGFloat = textGap - hoverInset

    let title: String
    var isCurrent: Bool = false
    var action: (() -> Void)? = nil
    @ViewState private var isHovered = false

    var body: some View {
        if let action {
            Button(action: action) { label }
                .buttonStyle(StudioPressButtonStyle())
                .onHover { isHovered = $0 }
        } else {
            label
        }
    }

    private var label: some View {
        Text(title)
            .font(isCurrent ? StudioTheme.ui(13.5, weight: .medium) : StudioTheme.ui(13))
            .foregroundStyle(isCurrent || isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, Self.hoverInset)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
    }
}

/// App-styled Sort menu: Alphabetical, Date, Color, File Size, Custom. Choosing the active option again flips its direction.
struct SortMenuView: View {
    @Bindable var library: LibraryStore

    var body: some View {
        VStack(spacing: 2) {
            ForEach(SortKind.allCases, id: \.self) { kind in
                SortMenuRow(
                    kind: kind,
                    isActive: library.sortOrder.kind == kind,
                    isReversed: library.sortOrder.isReversed
                ) {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    // The menu stays open after a pick; click outside or press Esc to close it.
                    // No animation here: the grid plays its own fade-in for the new order.
                    library.chooseSort(kind)
                }
            }
        }
        .modifier(ToolbarMenuPanel())
    }
}

/// App-styled Layout menu: Uniform, Masonry, Justified, Mosaic. Looks and moves exactly like the Sort menu.
struct LayoutMenuView: View {
    @Bindable var library: LibraryStore

    var body: some View {
        VStack(spacing: 2) {
            ForEach(GridViewMode.allCases) { mode in
                ToolbarMenuRow(title: mode.label, isActive: library.viewMode == mode) {
                    LayoutGlyph(mode: mode)
                } trailing: {
                    EmptyView()
                } action: {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    // The menu stays open after a pick, like Sort; the grid glides into the new layout.
                    withAnimation(GridMotion.layoutChange) {
                        library.viewMode = mode
                    }
                }
            }
        }
        .modifier(ToolbarMenuPanel())
    }
}

/// The panel both toolbar menus sit in.
struct ToolbarMenuPanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(StudioTheme.menuInset)
            .frame(width: 188)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                            .stroke(StudioTheme.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
            )
    }
}

struct SortMenuRow: View {
    let kind: SortKind
    let isActive: Bool
    let isReversed: Bool
    let action: () -> Void

    var body: some View {
        ToolbarMenuRow(title: kind.title, isActive: isActive) {
            Image(systemName: kind.icon)
                .font(.system(size: 12.5, weight: .medium))
        } trailing: {
            if isActive && kind != .custom {
                // First click ↓ (A→Z, newest first); second click ↑ (Z→A, oldest first).
                Image(systemName: isReversed ? "arrow.up" : "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .contentTransition(.symbolEffect(.replace))
            }
        } action: { action() }
    }
}

/// One row in a toolbar menu: icon, title, and an optional mark on the right.
struct ToolbarMenuRow<Icon: View, Trailing: View>: View {
    let title: String
    let isActive: Bool
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let trailing: () -> Trailing
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon()
                    .frame(width: 18)
                    .foregroundStyle(isActive ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Text(title)
                    .font(StudioTheme.ui(12.5, weight: isActive ? .medium : .regular))
                    .foregroundStyle(isActive ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, StudioTheme.menuRowPadding)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// The Layout icon, drawn as four outlined tiles so it can morph from one layout to the next.
/// Masonry: three plain columns. Justified: three plain rows (the owner's pick, so the direction reads at a
/// glance). Mosaic: big, wide and tall, interlocking. Uniform: 2×2 squares.
struct LayoutGlyph: View {
    let mode: GridViewMode

    private var tiles: [CGRect] {
        switch mode {
        case .masonry:
            // Three columns; the right one is drawn twice so there are always four tiles to morph.
            return [CGRect(x: 0, y: 0, width: 4.4, height: 14), CGRect(x: 5.8, y: 0, width: 4.4, height: 14),
                    CGRect(x: 11.6, y: 0, width: 4.4, height: 14), CGRect(x: 11.6, y: 0, width: 4.4, height: 14)]
        case .mosaic:
            // The wide tile is drawn twice, so Uniform's two bottom squares merge into it.
            return [CGRect(x: 0, y: 0, width: 9.2, height: 8.6), CGRect(x: 0, y: 10, width: 9.2, height: 4),
                    CGRect(x: 0, y: 10, width: 9.2, height: 4), CGRect(x: 10.6, y: 0, width: 4, height: 14)]
        case .justified:
            // Three rows; the bottom one is drawn twice.
            return [CGRect(x: 0, y: 0, width: 16, height: 3.73), CGRect(x: 0, y: 5.13, width: 16, height: 3.73),
                    CGRect(x: 0, y: 10.27, width: 16, height: 3.73), CGRect(x: 0, y: 10.27, width: 16, height: 3.73)]
        case .uniform:
            return [CGRect(x: 0, y: 0, width: 6.6, height: 6.3), CGRect(x: 0, y: 7.7, width: 6.6, height: 6.3),
                    CGRect(x: 8, y: 0, width: 6.6, height: 6.3), CGRect(x: 8, y: 7.7, width: 6.6, height: 6.3)]
        }
    }

    /// Uniform and Mosaic are 14.6 wide; centre them in the 16-wide box the lanes use.
    private var inset: CGFloat { mode == .masonry || mode == .justified ? 0 : 0.7 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<4, id: \.self) { i in
                let t = tiles[i]
                RoundedRectangle(cornerRadius: 1.6)
                    .strokeBorder(lineWidth: 1.25)
                    .frame(width: t.width, height: t.height)
                    .offset(x: t.minX + inset, y: t.minY)
            }
        }
        .frame(width: 16, height: 14, alignment: .topLeading)
        .animation(
            StudioMotion.shouldReduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82),
            value: mode
        )
    }
}
