import SwiftUI
import UniformTypeIdentifiers

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore
    @ViewState private var renderedColumns: Int = 4
    @ViewState private var columnCommitTask: Task<Void, Never>?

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
                            AssetTileView(item: item, library: library)
                                .id(item.id)
                        }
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
            }
            .onChange(of: library.gridColumnCount) { _, targetCols in
                // Tiny 55ms coalesce: single clicks/slow drags feel instant, while fast drags
                // skip noisy intermediate column counts and glide directly to the target size.
                columnCommitTask?.cancel()
                columnCommitTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(55))
                    guard !Task.isCancelled else { return }
                    renderedColumns = targetCols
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

    @ViewState private var thumbnail: NSImage?
    @ViewState private var isHovered: Bool = false
    @ViewState private var lastClickTime: Date = .distantPast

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
                    library.dropTargetAssetID == item.id
                        ? StudioTheme.accentFocus
                        : (isSelected ? StudioTheme.accentFocus : Color.white.opacity(isHovered ? 0.16 : 0.06)),
                    lineWidth: (library.dropTargetAssetID == item.id || isSelected) ? 2 : 1
                )
        )
        .overlay(alignment: .top) {
            if library.dropTargetAssetID == item.id {
                Capsule()
                    .fill(StudioTheme.accentFocus)
                    .frame(height: 3)
                    .padding(.horizontal, 6)
                    .offset(y: -6)
            }
        }
        .opacity(library.draggingAssetID == item.id ? 0.42 : 1.0)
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
                onDragStart: {
                    library.draggingAssetID = item.id
                    library.dropTargetAssetID = nil
                },
                onDragEnd: {
                    if library.draggingAssetID == item.id {
                        library.draggingAssetID = nil
                    }
                    library.dropTargetAssetID = nil
                }
            )
        }
        .onDrop(
            of: [UTType.fileURL],
            delegate: AssetReorderDropDelegate(targetItem: item, library: library)
        )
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

/// Native AppKit drag source & click handler:
/// - Single click: instant 0ms selection
/// - Double click: opens Lightbox
/// - Drag inside app: `.move` for live grid reordering
/// - Drag outside app (Finder, Desktop, Figma, Slack, etc.): `.copy` ONLY (never moves files out of library)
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

        private var mouseDownEvent: NSEvent?
        private var didStartDrag = false
        private var showingExternalPreview = false
        private var cachedExternalPreview: NSImage?
        private var externalPreviewSize: NSSize = NSSize(width: 110, height: 110)

        private static let transparentPixel = NSImage(size: NSSize(width: 1, height: 1))

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            didStartDrag = false
            onSelect()
            if event.clickCount >= 2 {
                onDoubleClick()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let downEvent = mouseDownEvent, let item else { return }
            let dx = event.locationInWindow.x - downEvent.locationInWindow.x
            let dy = event.locationInWindow.y - downEvent.locationInWindow.y
            guard hypot(dx, dy) >= 5 else { return }

            didStartDrag = true
            showingExternalPreview = false
            onDragStart()

            cachedExternalPreview = ThumbnailCache.shared.syncPreviewImage(for: item)
            let previewW: CGFloat = min(130, max(76, bounds.width * 0.55))
            let previewH: CGFloat = previewW / max(0.45, min(2.2, item.aspectRatio))
            externalPreviewSize = NSSize(width: previewW, height: previewH)

            // Start with an invisible drag image while inside the window so the grid itself glides cleanly
            let draggingItem = NSDraggingItem(pasteboardWriter: item.url as NSURL)
            let localPoint = convert(event.locationInWindow, from: nil)
            draggingItem.setDraggingFrame(
                NSRect(x: localPoint.x, y: localPoint.y, width: 1, height: 1),
                contents: Self.transparentPixel
            )
            beginDraggingSession(with: [draggingItem], event: downEvent, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownEvent = nil
            didStartDrag = false
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let isOutsideWindow = !(window?.frame.contains(screenPoint) ?? false)
            guard isOutsideWindow != showingExternalPreview else { return }
            showingExternalPreview = isOutsideWindow

            session.enumerateDraggingItems(
                options: [],
                for: nil,
                classes: [NSURL.self],
                searchOptions: [:]
            ) { draggingItem, _, _ in
                if isOutsideWindow, let preview = self.cachedExternalPreview {
                    let w = self.externalPreviewSize.width
                    let h = self.externalPreviewSize.height
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x - w / 2, y: screenPoint.y - h / 2, width: w, height: h),
                        contents: preview
                    )
                } else {
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1),
                        contents: Self.transparentPixel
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
            cachedExternalPreview = nil
            onDragEnd()
        }
    }
}

@MainActor
private struct AssetReorderDropDelegate: DropDelegate {
    let targetItem: AssetItem
    let library: LibraryStore

    func dropEntered(info: DropInfo) {
        guard let draggedID = library.draggingAssetID, draggedID != targetItem.id else { return }
        library.dropTargetAssetID = targetItem.id
    }

    func dropExited(info: DropInfo) {
        if library.dropTargetAssetID == targetItem.id {
            library.dropTargetAssetID = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let draggedID = library.draggingAssetID, draggedID != targetItem.id else {
            return DropProposal(operation: .cancel)
        }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let draggedID = library.draggingAssetID, draggedID != targetItem.id else {
            library.draggingAssetID = nil
            library.dropTargetAssetID = nil
            return false
        }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            library.moveAsset(draggedID: draggedID, before: targetItem.id)
        }
        library.draggingAssetID = nil
        library.dropTargetAssetID = nil
        return true
    }
}
