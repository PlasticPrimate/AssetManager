import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let assetManagerID = UTType(exportedAs: "com.atelier.assetmanager.asset-id", conformingTo: .utf8PlainText)
}

private extension NSPasteboard.PasteboardType {
    static let assetManagerID = NSPasteboard.PasteboardType("com.atelier.assetmanager.asset-id")
}

/// Isolated drag state controller so individual AssetTileViews never re-render when drag hover targets change.
@MainActor
@Observable
final class GridDragController {
    var draggingID: String?
    var sourceFrame: CGRect?
    var targetIndex: Int?
    var targetColumn: Int?
    var landingFrame: CGRect?

    // MARK: Atelier-style lifted tile (drawn by the app, not by the system drag image)
    /// The tile hidden in the grid while its lifted copy is carried.
    var hiddenID: String?
    var liftImage: NSImage?
    var liftSize: CGSize = .zero
    /// Pointer travel since mouse-down, in SwiftUI points (y down). Changes on every mouse move:
    /// only `LiftedTileLayer` reads it, so nothing else re-renders.
    var dragDelta: CGSize = .zero
    var isOutsideWindow = false
    /// When set, the lifted tile glides here (global coordinates) and straightens out.
    var settleTarget: CGRect?
    /// Global origin of the tile when it was picked up.
    private(set) var liftStartOrigin: CGPoint = .zero
    /// Where on the tile it was grabbed (0–1), as a fraction of its size.
    private(set) var liftGrabAnchor: UnitPoint = .center
    /// Size of the small file preview macOS shows once the picture leaves the window.
    private(set) var compactSize: CGSize = CGSize(width: 112, height: 112)

    /// The small "file" preview used outside the window. Shared by the system drag image and the lifted
    /// tile, so the tile can shrink to exactly this before handing over.
    static func compactPreviewSize(tileWidth: CGFloat, aspectRatio: CGFloat) -> CGSize {
        let w = min(124, max(80, tileWidth * 0.48))
        return CGSize(width: w, height: w / max(0.45, min(2.2, aspectRatio)))
    }
    /// Global origin of AssetGalleryLayout, updated on scroll/resize. Not observed.
    @ObservationIgnored var layoutOrigin: CGPoint = .zero
    /// Visible area of the grid (global coordinates), updated on resize. Not observed.
    @ObservationIgnored var gridViewport: CGRect = .zero
    /// While the carried copy glides into its slot it is cut off at the grid's edges, like a real tile.
    var settleClip: CGRect?
    @ObservationIgnored private var didCommit = false
    @ObservationIgnored private var settleToken = UUID()

    /// One shared motion for a drop: the carried tile gliding into its slot and the neighbours sliding over
    /// use the exact same spring, so everything lands on the same frame.
    static let reorderMotion = Animation.spring(response: 0.34, dampingFraction: 0.88)
    static let settleAnimation = reorderMotion
    /// When the real tile reappears under the carried copy (the spring is visually at rest by then).
    static let settleDuration: Double = 0.5

    private(set) var snapshotIDs: [String] = []
    private(set) var snapshotRatios: [CGFloat] = []
    private var snapshotSizes: [CGSize] = []
    private var snapshotSeeds: [UInt64] = []
    /// Masonry: each picture's column when the drag began. A move changes only the moved picture's.
    private var snapshotHints: [Int] = []
    private var snapshotScales: [CGFloat] = []
    private(set) var snapshotFrames: [CGRect] = []
    private var snapshotColumns: Int = 4
    private var snapshotMode: GridViewMode = .masonry
    private var snapshotWidth: CGFloat = 1000
    private var sourceIndex: Int?

    // MARK: Edge scrolling (like Atelier): near the grid's top/bottom edge the grid scrolls, after a short hold.
    /// Scroll offset and its maximum, kept current by the grid. Not observed.
    @ObservationIgnored var scrollOffsetY: CGFloat = 0
    /// Height of the grid laid out at the settled width (see `GridContent`), used to translate the live
    /// scroll position while the width is still changing.
    @ObservationIgnored var settledContentHeight: CGFloat = 0
    @ObservationIgnored var maxScrollOffsetY: CGFloat = 0
    /// Scrolls the grid to a y offset (set by the grid).
    @ObservationIgnored var scrollToY: ((CGFloat) -> Void)?
    /// Mosaic: runs the commit of a corner resize and scrolls along with the picture, so it keeps its
    /// height on screen while the grid re-cuts around it (set by the grid).
    @ObservationIgnored var followMosaicResize: ((String, () -> Void) -> Void)?
    @ObservationIgnored private(set) var grabPoint: CGPoint = .zero
    @ObservationIgnored private var edgeLink: CADisplayLink?
    @ObservationIgnored private var edgeLinkTarget: EdgeScrollLinkTarget?
    @ObservationIgnored private var edgeEnteredAt: TimeInterval?
    @ObservationIgnored private var edgeDirection: CGFloat = 0
    /// Smoothed scroll speed (points per second, signed), eased toward the target each frame.
    @ObservationIgnored private var edgeVelocity: CGFloat = 0

    private static let edgeZone: CGFloat = 56        // points from the grid's top/bottom edge
    private static let edgeHold: TimeInterval = 0.22 // wait before scrolling starts
    private static let edgeRamp: TimeInterval = 0.3  // ease up to full speed
    private static let edgeMaxSpeed: CGFloat = 1100  // points per second at the very edge

    /// Pointer position (global), from where the tile was grabbed plus how far it has travelled.
    private var pointerGlobal: CGPoint {
        CGPoint(x: liftStartOrigin.x + grabPoint.x + dragDelta.width,
                y: liftStartOrigin.y + grabPoint.y + dragDelta.height)
    }

    private func startEdgeScrolling() {
        stopEdgeScrolling()
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        // One step per screen refresh, in step with the display (a plain timer drifts against the
        // refresh and judders). Common run-loop modes: the system drag runs its own tracking loop.
        let target = EdgeScrollLinkTarget { [weak self] dt in self?.edgeScrollTick(dt: dt) }
        let link = window.displayLink(target: target, selector: #selector(EdgeScrollLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        edgeLinkTarget = target
        edgeLink = link
    }

    private func stopEdgeScrolling() {
        edgeLink?.invalidate()
        edgeLink = nil
        edgeLinkTarget = nil
        edgeEnteredAt = nil
        edgeDirection = 0
        edgeVelocity = 0
    }

    private func edgeScrollTick(dt rawDt: CFTimeInterval) {
        guard draggingID != nil, settleTarget == nil, !isOutsideWindow, gridViewport != .zero else {
            edgeEnteredAt = nil
            edgeVelocity = 0
            return
        }
        let p = pointerGlobal
        let vp = gridViewport
        var direction: CGFloat = 0
        var depth: CGFloat = 0
        if p.x >= vp.minX, p.x <= vp.maxX {
            if p.y < vp.minY + Self.edgeZone, scrollOffsetY > 0 {
                direction = -1
                depth = (vp.minY + Self.edgeZone - p.y) / Self.edgeZone
            } else if p.y > vp.maxY - Self.edgeZone, scrollOffsetY < maxScrollOffsetY {
                direction = 1
                depth = (p.y - (vp.maxY - Self.edgeZone)) / Self.edgeZone
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = CGFloat(min(1.0 / 30.0, max(0, rawDt)))
        guard direction != 0 else {
            edgeEnteredAt = nil
            edgeDirection = 0
            edgeVelocity = 0
            return
        }
        if edgeDirection != direction || edgeEnteredAt == nil {
            edgeDirection = direction
            edgeEnteredAt = now
            edgeVelocity = 0
            return
        }
        let elapsed = now - (edgeEnteredAt ?? now)
        guard elapsed >= Self.edgeHold else { return }

        let ramp = min(1, (elapsed - Self.edgeHold) / Self.edgeRamp)
        let easedRamp = CGFloat(ramp * ramp * (3 - 2 * ramp))
        let d = min(1, max(0, depth))
        let targetVelocity = direction * Self.edgeMaxSpeed * (0.15 + 0.85 * d * d) * easedRamp
        // Ease toward the target speed so small pointer wobbles don't make the scroll lurch.
        edgeVelocity += (targetVelocity - edgeVelocity) * min(1, dt * 12)

        let next = min(maxScrollOffsetY, max(0, scrollOffsetY + edgeVelocity * dt))
        guard abs(next - scrollOffsetY) > 0.01 else { return }
        let moved = next - scrollOffsetY
        scrollOffsetY = next
        scrollToY?(next)
        // The grid moved under a still pointer: keep the drop target current.
        updateDrop(at: CGPoint(x: p.x - layoutOrigin.x, y: p.y - layoutOrigin.y + moved))
    }

    func beginDrag(
        itemID: String,
        items: [AssetItem],
        columns: Int,
        mode: GridViewMode,
        columnHints: [Int],
        sizeScales: [CGFloat],
        width: CGFloat,
        image: NSImage?,
        grab: CGPoint
    ) {
        let ids = items.map(\.id)
        let ratios = items.map(\.aspectRatio)
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: width,
            columns: columns,
            spacing: 14,
            mode: mode,
            aspectRatios: ratios,
            pixelSizes: items.map(\.pixelSize),
            sizeSeeds: items.map(\.layoutSeed),
            columnHints: columnHints,
            sizeScales: sizeScales,
            count: items.count
        ).frames

        guard let idx = ids.firstIndex(of: itemID), idx < frames.count else { return }

        draggingID = itemID
        snapshotIDs = ids
        snapshotRatios = ratios
        snapshotSizes = items.map(\.pixelSize)
        snapshotSeeds = items.map(\.layoutSeed)
        snapshotScales = sizeScales
        if mode == .masonry, let first = frames.first {
            let step = first.width + 14
            snapshotHints = frames.map { Int(($0.minX / step).rounded()) }
        } else {
            snapshotHints = []
        }
        snapshotFrames = frames
        snapshotColumns = columns
        snapshotMode = mode
        snapshotWidth = width
        sourceIndex = idx
        sourceFrame = frames[idx]
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil

        settleToken = UUID()
        didCommit = false
        settleTarget = nil
        settleClip = nil
        isOutsideWindow = false
        dragDelta = .zero
        liftSize = frames[idx].size
        liftImage = image
        liftStartOrigin = CGPoint(x: layoutOrigin.x + frames[idx].minX, y: layoutOrigin.y + frames[idx].minY)
        let tileSize = frames[idx].size
        liftGrabAnchor = UnitPoint(
            x: min(1, max(0, grab.x / max(1, tileSize.width))),
            y: min(1, max(0, grab.y / max(1, tileSize.height)))
        )
        compactSize = Self.compactPreviewSize(tileWidth: tileSize.width, aspectRatio: ratios[idx])
        hiddenID = itemID
        grabPoint = grab
        startEdgeScrolling()
    }

    /// Successful drop on the grid: the lifted tile flies into its new slot while the rest glide.
    /// Returns the visible IDs and target index to commit, or nil if there is nothing to move.
    /// The new order of the pictures on screen, and in Masonry every picture's column after the move
    /// (only the moved one changes).
    func commitDrop() -> (newOrder: [String], columns: [String: Int]?, columnCount: Int)? {
        guard let id = draggingID, let src = sourceIndex, let position = targetIndex,
              let landing = landingFrame else { return nil }
        var newOrder = snapshotIDs
        newOrder.remove(at: src)
        newOrder.insert(id, at: min(position, newOrder.count))
        var columns: [String: Int]? = nil
        if snapshotHints.count == snapshotIDs.count {
            var map = Dictionary(snapshotIDs.indices.map { (snapshotIDs[$0], snapshotHints[$0]) }, uniquingKeysWith: { a, _ in a })
            if let targetColumn { map[id] = targetColumn }
            columns = map
        }
        let result = (newOrder, columns, snapshotColumns)
        didCommit = true
        settle(into: landing, clip: .grid)
        return result
    }

    /// The system drag ended. Commits were already handled in `commitDrop`; anything else flies back home,
    /// except a successful copy out to another app, where the tile simply reappears in its slot.
    func dragSessionEnded(operation: NSDragOperation) {
        guard draggingID != nil, !didCommit else { return }
        if isOutsideWindow && !operation.isEmpty {
            endDrag()
            return
        }
        isOutsideWindow = false
        guard let src = sourceFrame else {
            endDrag()
            return
        }
        let home = CGRect(
            x: layoutOrigin.x + src.minX,
            y: layoutOrigin.y + src.minY,
            width: src.width,
            height: src.height
        )
        // Home in view: fly back whole (never cut off over the sidebar/top bar).
        // Home scrolled out of view: fly toward it and slide under the top/bottom edge of the grid,
        // like a picture being scrolled away, instead of drawing across the top bar.
        let homeVisible = gridViewport == .zero || gridViewport.contains(home)
        settle(into: src, clip: homeVisible ? .none : .gridTopAndBottom)
    }

    /// The grid moved on screen (scrolling, resizing). If the carried copy is still gliding into place, it
    /// lives above the grid and wouldn't move with it, so hand over to the real tile right away instead.
    func layoutMoved(to origin: CGPoint) {
        if settleTarget != nil, origin != layoutOrigin {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { endDrag() }
        }
        layoutOrigin = origin
    }

    enum SettleClip { case none, grid, gridTopAndBottom }

    private func settle(into layoutFrame: CGRect, clip: SettleClip) {
        stopEdgeScrolling()
        sourceFrame = nil
        landingFrame = nil
        targetIndex = nil
        let target = CGRect(
            x: layoutOrigin.x + layoutFrame.minX,
            y: layoutOrigin.y + layoutFrame.minY,
            width: layoutFrame.width,
            height: layoutFrame.height
        )
        switch clip {
        case _ where gridViewport == .zero, .none:
            settleClip = nil
        case .grid:
            settleClip = gridViewport
        case .gridTopAndBottom:
            // Only the grid's top and bottom edges cut it off; sideways (over the sidebar) it stays whole.
            settleClip = CGRect(x: gridViewport.minX - 10_000, y: gridViewport.minY,
                                width: gridViewport.width + 20_000, height: gridViewport.height)
        }
        withAnimation(Self.settleAnimation) {
            settleTarget = target
        }
        let token = settleToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDuration) { [weak self] in
            guard let self, self.settleToken == token else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { self.endDrag() }
        }
    }

    /// Where the dragged picture would land: its position in the order with it taken out (`targetIndex`),
    /// and in Masonry the column it joins (`targetColumn`).
    /// - Masonry: the column under the pointer; above the first card in it whose middle is below the
    ///   pointer. A gap between two cards means between those two; a card's top half means above it.
    /// - Mosaic and Uniform: the card under (or nearest) the pointer; its left half means before it.
    /// Before this, the nearest card's centre won and the picture took that card's place, so a drop
    /// clearly between two cards could land in the next column or on the far side of a card.
    func updateDrop(at point: CGPoint) {
        guard settleTarget == nil, let srcIdx = sourceIndex, !snapshotFrames.isEmpty else { return }
        let others = snapshotFrames.indices.filter { $0 != srcIdx }
        guard !others.isEmpty else { return }

        var position: Int          // index into `others` to insert before (others.count = at the end)
        var column: Int? = nil
        if snapshotMode == .masonry, snapshotHints.count == snapshotFrames.count {
            let colWidth = snapshotFrames[srcIdx].width
            let step = colWidth + 14
            let col = min(max(0, Int(((point.x + 7) / step).rounded(.down))), max(0, snapshotColumns - 1))
            column = col
            let inColumn = others.enumerated().filter { snapshotHints[$0.element] == col }
            if let below = inColumn.first(where: { snapshotFrames[$0.element].midY > point.y }) {
                position = below.offset
            } else if let last = inColumn.last {
                position = last.offset + 1
            } else {
                // Empty column: after the last picture that sits above the pointer anywhere.
                position = (others.lastIndex { snapshotFrames[$0].minY <= point.y } ?? -1) + 1
            }
        } else {
            let hit: Int
            if let direct = others.first(where: { snapshotFrames[$0].contains(point) }) {
                hit = direct
            } else if let maxY = snapshotFrames.map(\.maxY).max(), point.y > maxY {
                hit = others.last!
            } else {
                hit = others.min(by: { a, b in
                    hypot(snapshotFrames[a].midX - point.x, snapshotFrames[a].midY - point.y)
                        < hypot(snapshotFrames[b].midX - point.x, snapshotFrames[b].midY - point.y)
                })!
            }
            let hitPos = others.firstIndex(of: hit)!
            position = point.x < snapshotFrames[hit].midX ? hitPos : hitPos + 1
        }

        var order = others
        order.insert(srcIdx, at: position)
        let unchanged = order == Array(snapshotFrames.indices)
            && (column == nil || column == snapshotHints[srcIdx])
        if unchanged {
            targetIndex = nil
            targetColumn = nil
            landingFrame = nil
            return
        }
        if targetIndex == position, targetColumn == column { return }
        targetIndex = position
        targetColumn = column

        // The honest landing slot: lay out the new order (only the moved picture changes column).
        var hints: [Int] = []
        if !snapshotHints.isEmpty {
            hints = order.map { $0 == srcIdx ? (column ?? snapshotHints[srcIdx]) : snapshotHints[$0] }
        }
        let newFrames = AssetGalleryLayout.computeFrames(
            containerWidth: snapshotWidth,
            columns: snapshotColumns,
            spacing: 14,
            mode: snapshotMode,
            aspectRatios: order.map { snapshotRatios[$0] },
            pixelSizes: snapshotSizes.count == order.count ? order.map { snapshotSizes[$0] } : [],
            sizeSeeds: snapshotSeeds.count == order.count ? order.map { snapshotSeeds[$0] } : [],
            columnHints: hints,
            sizeScales: snapshotScales.count == order.count ? order.map { snapshotScales[$0] } : [],
            count: order.count
        ).frames
        landingFrame = position < newFrames.count ? newFrames[position] : nil
    }

    func clearTarget() {
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil
    }

    func endDrag() {
        stopEdgeScrolling()
        settleToken = UUID()
        didCommit = false
        hiddenID = nil
        liftImage = nil
        settleTarget = nil
        settleClip = nil
        isOutsideWindow = false
        dragDelta = .zero
        draggingID = nil
        sourceFrame = nil
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil
        sourceIndex = nil
        snapshotIDs = []
        snapshotRatios = []
        snapshotSizes = []
        snapshotSeeds = []
        snapshotHints = []
        snapshotScales = []
        snapshotFrames = []
    }
}

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore
    @ViewState private var renderedColumns: Int = 4
    @ViewState private var columnCommitTask: Task<Void, Never>?
    private var dragController: GridDragController { library.drag }

    var body: some View {
        if library.filteredAssets.isEmpty {
            if library.isScanning {
                ScanLoadingView(library: library)
            } else {
                emptyStateView
            }
        } else {
            GridScroller(library: library, columns: renderedColumns)
            .background(StudioTheme.bgCanvas)
            .overlay(alignment: .top) {
                PreviewPrepBar(library: library)
            }
            .onAppear {
                renderedColumns = library.gridColumnCount
                library.renderedGridColumns = library.gridColumnCount
            }
            .onChange(of: library.gridColumnCount) { _, targetCols in
                // Tiny 55ms coalesce: single clicks/slow drags feel instant, while fast drags
                // skip noisy intermediate column counts and glide directly to the target size.
                columnCommitTask?.cancel()
                columnCommitTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(55))
                    guard !Task.isCancelled else { return }
                    renderedColumns = targetCols
                    library.renderedGridColumns = targetCols
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                if dragController.draggingID != nil {
                    dragController.endDrag()
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(StudioTheme.textMuted)

            Text("No assets in this view")
                .font(StudioTheme.ui(15, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text("Add a local folder, mount your ZimaOS SMB share, or press ⌘D to download from a URL.")
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            HStack(spacing: 10) {
                Button {
                    library.addStorageRootViaPanel()
                } label: {
                    Text("Add Storage Folder")
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.bgCanvas)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.bgCanvas)
    }
}

/// The scrolling part of the grid. It owns the scroll position, which edge scrolling changes on every
/// frame; the cards live in `GridContent`, whose inputs don't change while scrolling, so scrolling never
/// rebuilds the cards (that made edge scrolling with a picture in hand stutter).
private struct GridScroller: View {
    let library: LibraryStore
    let columns: Int
    @ViewState private var scrollPosition = ScrollPosition()
    @ViewState private var window = GridWindow(top: 0, height: 1200, basis: 0)
    private var dragController: GridDragController { library.drag }

    var body: some View {
        ScrollView(.vertical) {
                GridContent(library: library, columns: columns, window: window)
            }
            .onGeometryChange(for: CGRect.self) { geo in
                geo.frame(in: .global)
            } action: { rect in
                dragController.gridViewport = rect
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGPoint.self) { geo in
                CGPoint(x: geo.contentOffset.y, y: max(0, geo.contentSize.height - geo.containerSize.height))
            } action: { _, value in
                dragController.scrollOffsetY = value.x
                dragController.maxScrollOffsetY = value.y
            }
            // Coarse version of the scroll position: changes every half screen, not every frame.
            // It's given in terms of the settled-width layout that `GridContent` picks cards from. While the
            // window or a sidebar is resizing, the live cards are bigger or smaller than that layout, so the
            // live position is scaled by the ratio of the two heights (cards scale with the width). Without
            // this, cards far down the page were built for the wrong spot and showed as black gaps.
            .onScrollGeometryChange(for: GridWindow.self) { geo in
                let liveHeight = max(1, geo.contentSize.height)
                let settled = dragController.settledContentHeight
                let scale = settled > 0 ? settled / liveHeight : 1
                let h = (max(300, geo.containerSize.height) / 200).rounded(.up) * 200
                let step = h / 2
                let top = max(0, geo.contentOffset.y) * scale
                return GridWindow(top: (top / step).rounded(.down) * step, height: h, basis: settled)
            } action: { _, newWindow in
                window = newWindow
            }
            .onAppear {
                dragController.scrollToY = { y in scrollPosition.scrollTo(y: y) }
                dragController.followMosaicResize = { id, commit in
                    let before = layoutFrame(of: id)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                        commit()
                        guard let before, let after = layoutFrame(of: id) else { return }
                        let target = max(0, dragController.scrollOffsetY + after.minY - before.minY)
                        if abs(target - dragController.scrollOffsetY) > 0.5 { scrollPosition.scrollTo(y: target) }
                    }
                }
            }
            .onChange(of: library.currentViewKey) { _, _ in
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { scrollPosition.scrollTo(edge: .top) }
            }
            .onChange(of: library.keyboardNavTrigger) { _, _ in
                scrollSelectionIntoView()
            }
    }

    /// Arrow keys: scroll just enough to show the selected card. Its position comes from the same maths
    /// as the layout, not from the card itself, which may only just have been built (asking the card
    /// made the scroll jump now and then).
    /// Where a picture sits in the grid's layout right now (nil if it isn't shown).
    private func layoutFrame(of id: String) -> CGRect? {
        let items = library.filteredAssets
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: library.gridLayoutWidth,
            columns: columns,
            spacing: 14,
            mode: library.viewMode,
            aspectRatios: items.map(\.aspectRatio),
            pixelSizes: items.map(\.pixelSize),
            sizeSeeds: items.map(\.layoutSeed),
            columnHints: library.viewMode == .masonry ? library.columnHints(for: items, columns: columns) : [],
            sizeScales: library.mosaicScaling(for: items),
            count: items.count
        ).frames
        return idx < frames.count ? frames[idx] : nil
    }

    private func scrollSelectionIntoView() {
        let items = library.filteredAssets
        guard let id = library.selectedAssetID,
              let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: library.gridLayoutWidth,
            columns: columns,
            spacing: 14,
            mode: library.viewMode,
            aspectRatios: items.map(\.aspectRatio),
            pixelSizes: items.map(\.pixelSize),
            sizeSeeds: items.map(\.layoutSeed),
            columnHints: library.viewMode == .masonry ? library.columnHints(for: items, columns: columns) : [],
            sizeScales: library.mosaicScaling(for: items),
            count: items.count
        ).frames
        guard idx < frames.count else { return }
        let card = frames[idx].offsetBy(dx: 0, dy: 20) // the grid's top padding
        let viewHeight = dragController.gridViewport.height
        guard viewHeight > 0 else { return }
        let top = dragController.scrollOffsetY
        let gap: CGFloat = 14
        var target = top
        if card.minY - gap < top || card.height + gap * 2 > viewHeight {
            target = card.minY - gap
        } else if card.maxY + gap > top + viewHeight {
            target = card.maxY + gap - viewHeight
        }
        target = min(max(0, target), dragController.maxScrollOffsetY)
        guard abs(target - top) > 0.5 else { return }
        withAnimation(.easeOut(duration: 0.14)) {
            scrollPosition.scrollTo(y: target)
        }
    }
}

/// The part of the grid in and near view, in steps of half a screen (see `GridContent`).
struct GridWindow: Equatable {
    var top: CGFloat
    var height: CGFloat
    /// The settled layout height `top` was measured against (0 = unknown). If the settled layout has
    /// changed since, `GridContent` rescales `top` to match.
    var basis: CGFloat
}

/// A built card: its picture, and its place in the view (cards keep their identity by picture, so a
/// sort moves them instead of rebuilding them).
private struct BuiltTile: Identifiable {
    let index: Int
    let item: AssetItem
    var id: String { item.id }
}

/// The cards. Every card's position is worked out (cheap maths), but only cards within about one and a
/// half screens of the view are built, so a folder of thousands scrolls as smoothly as a small one.
/// Rebuilt when the library or column count changes, or every half screen of scrolling, never every frame.
private struct GridContent: View {
    let library: LibraryStore
    let columns: Int
    let window: GridWindow
    private var dragController: GridDragController { library.drag }

    var body: some View {
        let items = library.filteredAssets
        let renderedColumns = columns
        let mode = library.viewMode
        let ratios = items.map(\.aspectRatio)
        let sizes = mode.wholePictures ? items.map(\.pixelSize) : []
        let seeds = mode == .mosaic ? items.map(\.layoutSeed) : []
        let hints = mode == .masonry ? library.columnHints(for: items, columns: renderedColumns) : []
        let scaling = library.mosaicScaling(for: items)
        let cols = max(1, renderedColumns)
        // Mosaic corner resize: the size the picture would get, shown on the picture alone while the
        // grid holds still (re-cutting live made the picture jump about under the pointer).
        let resizing = library.liveMosaicResize
        let resizePreview: (id: String, size: CGSize)? = resizing.flatMap { live in
            guard let idx = items.firstIndex(where: { $0.id == live.id }) else { return nil }
            let frames = AssetGalleryLayout.computeFrames(
                containerWidth: library.previewLayoutWidth, columns: renderedColumns, spacing: 14, mode: mode,
                aspectRatios: ratios, pixelSizes: sizes, sizeSeeds: seeds,
                sizeScales: library.mosaicScaling(for: items, includingLive: true), count: items.count
            ).frames
            return idx < frames.count ? (live.id, frames[idx].size) : nil
        }
        // Settled width, not the live one: while the sidebar/Inspector slide, the layout resizes the cards
        // itself, and nothing here rebuilds or reloads until the width stops changing.
        let colWidth = max(40, (library.previewLayoutWidth - 14 * CGFloat(cols - 1)) / CGFloat(cols))
        let screenScale = NSScreen.main?.backingScaleFactor ?? 2
        let revealDate = library.gridRevealDate

        // Which cards to build: those near the view, plus the dragged one, which must always exist
        // (it runs the drag, including flying home).
        let layout = AssetGalleryLayout.computeFrames(
            containerWidth: library.previewLayoutWidth,
            columns: renderedColumns,
            spacing: 14,
            mode: mode,
            aspectRatios: ratios,
            pixelSizes: sizes,
            sizeSeeds: seeds,
            columnHints: hints,
            sizeScales: scaling,
            count: items.count
        )
        let frames = layout.frames
        let settledHeight = layout.totalHeight + 40 // plus the grid's top and bottom padding
        let _ = recordSettledHeight(settledHeight)
        let top = window.basis > 0 ? window.top * settledHeight / window.basis : window.top
        let margin = window.height * 1.5
        let low = top - margin
        let high = top + window.height * 1.5 + margin
        let pinned = Set([dragController.draggingID, dragController.hiddenID].compactMap { $0 })
        let built: [Int] = items.indices.filter { i in
            (i < frames.count && frames[i].maxY >= low && frames[i].minY <= high) || pinned.contains(items[i].id)
        }

        AssetGalleryLayout(
            columns: renderedColumns,
            spacing: 14,
            mode: mode,
            aspectRatios: ratios,
            pixelSizes: sizes,
            sizeSeeds: seeds,
            columnHints: hints,
            sizeScales: scaling,
            builtIndices: built
        ) {
            ForEach(built.map { BuiltTile(index: $0, item: items[$0]) }) { tile in
                let index = tile.index
                let item = tile.item
                AssetTileView(
                    item: item,
                    library: library,
                    resizePreview: resizePreview?.id == item.id ? resizePreview?.size : nil,
                    previewTier: ThumbnailCache.gridTier(
                        forCard: mode.wholePictures && index < frames.count
                            ? frames[index].size
                            : CGSize(
                                width: colWidth,
                                height: mode == .uniform ? colWidth : colWidth / max(0.05, item.aspectRatio)
                            ),
                        aspectRatio: item.aspectRatio,
                        scale: screenScale
                    ),
                    onDragStart: { image, grab in
                        dragController.beginDrag(
                            itemID: item.id,
                            items: items,
                            columns: renderedColumns,
                            mode: mode,
                            columnHints: hints,
                            sizeScales: scaling,
                            width: library.gridLayoutWidth,
                            image: image,
                            grab: grab
                        )
                    },
                    onDragMoved: { delta, outside in
                        dragController.dragDelta = delta
                        if dragController.isOutsideWindow != outside {
                            dragController.isOutsideWindow = outside
                        }
                    },
                    onDragEnd: { operation in
                        dragController.dragSessionEnded(operation: operation)
                    }
                )
                .zIndex(resizePreview?.id == item.id ? 10 : 0)
                .modifier(TileEntrance(row: index / cols, token: library.gridRevealToken, revealDate: revealDate))
                .id(item.id)
            }
        }
        .overlay(alignment: .topLeading) {
            GridDragOverlay(controller: dragController)
        }
        .onDrop(
            of: [.assetManagerID],
            delegate: GridReorderDropDelegate(
                controller: dragController,
                library: library
            )
        )
        .onGeometryChange(for: CGPoint.self) { geo in
            geo.frame(in: .global).origin
        } action: { origin in
            dragController.layoutMoved(to: origin)
        }
        .background(
            GeometryReader { layoutGeo in
                Color.clear
                    .onAppear {
                        library.gridLayoutWidth = max(100, layoutGeo.size.width)
                    }
                    .onChange(of: layoutGeo.size.width) { _, newWidth in
                        library.gridLayoutWidth = max(100, newWidth)
                    }
            }
        )
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .animation(.spring(response: 0.36, dampingFraction: 0.92, blendDuration: 0.25), value: renderedColumns)
        .animation(.spring(response: 0.35, dampingFraction: 0.94), value: mode)
    }

    private func recordSettledHeight(_ height: CGFloat) {
        if dragController.settledContentHeight != height {
            dragController.settledContentHeight = height
        }
    }
}

/// Unified single-identity SwiftUI Layout for Masonry, Mosaic and Uniform.
/// Because every tile keeps the exact same view identity across column changes and mode switches,
/// SwiftUI physically glides and resizes every image with zero cross-dissolve or ghosting.
struct AssetGalleryLayout: Layout {
    let columns: Int
    let spacing: CGFloat
    let mode: GridViewMode
    /// One per picture in the view, built or not.
    let aspectRatios: [CGFloat]
    /// Real pixel sizes, one per picture (Mosaic only; empty otherwise).
    var pixelSizes: [CGSize] = []
    /// Mosaic: each picture's fixed nudge seed (AssetItem.layoutSeed); empty otherwise.
    var sizeSeeds: [UInt64] = []
    /// Remembered Masonry column per picture (-1 = none; empty when not remembering).
    var columnHints: [Int] = []
    /// Mosaic: size set with the corner handle per picture (1 = as pixel size asks).
    var sizeScales: [CGFloat] = []
    /// Which pictures the subviews are (in order). nil = every picture is built.
    var builtIndices: [Int]? = nil

    struct LayoutResult {
        let frames: [CGRect]
        let totalHeight: CGFloat
    }

    static func computeFrames(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        mode: GridViewMode,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize] = [],
        sizeSeeds: [UInt64] = [],
        columnHints: [Int] = [],
        sizeScales: [CGFloat] = [],
        count: Int
    ) -> LayoutResult {
        guard count > 0, containerWidth > 0 else {
            return LayoutResult(frames: [], totalHeight: 0)
        }
        let colCount = max(1, columns)
        let totalSpacing = spacing * CGFloat(colCount - 1)
        let colWidth = max(40, (containerWidth - totalSpacing) / CGFloat(colCount))

        var frames: [CGRect] = []
        frames.reserveCapacity(count)

        // SwiftUI sometimes asks how the grid would look in an endless width. Mosaic works the width
        // into whole numbers and sizes, so an endless width crashed it (v0.5.99); Justified would make
        // endless rows. Use a normal width for that question instead.
        if mode.wholePictures, !containerWidth.isFinite || !colWidth.isFinite {
            let fallback: CGFloat = 1000
            return computeFrames(
                containerWidth: fallback, columns: columns, spacing: spacing, mode: mode,
                aspectRatios: aspectRatios, pixelSizes: pixelSizes, sizeSeeds: sizeSeeds, columnHints: columnHints,
                sizeScales: sizeScales, count: count
            )
        }
        if mode == .justified {
            return justifiedFrames(
                containerWidth: containerWidth, unit: colWidth, spacing: spacing,
                aspectRatios: aspectRatios, pixelSizes: pixelSizes, count: count
            )
        }
        if mode == .mosaic {
            return mosaicFrames(
                containerWidth: containerWidth, unit: colWidth, spacing: spacing,
                aspectRatios: aspectRatios, pixelSizes: pixelSizes, sizeSeeds: sizeSeeds,
                sizeScales: sizeScales, count: count
            )
        } else if mode == .uniform {
            for idx in 0..<count {
                let col = idx % colCount
                let row = idx / colCount
                let x = CGFloat(col) * (colWidth + spacing)
                let y = CGFloat(row) * (colWidth + spacing)
                frames.append(CGRect(x: x, y: y, width: colWidth, height: colWidth))
            }
            let rows = Int(ceil(Double(count) / Double(colCount)))
            let totalH = CGFloat(rows) * colWidth + CGFloat(max(0, rows - 1)) * spacing
            return LayoutResult(frames: frames, totalHeight: totalH)
        } else {
            // Shortest column first (Pinterest, Eagle): each picture goes into the column that currently
            // ends highest (leftmost on a tie). Pictures side by side are then always close in the order,
            // so moving one only reflows the pictures after it, like text. Dealing strictly row by row
            // let columns drift apart, until side-by-side pictures were 15+ places apart in the order and
            // a one-spot move sent pictures all over the screen jumping columns.
            // A picture with a remembered column (Custom sort, see LibraryStore.columnHints) stays in it.
            var colHeights = Array(repeating: CGFloat(0), count: colCount)
            for idx in 0..<count {
                var col = 0
                for c in 1..<colCount where colHeights[c] < colHeights[col] - 0.5 { col = c }
                if idx < columnHints.count, columnHints[idx] >= 0, columnHints[idx] < colCount { col = columnHints[idx] }
                let ratio = idx < aspectRatios.count ? aspectRatios[idx] : 1.0
                let tileH = colWidth / max(0.35, ratio)
                let x = CGFloat(col) * (colWidth + spacing)
                frames.append(CGRect(x: x, y: colHeights[col], width: colWidth, height: tileH))
                colHeights[col] += tileH + spacing
            }
            let maxH = max(0, (colHeights.max() ?? 0) - spacing)
            return LayoutResult(frames: frames, totalHeight: maxH)
        }
    }

    private func computeFrames(containerWidth: CGFloat, count: Int) -> LayoutResult {
        Self.computeFrames(
            containerWidth: containerWidth,
            columns: columns,
            spacing: spacing,
            mode: mode,
            aspectRatios: aspectRatios,
            pixelSizes: pixelSizes,
            sizeSeeds: sizeSeeds,
            columnHints: columnHints,
            sizeScales: sizeScales,
            count: count
        )
    }


    /// Positions for the last width, so sizing and placing in one layout pass share the work.
    /// (SwiftUI rebuilds the cache whenever the layout's inputs change.)
    struct Cache {
        var width: CGFloat = -1
        var result = LayoutResult(frames: [], totalHeight: 0)
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    private func frames(for width: CGFloat, subviews: Subviews, cache: inout Cache) -> LayoutResult {
        if cache.width == width { return cache.result }
        let count = builtIndices == nil ? subviews.count : aspectRatios.count
        let result = computeFrames(containerWidth: width, count: count)
        cache = Cache(width: width, result: result)
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 1000
        return CGSize(width: width, height: frames(for: width, subviews: subviews, cache: &cache).totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let result = frames(for: bounds.width, subviews: subviews, cache: &cache)
        for (k, subview) in subviews.enumerated() {
            let idx = builtIndices.map { k < $0.count ? $0[k] : -1 } ?? k
            guard idx >= 0, idx < result.frames.count else { continue }
            let f = result.frames[idx]
            subview.place(
                at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: f.width, height: f.height)
            )
        }
    }
}

struct AssetTileView: View {
    let item: AssetItem
    @Bindable var library: LibraryStore
    /// Mosaic: while this picture's corner is dragged, the size it will get (drawn over the still grid).
    var resizePreview: CGSize? = nil
    /// Grid preview size this card needs to look sharp (see ThumbnailCache.gridTier).
    let previewTier: Int
    let onDragStart: (NSImage?, CGPoint) -> Void
    let onDragMoved: (CGSize, Bool) -> Void
    let onDragEnd: (NSDragOperation) -> Void

    @ViewState private var thumbnail: NSImage?
    @ViewState private var isHovered: Bool = false
    /// Mosaic size when the corner handle was grabbed.
    @ViewState private var resizeBase: Double = 1
    /// Only on-screen cards fetch new previews (so they never wait behind ones you can't see) or hold
    /// sharp ones; cards built just off screen use the small copy if it's already saved on the Mac.
    @ViewState private var isOnScreen = false

    private var isSelected: Bool {
        library.selectedAssetID == item.id
    }

    /// Mosaic: every picture's bottom-right corner can be dragged to resize it, like a window's.
    /// (v0.5.108 allowed it only on the selected picture, so pressing any other corner moved the picture.)
    private var canResize: Bool {
        library.viewMode == .mosaic && library.drag.draggingID == nil
    }
    /// True while this picture's corner is being dragged, so the grip stays visible.
    @ViewState private var isResizing = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // Fills the tile without a GeometryReader, so moving/resizing doesn't re-measure every frame.
            Color.clear
                .overlay {
                    if let thumbnail {
                        // A picture whose shape differs from the card (e.g. a vertical video in a 16:9 card)
                        // spills past the card; clipping only hides it, so it must not catch the pointer,
                        // or clicks and hover land on the wrong card.
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .allowsHitTesting(false)
                    } else {
                        StudioTheme.bgSurface
                            .overlay {
                                Image(systemName: item.mediaType == .video ? "film" : "photo")
                                    .font(.system(size: 18, weight: .light))
                                    .foregroundStyle(StudioTheme.textMuted.opacity(0.5))
                            }
                    }
                }
                .clipped()
                .contentShape(Rectangle())

            // Subtle Format / Duration Badge (top-right)
            if let badge = item.badgeText {
                Text(badge)
                    .font(StudioTheme.mono(10, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.black.opacity(0.72))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                            )
                    )
                    .padding(8)
            }

            // Quiet Hover / Selection Bottom Scrim
            if isHovered || isSelected {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Text(library.displayName(for: item))
                            .font(StudioTheme.ui(11, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.74))
                }
            }
        }
        // Move and resize the whole tile as one piece during reflows and column changes.
        .geometryGroup()
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(
                    isSelected ? StudioTheme.accentFocus : Color.white.opacity(isHovered ? 0.16 : 0.06),
                    lineWidth: isSelected ? 2 : 1
                )
        )
        .opacity(library.drag.hiddenID == item.id || resizePreview != nil ? 0 : 1)
        .overlay(alignment: .topLeading) {
            if let size = resizePreview {
                // Grows from the top-left corner, so the corner being dragged stays under the pointer.
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let thumbnail {
                            Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            StudioTheme.bgSurface
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                            .stroke(StudioTheme.accentFocus, lineWidth: 2)
                    )
                    ResizeGrip().padding(5)
                }
                .frame(width: size.width, height: size.height)
                .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
                .allowsHitTesting(false)
            }
        }
        .overlay {
            TileDragInteractionOverlay(
                item: item,
                onSelect: {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        library.selectedAssetID = item.id
                    }
                },
                onClickRelease: {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                },
                onDoubleClick: {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    library.openLightboxZooming(item, cardImage: thumbnail)
                },
                cardImage: thumbnail,
                resizeEnabled: canResize,
                onResizeBegin: {
                    library.selectedAssetID = item.id
                    isResizing = true
                    resizeBase = library.mosaicScale(for: item)
                },
                onResize: { factor in
                    withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.9)) {
                        library.resizeMosaicPicture(item, to: resizeBase * Double(factor))
                    }
                },
                onResizeEnd: {
                    isResizing = false
                    if let follow = library.drag.followMosaicResize {
                        follow(item.id) { library.finishMosaicResize() }
                    } else {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                            library.finishMosaicResize()
                        }
                    }
                },
                onDragStart: onDragStart,
                onDragMoved: onDragMoved,
                onDragEnd: onDragEnd
            )
        }
        .overlay(alignment: .bottomTrailing) {
            if canResize && (isHovered || isResizing) && resizePreview == nil {
                // Mosaic: the grip shows where to drag (the press itself is caught by the card's drag
                // view, which knows this corner).
                ResizeGrip()
                    .padding(5)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .onHover { hovering in
            if let frozen = library.hoverFrozenAt {
                if NSEvent.mouseLocation == frozen {
                    // The grid scrolled under a still pointer (arrow keys): no hover flashes.
                    if isHovered { isHovered = false }
                    return
                }
                library.hoverFrozenAt = nil
            }
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            Button("Open Lightbox") {
                library.openLightboxZooming(item, cardImage: thumbnail)
            }
            if library.viewMode == .mosaic, abs(library.mosaicScale(for: item) - 1) > 0.01 {
                Button("Reset Size") {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { library.resetMosaicSize(item) }
                }
            }
            Button("Rename...") {
                library.renamingAsset = item
            }
            Button(library.isFavorite(item) ? "Remove Favorite" : "Add to Favorites") {
                library.toggleFavorite(item)
            }
            Divider()
            Button("Reveal in Finder") {
                library.revealInFinder(item)
            }
            Button("Copy File Path") {
                library.copyPath(item)
            }
            Divider()
            Button("Move to Trash", role: .destructive) {
                library.trashItem(item)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            isOnScreen = visible
        }
        .task(id: "\(item.id)|\(isOnScreen ? previewTier : 0)") {
            let base = ThumbnailCache.gridTiers[0]
            guard isOnScreen else {
                // Built just off screen: get ready with the small copy if it's already saved on the Mac
                // (no slow NAS read), and drop any large copy to save memory.
                if let quick = ThumbnailCache.shared.cachedGridThumbnail(for: item, upTo: base) {
                    if quick !== thumbnail { thumbnail = quick }
                } else if let img = await ThumbnailCache.shared.thumbnail(
                    for: item, maxPixelSize: CGFloat(base), generate: false
                )?.nsImage, !Task.isCancelled {
                    thumbnail = img
                }
                return
            }
            let tier = previewTier
            // Show the best copy already in memory at once (no blank flash), then load the right size.
            if let quick = ThumbnailCache.shared.cachedGridThumbnail(for: item, upTo: tier), quick !== thumbnail {
                thumbnail = quick
            }
            if thumbnail == nil, tier != base,
               let img = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: CGFloat(base))?.nsImage,
               !Task.isCancelled, thumbnail == nil {
                thumbnail = img
            }
            guard !Task.isCancelled else { return }
            // Upgrading to a sharper copy waits a moment, so cards that only fly past during a fast
            // scroll don't load big copies at all (leaving the screen cancels the wait).
            if tier != base, ThumbnailCache.shared.cachedGridThumbnail(for: item, upTo: tier) !== thumbnail {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            if let img = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: CGFloat(tier))?.nsImage,
               !Task.isCancelled {
                thumbnail = img
            }
        }
    }
}

/// Single overlay over AssetGalleryLayout drawing the empty slot the carried tile was picked up from.
/// No target highlight: the landing spot is computed silently and only used for the drop glide.
private struct GridDragOverlay: View {
    let controller: GridDragController

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let src = controller.sourceFrame {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .strokeBorder(StudioTheme.borderStrong, lineWidth: 1)
                    .frame(width: src.width, height: src.height)
                    .offset(x: src.minX, y: src.minY)
            }

        }
        .allowsHitTesting(false)
    }
}

/// Native AppKit drag source & click handler:
/// - Single click: instant 0ms selection
/// - Double click: opens Lightbox
/// - Control-click: passes through to context menu
/// - Drag inside window: 1:1 full-size tile snapshot at exact tile bounds
/// - Drag outside window (Finder, Desktop, Figma, Slack, etc.): swaps to compact thumbnail preview with `.copy` ONLY
/// Two short diagonal lines, like the resize corner of a Mac window: white with a soft shadow so they
/// read on any picture.
struct ResizeGrip: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            let w = size.width, h = size.height
            path.move(to: CGPoint(x: w, y: h * 0.2)); path.addLine(to: CGPoint(x: w * 0.2, y: h))
            path.move(to: CGPoint(x: w, y: h * 0.6)); path.addLine(to: CGPoint(x: w * 0.6, y: h))
            context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
        .frame(width: 10, height: 10)
        .shadow(color: .black.opacity(0.7), radius: 1.5)
    }
}

private struct TileDragInteractionOverlay: NSViewRepresentable {
    let item: AssetItem
    let onSelect: () -> Void
    let onClickRelease: () -> Void
    let onDoubleClick: () -> Void
    /// The picture the card is showing. Dragging uses it, because the shared picture store may already
    /// have let go of it (it keeps ~600), which drew the dragged card as an empty dark box.
    let cardImage: NSImage?
    /// Mosaic: the bottom-right corner resizes the picture instead of starting a drag.
    let resizeEnabled: Bool
    let onResizeBegin: () -> Void
    /// How big the picture should be relative to when the corner was grabbed.
    let onResize: (CGFloat) -> Void
    let onResizeEnd: () -> Void
    let onDragStart: (NSImage?, CGPoint) -> Void
    let onDragMoved: (CGSize, Bool) -> Void
    let onDragEnd: (NSDragOperation) -> Void

    func makeNSView(context: Context) -> DragSourceNSView {
        let view = DragSourceNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: DragSourceNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: DragSourceNSView) {
        if view.item?.id != item.id { TileFrames.register(view, for: item.id) }
        view.item = item
        view.cardImage = cardImage
        if view.resizeEnabled != resizeEnabled {
            view.resizeEnabled = resizeEnabled
            view.window?.invalidateCursorRects(for: view)
        }
        view.onResizeBegin = onResizeBegin
        view.onResize = onResize
        view.onResizeEnd = onResizeEnd
        view.onSelect = onSelect
        view.onDoubleClick = onDoubleClick
        view.onClickRelease = onClickRelease
        view.onDragStart = onDragStart
        view.onDragMoved = onDragMoved
        view.onDragEnd = onDragEnd
    }

    final class DragSourceNSView: NSView, NSDraggingSource, TileIdentifying {
        var item: AssetItem?
        var cardImage: NSImage?
        var resizeEnabled = false
        var onResizeBegin: () -> Void = {}
        var onResize: (CGFloat) -> Void = { _ in }
        var onResizeEnd: () -> Void = {}
        var tileID: String? { item?.id }

        /// The corner handle's hit area (bottom-right), a little larger than the dot.
        private var handleRect: NSRect {
            let size: CGFloat = 24
            return NSRect(x: bounds.maxX - size, y: isFlipped ? bounds.maxY - size : 0, width: size, height: size)
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            guard resizeEnabled else { return }
            if #available(macOS 15.0, *) {
                addCursorRect(handleRect, cursor: .frameResize(position: .bottomRight, directions: .all))
            } else {
                addCursorRect(handleRect, cursor: .crosshair)
            }
        }

        /// Follows the pointer until the button is let go. The size follows how far the pointer moves
        /// along the picture's diagonal: outward grows it, inward shrinks it.
        private func trackResize(from event: NSEvent) {
            guard let window else { return }
            onResizeBegin()
            let start = NSEvent.mouseLocation
            let w = max(bounds.width, 1), h = max(bounds.height, 1)
            let diagonal = hypot(w, h)
            window.trackEvents(
                matching: [.leftMouseDragged, .leftMouseUp],
                timeout: NSEvent.foreverDuration,
                mode: .eventTracking
            ) { dragEvent, stop in
                guard let dragEvent else { return }
                let now = NSEvent.mouseLocation
                let dx = now.x - start.x
                let dy = start.y - now.y // screen y grows upward; dragging down grows the picture
                let along = (dx * w + dy * h) / diagonal
                let factor = max(0.1, (diagonal + along) / diagonal)
                if dragEvent.type == .leftMouseDragged {
                    self.onResize(factor)
                } else {
                    self.onResizeEnd()
                    stop.pointee = true
                }
            }
        }
        var onSelect: () -> Void = {}
        var onDoubleClick: () -> Void = {}
        var onClickRelease: () -> Void = {}
        var onDragStart: (NSImage?, CGPoint) -> Void = { _, _ in }
        var onDragMoved: (CGSize, Bool) -> Void = { _, _ in }
        var onDragEnd: (NSDragOperation) -> Void = { _ in }

        private var mouseDownPoint: NSPoint?
        private var startScreenPoint: NSPoint = .zero
        private var didStartDrag = false
        private var showingExternalPreview = false
        private var compactSnapshot: NSImage?
        private var compactSize: NSSize = NSSize(width: 112, height: 112)

        /// Inside the window the system drag image is invisible: the app draws the lifted tile itself
        /// (full size, tilted, shadowed), exactly like Atelier. The system image only appears outside the window.
        private static let clearImage = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                super.mouseDown(with: event)
                return
            }
            if resizeEnabled, handleRect.contains(convert(event.locationInWindow, from: nil)) {
                mouseDownPoint = nil
                trackResize(from: event)
                return
            }
            mouseDownPoint = event.locationInWindow
            didStartDrag = false
            onSelect()
            if event.clickCount >= 2 {
                onDoubleClick()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let startPt = mouseDownPoint, let item, let window else { return }
            let dx = event.locationInWindow.x - startPt.x
            let dy = event.locationInWindow.y - startPt.y
            guard hypot(dx, dy) >= 5 else { return }

            didStartDrag = true
            showingExternalPreview = false
            startScreenPoint = window.convertPoint(toScreen: startPt)

            let rawThumb = cardImage ?? ThumbnailCache.shared.syncPreviewImage(for: item)
            compactSize = GridDragController.compactPreviewSize(tileWidth: bounds.width, aspectRatio: item.aspectRatio)
            compactSnapshot = Self.renderTileSnapshot(
                image: rawThumb,
                size: compactSize,
                cornerRadius: 6
            )

            let localGrab = convert(startPt, from: nil)
            let grab = CGPoint(x: localGrab.x, y: isFlipped ? localGrab.y : bounds.height - localGrab.y)
            onDragStart(rawThumb, grab)
            onDragMoved(CGSize(width: dx, height: -dy), false)

            let pbItem = NSPasteboardItem()
            pbItem.setString(item.url.absoluteString, forType: .fileURL)
            pbItem.setString(item.id, forType: .assetManagerID)

            let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
            let local = convert(event.locationInWindow, from: nil)
            draggingItem.setDraggingFrame(NSRect(x: local.x, y: local.y, width: 1, height: 1), contents: Self.clearImage)

            let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
            session.draggingFormation = .none
            // The app animates the fly-back itself; the system slide-back would show the thumbnail.
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        override func mouseUp(with event: NSEvent) {
            // Releasing on a picture is part of clicking it: refresh the tap time so the window's
            // "click on empty space clears the selection" rule never clears it, however long the click.
            if mouseDownPoint != nil { onClickRelease() }
            mouseDownPoint = nil
            didStartDrag = false
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let isOutsideWindow = !(window?.frame.contains(screenPoint) ?? false)
            onDragMoved(
                CGSize(width: screenPoint.x - startScreenPoint.x, height: -(screenPoint.y - startScreenPoint.y)),
                isOutsideWindow
            )

            guard isOutsideWindow != showingExternalPreview else { return }
            showingExternalPreview = isOutsideWindow

            session.enumerateDraggingItems(
                options: [],
                for: nil,
                classes: [NSPasteboardItem.self],
                searchOptions: [:]
            ) { draggingItem, _, _ in
                if isOutsideWindow, let compact = self.compactSnapshot {
                    let w = self.compactSize.width
                    let h = self.compactSize.height
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x - w * 0.5, y: screenPoint.y - h * 0.5, width: w, height: h),
                        contents: compact
                    )
                } else {
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1),
                        contents: Self.clearImage
                    )
                }
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            switch context {
            case .withinApplication:
                return .move
            case .outsideApplication:
                return .copy
            @unknown default:
                return .copy
            }
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            showingExternalPreview = false
            compactSnapshot = nil
            mouseDownPoint = nil
            didStartDrag = false
            onDragEnd(operation)
        }

        /// Renders a crisp aspect-fill rounded tile snapshot at exact 1:1 size for the drag session.
        private static func renderTileSnapshot(image: NSImage?, size: NSSize, cornerRadius: CGFloat) -> NSImage {
            let safeW = max(24, size.width)
            let safeH = max(24, size.height)
            let targetSize = NSSize(width: safeW, height: safeH)
            let rendered = NSImage(size: targetSize)
            rendered.lockFocus()
            defer { rendered.unlockFocus() }

            let rect = NSRect(origin: .zero, size: targetSize)
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            path.addClip()

            NSColor(red: 0.094, green: 0.094, blue: 0.11, alpha: 1.0).setFill()
            rect.fill()

            if let image, image.size.width > 0, image.size.height > 0 {
                let scale = max(safeW / image.size.width, safeH / image.size.height)
                let drawW = image.size.width * scale
                let drawH = image.size.height * scale
                let drawRect = NSRect(
                    x: (safeW - drawW) / 2,
                    y: (safeH - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
                image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            NSColor(white: 1.0, alpha: 0.35).setStroke()
            path.lineWidth = 2
            path.stroke()
            return rendered
        }
    }
}

@MainActor
private struct GridReorderDropDelegate: DropDelegate {
    let controller: GridDragController
    let library: LibraryStore

    func dropEntered(info: DropInfo) {
        controller.updateDrop(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard controller.draggingID != nil else {
            return DropProposal(operation: .forbidden)
        }
        controller.updateDrop(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        controller.clearTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        // No target (dropped back on its own slot): the drag session ends as failed and the tile flies home.
        guard let drop = controller.commitDrop() else { return false }
        withAnimation(GridDragController.reorderMotion) {
            library.applyOrder(drop.newOrder, columns: drop.columns, columnCount: drop.columnCount)
        }
        return true
    }
}


/// Window-level layer that draws the carried tile, Atelier style: full size, lifted with a 1.5° tilt,
/// 4% scale and a soft shadow, glued to the pointer. On drop it glides into its slot and straightens out.
/// Only this view reads the per-mouse-move state, so the grid never re-renders while dragging.
struct LiftedTileLayer: View {
    let controller: GridDragController

    var body: some View {
        GeometryReader { geo in
            if controller.draggingID != nil, controller.liftSize != .zero {
                let layerOrigin = geo.frame(in: .global).origin
                LiftedTile(controller: controller, layerOrigin: layerOrigin, layerSize: geo.size)
                    .id(controller.draggingID)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

private struct LiftedTile: View {
    let controller: GridDragController
    let layerOrigin: CGPoint
    let layerSize: CGSize
    @ViewState private var raised = false

    /// How far the picture has turned into the small Mac file (0 = full picture, 1 = exactly the file
    /// preview macOS shows outside). It follows the pointer's distance to the window's left, right and top
    /// edges (not the bottom, where the grid scrolls), so the swap at the edge is invisible.
    /// Each edge's shrink zone is up to 64pt (44pt at the top), but never reaches where the pointer was at
    /// pickup, so a card near the edge doesn't shrink the moment it's picked up.
    private func fileProgress(pointer: CGPoint, start: CGPoint) -> CGFloat {
        func zone(_ max: CGFloat, _ startDistance: CGFloat) -> CGFloat {
            Swift.max(12, Swift.min(max, startDistance - 6))
        }
        let left = 1 - pointer.x / zone(64, start.x)
        let right = 1 - (layerSize.width - pointer.x) / zone(64, layerSize.width - start.x)
        let top = 1 - pointer.y / zone(44, start.y)
        let t = min(1, max(0, max(left, right, top)))
        return t * t * (3 - 2 * t) // smooth start and finish
    }

    var body: some View {
        let settling = controller.settleTarget != nil
        // Pointer position inside this layer.
        let pointer = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x + controller.dragDelta.width - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y + controller.dragDelta.height - layerOrigin.y
        )
        let start = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y - layerOrigin.y
        )
        let p = settling ? 0 : fileProgress(pointer: pointer, start: start)
        let lift = controller.liftSize, file = controller.compactSize
        let size = controller.settleTarget?.size ?? CGSize(
            width: lift.width + (file.width - lift.width) * p,
            height: lift.height + (file.height - lift.height) * p
        )
        // The grabbed spot stays under the pointer, drifting to the centre as it becomes the file preview.
        let anchor = UnitPoint(
            x: controller.liftGrabAnchor.x + (0.5 - controller.liftGrabAnchor.x) * p,
            y: controller.liftGrabAnchor.y + (0.5 - controller.liftGrabAnchor.y) * p
        )
        let globalOrigin = controller.settleTarget?.origin ?? CGPoint(
            x: layerOrigin.x + pointer.x - anchor.x * size.width,
            y: layerOrigin.y + pointer.y - anchor.y * size.height
        )
        let lifted = raised && !settling

        Group {
            if let image = controller.liftImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                StudioTheme.bgSurface
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            // Blends into the file preview's border (white 35%, 2pt) as it becomes the file.
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(Color.white.opacity(0.10 + 0.25 * p), lineWidth: 1 + p)
        )
        .shadow(color: .black.opacity(lifted ? 0.45 * (1 - p) : 0.0), radius: lifted ? 22 : 4, y: lifted ? 14 : 2)
        .rotationEffect(.degrees(lifted ? 1.5 * (1 - p) : 0))
        .scaleEffect(lifted ? 1 + 0.04 * (1 - p) : 1, anchor: anchor)
        // Outside the window macOS shows the file preview; by then this copy is the same size and spot.
        .opacity(controller.isOutsideWindow ? 0 : 1)
        .offset(x: globalOrigin.x - layerOrigin.x, y: globalOrigin.y - layerOrigin.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .mask(alignment: .topLeading) {
            if let clip = controller.settleClip {
                Rectangle()
                    .frame(width: clip.width, height: clip.height)
                    .offset(x: clip.minX - layerOrigin.x, y: clip.minY - layerOrigin.y)
            } else {
                Rectangle()
            }
        }
        .onAppear {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) { raised = true }
        }
    }
}


/// Bridges a display link (which needs an Objective-C target) to the drag controller.
@MainActor
private final class EdgeScrollLinkTarget: NSObject {
    private let onTick: (CFTimeInterval) -> Void
    private var lastTimestamp: CFTimeInterval?

    init(onTick: @escaping (CFTimeInterval) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        let dt = lastTimestamp.map { link.timestamp - $0 } ?? link.duration
        lastTimestamp = link.timestamp
        onTick(dt)
    }
}


/// How a tile arrives when a folder opens or the sort changes: it fades in while rising 12pt,
/// row by row from the top (50ms apart, capped so lower rows don't wait). Soft ease-out, 500ms.
/// With Reduce Motion it only fades.
/// The tile itself is kept (its image stays loaded); only its look is reset and replayed.
private struct TileEntrance: ViewModifier {
    let row: Int
    let token: Int
    /// When this fade-in started. A card built well after that (scrolled into view) just appears.
    let revealDate: Date
    @ViewState private var revealedToken: Int?

    func body(content: Content) -> some View {
        let shown = revealedToken == token
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduce ? 0 : 12)
            .onAppear { reveal() }
            .onChange(of: token) { _, _ in reveal() }
    }

    private func reveal() {
        guard revealedToken != token else { return }
        if Date().timeIntervalSince(revealDate) > 0.6 {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { revealedToken = token }
            return
        }
        // Softer ease-out (easeOutCubic), half a second, rows 50ms apart.
        withAnimation(.timingCurve(0.33, 1, 0.68, 1, duration: 0.5).delay(Double(min(row, 8)) * 0.05)) {
            revealedToken = token
        }
    }
}
