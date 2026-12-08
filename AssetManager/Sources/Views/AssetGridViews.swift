import SwiftUI

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore

    private func layoutMetrics(for availableWidth: CGFloat) -> (columns: Int, tileWidth: CGFloat) {
        let horizontalPadding: CGFloat = 48
        let spacing: CGFloat = 14
        let usable = max(140, availableWidth - horizontalPadding)
        let target = CGFloat(library.thumbnailScale)
        let cols = max(1, Int(((usable + spacing) / (target + spacing)).rounded(.down)))
        // Smooth continuous pixel-by-pixel width equal to slider value (clamped if 1 col exceeds viewport)
        let tileWidth = min(target, usable)
        return (cols, tileWidth)
    }

    var body: some View {
        let items = library.filteredAssets

        if items.isEmpty {
            emptyStateView
        } else {
            GeometryReader { geo in
                let metrics = layoutMetrics(for: geo.size.width)
                ScrollView(.vertical) {
                    switch library.viewMode {
                    case .masonry:
                        MasonryGridView(
                            items: items,
                            columns: metrics.columns,
                            columnWidth: metrics.tileWidth,
                            library: library
                        )
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 20)

                    case .uniform:
                        let gridColumns = Array(
                            repeating: GridItem(.fixed(metrics.tileWidth), spacing: 14),
                            count: metrics.columns
                        )
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(items) { item in
                                AssetTileView(item: item, isUniform: true, library: library)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 20)
                    }
                }
                .animation(.easeOut(duration: 0.14), value: library.viewMode)
            }
            .background(StudioTheme.bgCanvas)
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

/// True multi-column aspect-ratio masonry grid matching Cosmos / Are.na / Figma Screen 01.
struct MasonryGridView: View {
    let items: [AssetItem]
    let columns: Int
    let columnWidth: CGFloat
    @Bindable var library: LibraryStore

    private var distributedColumns: [[AssetItem]] {
        let colCount = max(1, columns)
        var buckets: [[AssetItem]] = Array(repeating: [], count: colCount)
        var heights: [CGFloat] = Array(repeating: 0, count: colCount)

        for item in items {
            let shortestIdx = heights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
            buckets[shortestIdx].append(item)
            heights[shortestIdx] += (1.0 / item.aspectRatio)
        }
        return buckets
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(0..<distributedColumns.count, id: \.self) { colIdx in
                LazyVStack(spacing: 14) {
                    ForEach(distributedColumns[colIdx]) { item in
                        AssetTileView(item: item, isUniform: false, library: library)
                    }
                }
                .frame(width: columnWidth)
            }
        }
    }
}

struct AssetTileView: View {
    let item: AssetItem
    let isUniform: Bool
    @Bindable var library: LibraryStore

    @ViewState private var thumbnail: NSImage?
    @ViewState private var isHovered: Bool = false

    private var isSelected: Bool {
        library.selectedAssetID == item.id
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // Strictly bounded tile geometry: prevents Uniform .fill images from overflowing grid cells
            Color.clear
                .aspectRatio(isUniform ? 1.0 : item.aspectRatio, contentMode: .fit)
                .overlay {
                    GeometryReader { geo in
                        if let thumbnail {
                            Image(nsImage: thumbnail)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        } else {
                            StudioTheme.bgSurface
                                .overlay {
                                    Image(systemName: item.mediaType == .video ? "film" : "photo")
                                        .font(.system(size: 18, weight: .light))
                                        .foregroundStyle(StudioTheme.textMuted.opacity(0.5))
                                }
                        }
                    }
                }
                .clipped()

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
        .onTapGesture(count: 2) {
            library.selectedAssetID = item.id
            library.lightboxAssetID = item.id
        }
        .onTapGesture(count: 1) {
            library.selectedAssetID = item.id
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
