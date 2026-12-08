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

    private(set) var snapshotIDs: [String] = []
    private(set) var snapshotRatios: [CGFloat] = []
    private(set) var snapshotFrames: [CGRect] = []
    private var snapshotColumns: Int = 4
    private var snapshotIsUniform: Bool = false
    private var snapshotWidth: CGFloat = 1000
    private var sourceIndex: Int?

    func beginDrag(
        itemID: String,
        items: [AssetItem],
        columns: Int,
        isUniform: Bool,
        width: CGFloat
    ) {
        let ids = items.map(\.id)
        let ratios = items.map(\.aspectRatio)
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: width,
            columns: columns,
            spacing: 14,
            isUniform: isUniform,
            aspectRatios: ratios,
            count: items.count
        ).frames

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
    }

    func updateDrop(at point: CGPoint) {
        guard let srcIdx = sourceIndex, !snapshotFrames.isEmpty else { return }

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

    func clearTarget() {
        targetIndex = nil
        landingFrame = nil
    }

    func endDrag() {
        draggingID = nil
        sourceFrame = nil
        targetIndex = nil
        landingFrame = nil
        sourceIndex = nil
        snapshotIDs = []
        snapshotRatios = []
        snapshotFrames = []
    }
}

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore
    @ViewState private var renderedColumns: Int = 4
    @ViewState private var columnCommitTask: Task<Void, Never>?
    @ViewState private var dragController = GridDragController()

    var body: some View {
        let items = library.filteredAssets

        if items.isEmpty {
            emptyStateView
        } else {
            let isUniform = library.viewMode == .uniform
            let ratios = items.map(\.aspectRatio)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    AssetGalleryLayout(
                        columns: renderedColumns,
                        spacing: 14,
                        isUniform: isUniform,
                        aspectRatios: ratios
                    ) {
                        ForEach(items) { item in
                            AssetTileView(
                                item: item,
                                library: library,
                                onDragStart: {
                                    dragController.beginDrag(
                                        itemID: item.id,
                                        items: items,
                                        columns: renderedColumns,
                                        isUniform: isUniform,
                                        width: library.gridLayoutWidth
                                    )
                                },
                                onDragEnd: {
                                    dragController.endDrag()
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
                    .animation(.spring(response: 0.30, dampingFraction: 0.88), value: items.map(\.id))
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

    struct LayoutResult {
        let frames: [CGRect]
        let totalHeight: CGFloat
    }

    static func computeFrames(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        isUniform: Bool,
        aspectRatios: [CGFloat],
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
            return LayoutResult(frames: frames, totalHeight: totalH)
        } else {
            var colHeights = Array(repeating: CGFloat(0), count: colCount)
            for idx in 0..<count {
                let col = colHeights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
                let ratio = idx < aspectRatios.count ? aspectRatios[idx] : 1.0
                let tileH = colWidth / max(0.35, ratio)
                let x = CGFloat(col) * (colWidth + spacing)
                let y = colHeights[col]
                frames.append(CGRect(x: x, y: y, width: colWidth, height: tileH))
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
            isUniform: isUniform,
            aspectRatios: aspectRatios,
            count: count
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
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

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

/// Single overlay over AssetGalleryLayout drawing the recessed source placeholder and honest landing-slot outline.
private struct GridDragOverlay: View {
    let controller: GridDragController

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let src = controller.sourceFrame {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .fill(StudioTheme.bgCanvas.opacity(0.72))
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                            .strokeBorder(StudioTheme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    )
                    .frame(width: src.width, height: src.height)
                    .offset(x: src.minX, y: src.minY)
            }

            if let landing = controller.landingFrame {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .fill(Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                            .stroke(StudioTheme.accentFocus, lineWidth: 2)
                    )
                    .frame(width: landing.width, height: landing.height)
                    .offset(x: landing.minX, y: landing.minY)
                    .animation(.easeOut(duration: 0.12), value: landing)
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
    let onDragStart: () -> Void
    let onDragEnd: () -> Void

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
        view.onDragEnd = onDragEnd
    }

    final class DragSourceNSView: NSView, NSDraggingSource {
        var item: AssetItem?
        var onSelect: () -> Void = {}
        var onDoubleClick: () -> Void = {}
        var onDragStart: () -> Void = {}
        var onDragEnd: () -> Void = {}

        private var mouseDownPoint: NSPoint?
        private var didStartDrag = false
        private var showingExternalPreview = false
        private var fullSizeSnapshot: NSImage?
        private var fullSizeBounds: NSSize = .zero
        private var compactSnapshot: NSImage?
        private var compactSize: NSSize = NSSize(width: 112, height: 112)
        private var grabRatio: CGPoint = CGPoint(x: 0.5, y: 0.5)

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
            guard !didStartDrag, let startPt = mouseDownPoint, let item else { return }
            let dx = event.locationInWindow.x - startPt.x
            let dy = event.locationInWindow.y - startPt.y
            guard hypot(dx, dy) >= 5 else { return }

            didStartDrag = true
            showingExternalPreview = false
            onDragStart()

            let localGrab = convert(startPt, from: nil)
            grabRatio = CGPoint(
                x: min(max(localGrab.x / max(1, bounds.width), 0.1), 0.9),
                y: min(max(localGrab.y / max(1, bounds.height), 0.1), 0.9)
            )

            let rawThumb = ThumbnailCache.shared.syncPreviewImage(for: item)
            fullSizeBounds = bounds.size
            fullSizeSnapshot = Self.renderTileSnapshot(
                image: rawThumb,
                size: bounds.size,
                cornerRadius: StudioTheme.radiusCard
            )

            let compactW: CGFloat = min(124, max(80, bounds.width * 0.48))
            let compactH: CGFloat = compactW / max(0.45, min(2.2, item.aspectRatio))
            compactSize = NSSize(width: compactW, height: compactH)
            compactSnapshot = Self.renderTileSnapshot(
                image: rawThumb,
                size: compactSize,
                cornerRadius: 6
            )

            let pbItem = NSPasteboardItem()
            pbItem.setString(item.url.absoluteString, forType: .fileURL)
            pbItem.setString(item.id, forType: .assetManagerID)

            let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
            draggingItem.setDraggingFrame(bounds, contents: fullSizeSnapshot)

            let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
            session.draggingFormation = .none
            session.animatesToStartingPositionsOnCancelOrFail = true
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownPoint = nil
            didStartDrag = false
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let isOutsideWindow = !(window?.frame.contains(screenPoint) ?? false)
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
                } else if let full = self.fullSizeSnapshot {
                    let w = self.fullSizeBounds.width
                    let h = self.fullSizeBounds.height
                    draggingItem.setDraggingFrame(
                        NSRect(
                            x: screenPoint.x - w * self.grabRatio.x,
                            y: screenPoint.y - h * self.grabRatio.y,
                            width: w,
                            height: h
                        ),
                        contents: full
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
            fullSizeSnapshot = nil
            compactSnapshot = nil
            mouseDownPoint = nil
            didStartDrag = false
            onDragEnd()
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
        guard let draggedID = controller.draggingID,
              let targetIndex = controller.targetIndex else {
            controller.endDrag()
            return false
        }
        let visibleIDs = controller.snapshotIDs
        controller.endDrag()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            library.moveAsset(id: draggedID, toIndex: targetIndex, visibleIDs: visibleIDs)
        }
        return true
    }
}
