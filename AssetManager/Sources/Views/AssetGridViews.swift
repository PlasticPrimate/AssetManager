import SwiftUI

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
                }
                .background(
                    StudioTheme.bgCanvas
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if library.selectedAssetID != nil {
                                var t = Transaction()
                                t.disablesAnimations = true
                                withTransaction(t) {
                                    library.selectedAssetID = nil
                                }
                            }
                        }
                )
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
                        Text(item.filename)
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
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .onTapGesture {
            let now = Date()
            let isDoubleClick = now.timeIntervalSince(lastClickTime) <= NSEvent.doubleClickInterval
            lastClickTime = now

            // 0ms immediate highlight (no SwiftUI 300ms double-tap wait)
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                library.selectedAssetID = item.id
            }

            if isDoubleClick {
                library.lightboxAssetID = item.id
            }
        }
        .contextMenu {
            Button("Open Lightbox") {
                library.selectedAssetID = item.id
                library.lightboxAssetID = item.id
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
