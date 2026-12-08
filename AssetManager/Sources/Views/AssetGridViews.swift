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
    /// Global origin of AssetGalleryLayout, updated on scroll/resize. Not observed.
    @ObservationIgnored var layoutOrigin: CGPoint = .zero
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
    private(set) var snapshotFrames: [CGRect] = []
    private var snapshotColumns: Int = 4
    private var snapshotIsUniform: Bool = false
    private var snapshotWidth: CGFloat = 1000
    private var sourceIndex: Int?
    /// Column of each snapshot tile (Masonry) and the pending Masonry drop: into `column`, above `beforeIndex`.
    private var snapshotColumnIndices: [Int] = []
    private var masonryTarget: (column: Int, beforeIndex: Int?)?

    enum DropCommit {
        case index(id: String, index: Int, visibleIDs: [String])
        case masonry(id: String, column: Int, beforeID: String?, columns: Int, visibleIDs: [String], visibleColumns: [Int])
    }

    func beginDrag(
        itemID: String,
        items: [AssetItem],
        columns: Int,
        isUniform: Bool,
        width: CGFloat,
        assignedColumns: [Int]?,
        image: NSImage?
    ) {
        let ids = items.map(\.id)
        let ratios = items.map(\.aspectRatio)
        let result = AssetGalleryLayout.computeFrames(
            containerWidth: width,
            columns: columns,
            spacing: 14,
            isUniform: isUniform,
            aspectRatios: ratios,
            count: items.count,
            assignedColumns: isUniform ? nil : assignedColumns
        )
        let frames = result.frames

        guard let idx = ids.firstIndex(of: itemID), idx < frames.count else { return }

        draggingID = itemID
        snapshotIDs = ids
        snapshotRatios = ratios
        snapshotFrames = frames
        snapshotColumns = columns
        snapshotIsUniform = isUniform
        snapshotWidth = width
        sourceIndex = idx
        sourceFrame = frames[idx]
        targetIndex = nil
        landingFrame = nil
        snapshotColumnIndices = result.columnIndices
        masonryTarget = nil

        settleToken = UUID()
        didCommit = false
        settleTarget = nil
        isOutsideWindow = false
        dragDelta = .zero
        liftSize = frames[idx].size
        liftImage = image
        liftStartOrigin = CGPoint(x: layoutOrigin.x + frames[idx].minX, y: layoutOrigin.y + frames[idx].minY)
        hiddenID = itemID
    }

    /// Successful drop on the grid: the lifted tile flies into its new slot while the rest glide.
    /// Returns the visible IDs and target index to commit, or nil if there is nothing to move.
    func commitDrop() -> DropCommit? {
        guard let id = draggingID, let landing = landingFrame else { return nil }
        let result: DropCommit
        if let target = masonryTarget {
            result = .masonry(
                id: id,
                column: target.column,
                beforeID: target.beforeIndex.map { snapshotIDs[$0] },
                columns: snapshotColumns,
                visibleIDs: snapshotIDs,
                visibleColumns: snapshotColumnIndices
            )
        } else if let index = targetIndex {
            result = .index(id: id, index: index, visibleIDs: snapshotIDs)
        } else {
            return nil
        }
        didCommit = true
        settle(into: landing)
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
        if let src = sourceFrame {
            settle(into: src)
        } else {
            endDrag()
        }
    }

    private func settle(into layoutFrame: CGRect) {
        sourceFrame = nil
        landingFrame = nil
        targetIndex = nil
        let target = CGRect(
            x: layoutOrigin.x + layoutFrame.minX,
            y: layoutOrigin.y + layoutFrame.minY,
            width: layoutFrame.width,
            height: layoutFrame.height
        )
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

    func updateDrop(at point: CGPoint) {
        guard settleTarget == nil, let srcIdx = sourceIndex, !snapshotFrames.isEmpty else { return }
        if !snapshotIsUniform {
            updateMasonryDrop(at: point, sourceIndex: srcIdx)
            return
        }

        // Direct hit inside a tile frame, else nearest tile center
        let hitIndex: Int
        if let direct = snapshotFrames.firstIndex(where: { $0.contains(point) }) {
            hitIndex = direct
        } else if let maxY = snapshotFrames.map(\.maxY).max(), point.y > maxY {
            hitIndex = snapshotFrames.count - 1
        } else {
            hitIndex = snapshotFrames.enumerated().min(by: { a, b in
                let da = hypot(a.element.midX - point.x, a.element.midY - point.y)
                let db = hypot(b.element.midX - point.x, b.element.midY - point.y)
                return da < db
            })?.offset ?? srcIdx
        }

        if hitIndex == srcIdx {
            targetIndex = nil
            landingFrame = nil
            return
        }

        if targetIndex == hitIndex { return }
        targetIndex = hitIndex

        // Compute the honest landing-slot frame for the hypothetical new order
        var hypotheticalRatios = snapshotRatios
        let movedRatio = hypotheticalRatios.remove(at: srcIdx)
        hypotheticalRatios.insert(movedRatio, at: hitIndex)
        let newFrames = AssetGalleryLayout.computeFrames(
            containerWidth: snapshotWidth,
            columns: snapshotColumns,
            spacing: 14,
            isUniform: snapshotIsUniform,
            aspectRatios: hypotheticalRatios,
            count: hypotheticalRatios.count
        ).frames

        landingFrame = hitIndex < newFrames.count ? newFrames[hitIndex] : snapshotFrames[hitIndex]
    }

    /// Masonry: the column under the pointer, and the slot above the first tile in it whose middle is below
    /// the pointer. Only that column and the one the tile left will shift; every other tile stays put.
    private func updateMasonryDrop(at point: CGPoint, sourceIndex srcIdx: Int) {
        let colCount = max(1, snapshotColumns)
        let spacing: CGFloat = 14
        let colWidth = max(40, (snapshotWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        let column = min(colCount - 1, max(0, Int(floor(point.x / (colWidth + spacing)))))

        let members = snapshotColumnIndices.indices.filter { snapshotColumnIndices[$0] == column && $0 != srcIdx }
        let beforeIndex = members.first { snapshotFrames[$0].midY > point.y }

        // Hovering where the tile already is: nothing to move.
        if snapshotColumnIndices[srcIdx] == column && beforeIndex == members.first(where: { $0 > srcIdx }) {
            masonryTarget = nil
            targetIndex = nil
            landingFrame = nil
            return
        }
        if let current = masonryTarget, current.column == column, current.beforeIndex == beforeIndex { return }
        masonryTarget = (column, beforeIndex)

        // Landing frame: the same layout with the tile moved into its new column slot.
        var ratios = snapshotRatios
        var cols = snapshotColumnIndices
        let movedRatio = ratios.remove(at: srcIdx)
        cols.remove(at: srcIdx)
        let insertAt: Int
        if let b = beforeIndex {
            insertAt = b > srcIdx ? b - 1 : b
        } else if let last = members.last {
            insertAt = (last > srcIdx ? last - 1 : last) + 1
        } else {
            insertAt = ratios.count
        }
        ratios.insert(movedRatio, at: insertAt)
        cols.insert(column, at: insertAt)
        let newFrames = AssetGalleryLayout.computeFrames(
            containerWidth: snapshotWidth,
            columns: snapshotColumns,
            spacing: spacing,
            isUniform: false,
            aspectRatios: ratios,
            count: ratios.count,
            assignedColumns: cols
        ).frames
        landingFrame = insertAt < newFrames.count ? newFrames[insertAt] : nil
    }

    func clearTarget() {
        targetIndex = nil
        landingFrame = nil
        masonryTarget = nil
    }

    func endDrag() {
        settleToken = UUID()
        didCommit = false
        hiddenID = nil
        liftImage = nil
        settleTarget = nil
        isOutsideWindow = false
        dragDelta = .zero
        draggingID = nil
        sourceFrame = nil
        targetIndex = nil
        landingFrame = nil
        sourceIndex = nil
        snapshotIDs = []
        snapshotRatios = []
        snapshotFrames = []
        snapshotColumnIndices = []
        masonryTarget = nil
    }
}

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore
    @ViewState private var renderedColumns: Int = 4
    @ViewState private var columnCommitTask: Task<Void, Never>?
    private var dragController: GridDragController { library.drag }

    var body: some View {
        let items = library.filteredAssets

        if items.isEmpty {
            emptyStateView
        } else {
            let isUniform = library.viewMode == .uniform
            let ratios = items.map(\.aspectRatio)
            let assigned = isUniform ? nil : library.masonryAssignment(for: items, columns: renderedColumns)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    AssetGalleryLayout(
                        columns: renderedColumns,
                        spacing: 14,
                        isUniform: isUniform,
                        aspectRatios: ratios,
                        assignedColumns: assigned
                    ) {
                        ForEach(items) { item in
                            AssetTileView(
                                item: item,
                                library: library,
                                onDragStart: { image in
                                    dragController.beginDrag(
                                        itemID: item.id,
                                        items: items,
                                        columns: renderedColumns,
                                        isUniform: isUniform,
                                        width: library.gridLayoutWidth,
                                        assignedColumns: assigned,
                                        image: image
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
                        dragController.layoutOrigin = origin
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
                    .animation(.spring(response: 0.35, dampingFraction: 0.94), value: isUniform)
                    .animation(GridDragController.reorderMotion, value: items.map(\.id))
                    .animation(GridDragController.reorderMotion, value: assigned)
                }
                .onChange(of: library.keyboardNavTrigger) { _, _ in
                    if let targetID = library.selectedAssetID {
                        withAnimation(.easeOut(duration: 0.14)) {
                            proxy.scrollTo(targetID)
                        }
                    }
                }
            }
            .background(StudioTheme.bgCanvas)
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
            Image(systemName: library.isScanning ? "arrow.triangle.2.circlepath" : "photo.on.rectangle.angled")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(StudioTheme.textMuted)

            Text(library.isScanning ? "Indexing assets..." : "No assets in this view")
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

/// Unified single-identity SwiftUI Layout for both Aspect-Ratio Masonry and Uniform Square Grid.
/// Because every tile keeps the exact same view identity across column changes and mode switches,
/// SwiftUI physically glides and resizes every image with zero cross-dissolve or ghosting.
struct AssetGalleryLayout: Layout {
    let columns: Int
    let spacing: CGFloat
    let isUniform: Bool
    let aspectRatios: [CGFloat]
    /// Masonry only: the remembered column for each tile (-1 = shortest column). Tiles keep their column,
    /// so moving one tile never makes unrelated tiles hop to another column.
    var assignedColumns: [Int]? = nil

    struct LayoutResult {
        let frames: [CGRect]
        let totalHeight: CGFloat
        /// Column of each frame.
        var columnIndices: [Int] = []
    }

    static func computeFrames(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        isUniform: Bool,
        aspectRatios: [CGFloat],
        count: Int,
        assignedColumns: [Int]? = nil
    ) -> LayoutResult {
        guard count > 0, containerWidth > 0 else {
            return LayoutResult(frames: [], totalHeight: 0)
        }
        let colCount = max(1, columns)
        let totalSpacing = spacing * CGFloat(colCount - 1)
        let colWidth = max(40, (containerWidth - totalSpacing) / CGFloat(colCount))

        var frames: [CGRect] = []
        frames.reserveCapacity(count)

        if isUniform {
            for idx in 0..<count {
                let col = idx % colCount
                let row = idx / colCount
                let x = CGFloat(col) * (colWidth + spacing)
                let y = CGFloat(row) * (colWidth + spacing)
                frames.append(CGRect(x: x, y: y, width: colWidth, height: colWidth))
            }
            let rows = Int(ceil(Double(count) / Double(colCount)))
            let totalH = CGFloat(rows) * colWidth + CGFloat(max(0, rows - 1)) * spacing
            return LayoutResult(frames: frames, totalHeight: totalH, columnIndices: (0..<count).map { $0 % colCount })
        } else {
            var colHeights = Array(repeating: CGFloat(0), count: colCount)
            var columnIndices: [Int] = []
            columnIndices.reserveCapacity(count)
            for idx in 0..<count {
                let remembered = assignedColumns.flatMap { idx < $0.count ? $0[idx] : nil } ?? -1
                let col = (0..<colCount).contains(remembered)
                    ? remembered
                    : (colHeights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0)
                columnIndices.append(col)
                let ratio = idx < aspectRatios.count ? aspectRatios[idx] : 1.0
                let tileH = colWidth / max(0.35, ratio)
                let x = CGFloat(col) * (colWidth + spacing)
                let y = colHeights[col]
                frames.append(CGRect(x: x, y: y, width: colWidth, height: tileH))
                colHeights[col] += tileH + spacing
            }
            let maxH = max(0, (colHeights.max() ?? 0) - spacing)
            return LayoutResult(frames: frames, totalHeight: maxH, columnIndices: columnIndices)
        }
    }

    private func computeFrames(containerWidth: CGFloat, count: Int) -> LayoutResult {
        Self.computeFrames(
            containerWidth: containerWidth,
            columns: columns,
            spacing: spacing,
            isUniform: isUniform,
            aspectRatios: aspectRatios,
            count: count,
            assignedColumns: isUniform ? nil : assignedColumns
        )
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 1000
        let result = computeFrames(containerWidth: width, count: subviews.count)
        return CGSize(width: width, height: result.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = computeFrames(containerWidth: bounds.width, count: subviews.count)
        for (idx, subview) in subviews.enumerated() where idx < result.frames.count {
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
    let onDragStart: (NSImage?) -> Void
    let onDragMoved: (CGSize, Bool) -> Void
    let onDragEnd: (NSDragOperation) -> Void

    @ViewState private var thumbnail: NSImage?
    @ViewState private var isHovered: Bool = false

    private var isSelected: Bool {
        library.selectedAssetID == item.id
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    StudioTheme.bgSurface
                        .frame(width: geo.size.width, height: geo.size.height)
                        .overlay {
                            Image(systemName: item.mediaType == .video ? "film" : "photo")
                                .font(.system(size: 18, weight: .light))
                                .foregroundStyle(StudioTheme.textMuted.opacity(0.5))
                        }
                }
            }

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
                        Spacer(minLength: 4)
                        Text(item.dimensionsText)
                            .font(StudioTheme.mono(10))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.74))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(
                    isSelected ? StudioTheme.accentFocus : Color.white.opacity(isHovered ? 0.16 : 0.06),
                    lineWidth: isSelected ? 2 : 1
                )
        )
        .opacity(library.drag.hiddenID == item.id ? 0 : 1)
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
                onDoubleClick: {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    library.selectedAssetID = item.id
                    library.lightboxAssetID = item.id
                },
                onDragStart: onDragStart,
                onDragMoved: onDragMoved,
                onDragEnd: onDragEnd
            )
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            Button("Open Lightbox") {
                library.selectedAssetID = item.id
                library.lightboxAssetID = item.id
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
        .task(id: item.id) {
            thumbnail = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: 560)?.nsImage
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
private struct TileDragInteractionOverlay: NSViewRepresentable {
    let item: AssetItem
    let onSelect: () -> Void
    let onDoubleClick: () -> Void
    let onDragStart: (NSImage?) -> Void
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
        view.item = item
        view.onSelect = onSelect
        view.onDoubleClick = onDoubleClick
        view.onDragStart = onDragStart
        view.onDragMoved = onDragMoved
        view.onDragEnd = onDragEnd
    }

    final class DragSourceNSView: NSView, NSDraggingSource {
        var item: AssetItem?
        var onSelect: () -> Void = {}
        var onDoubleClick: () -> Void = {}
        var onDragStart: (NSImage?) -> Void = { _ in }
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

            let rawThumb = ThumbnailCache.shared.syncPreviewImage(for: item)
            let compactW: CGFloat = min(124, max(80, bounds.width * 0.48))
            let compactH: CGFloat = compactW / max(0.45, min(2.2, item.aspectRatio))
            compactSize = NSSize(width: compactW, height: compactH)
            compactSnapshot = Self.renderTileSnapshot(
                image: rawThumb,
                size: compactSize,
                cornerRadius: 6
            )

            onDragStart(rawThumb)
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
            switch drop {
            case let .index(id, index, visibleIDs):
                library.moveAsset(id: id, toIndex: index, visibleIDs: visibleIDs)
            case let .masonry(id, column, beforeID, columns, visibleIDs, visibleColumns):
                library.moveAssetInMasonry(
                    id: id,
                    toColumn: column,
                    beforeID: beforeID,
                    columns: columns,
                    visibleIDs: visibleIDs,
                    visibleColumns: visibleColumns
                )
            }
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
                LiftedTile(controller: controller, layerOrigin: layerOrigin)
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
    @ViewState private var raised = false

    var body: some View {
        let settling = controller.settleTarget != nil
        let size = controller.settleTarget?.size ?? controller.liftSize
        let globalOrigin = controller.settleTarget?.origin ?? CGPoint(
            x: controller.liftStartOrigin.x + controller.dragDelta.width,
            y: controller.liftStartOrigin.y + controller.dragDelta.height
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
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
        .shadow(color: .black.opacity(lifted ? 0.45 : 0.0), radius: lifted ? 22 : 4, y: lifted ? 14 : 2)
        .rotationEffect(.degrees(lifted ? 1.5 : 0))
        .scaleEffect(lifted ? 1.04 : 1)
        .offset(x: globalOrigin.x - layerOrigin.x, y: globalOrigin.y - layerOrigin.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(controller.isOutsideWindow ? 0 : 1)
        .onAppear {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) { raised = true }
        }
    }
}
