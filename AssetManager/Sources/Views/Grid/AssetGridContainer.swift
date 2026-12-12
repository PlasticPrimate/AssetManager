import SwiftUI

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
            .onChange(of: library.isSizeSliderDragging) { _, dragging in
                // Letting go of the size slider rearranges at once if it hadn't yet.
                if !dragging { commitColumns(library.gridColumnCount) }
            }
            .onChange(of: library.gridColumnCount) { _, targetCols in
                // While the slider is dragged, wait for a pause (~0.2s): one drag across several marks
                // used to rearrange the whole grid at nearly every mark. Clicks and ⌘− / ⌘= stay quick.
                let wait = library.isSizeSliderDragging ? 200 : 55
                columnCommitTask?.cancel()
                columnCommitTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(wait))
                    guard !Task.isCancelled else { return }
                    commitColumns(targetCols)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                if dragController.draggingID != nil {
                    dragController.endDrag()
                }
            }
        }
    }

    /// Moves to a new column count; the grid scrolls with the cards' own spring so the top card holds
    /// still while the rest glide (see keepTopCard).
    private func commitColumns(_ targetCols: Int) {
        columnCommitTask?.cancel()
        guard targetCols != renderedColumns else { return }
        let from = renderedColumns
        let change = {
            renderedColumns = targetCols
            library.renderedGridColumns = targetCols
        }
        if let crossfade = dragController.crossfadeColumns {
            crossfade(from, targetCols, change)
        } else {
            change()
        }
    }

    private var emptyStateView: some View {
        let isLibraryFolder: Bool
        if case .libraryFolder = library.selection {
            isLibraryFolder = true
        } else {
            isLibraryFolder = false
        }

        return VStack(spacing: 14) {
            Image(systemName: isLibraryFolder ? "folder" : "photo.on.rectangle.angled")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(StudioTheme.textMuted)

            Text(isLibraryFolder ? "This folder is empty" : "No assets in this view")
                .font(StudioTheme.ui(15, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(isLibraryFolder
                 ? "Drag assets onto this folder in the sidebar, or right-click any asset and choose Add to Folder."
                 : "Add a local folder, mount your ZimaOS SMB share, or press ⌘D to download from a URL.")
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            if !isLibraryFolder {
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.bgCanvas)
    }
}

/// The settled-coordinate vertical band of cards currently mounted by `GridContent`.
struct GridWindow: Equatable {
    var low: CGFloat
    var high: CGFloat
    /// The settled layout height `low`/`high` were measured against (0 = unknown). If the settled layout
    /// has changed since, `GridContent` rescales `low`/`high` to match.
    var basis: CGFloat
    /// The folder/view key this window belongs to (empty = unscoped). Prevents Frame 1 of a folder
    /// switch from mounting cards at the previous folder's deep scroll offset.
    var viewKey: String = ""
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
struct GridContent: View, Equatable {
    let library: LibraryStore
    let columns: Int
    let window: GridWindow
    let isCrossfading: Bool
    let minCanvasHeight: CGFloat
    @Environment(\.displayScale) private var displayScale
    private var dragController: GridDragController { library.drag }

    nonisolated static func == (lhs: GridContent, rhs: GridContent) -> Bool {
        lhs.library === rhs.library
            && lhs.columns == rhs.columns
            && lhs.window == rhs.window
            && lhs.isCrossfading == rhs.isCrossfading
            && abs(lhs.minCanvasHeight - rhs.minCanvasHeight) < 0.5
    }

    var body: some View {
        let items = library.filteredAssets
        let renderedColumns = columns
        let mode = library.viewMode
        // Keep SwiftUI's @Observable tracking attached to mosaicRoles & columnMemory even when
        // resolveCachedLayout hits the LRU cache (whose keys use @ObservationIgnored counters).
        let _ = mode == .mosaic ? library.mosaicRoles.count : (mode == .masonry ? library.columnMemory.count : 0)
        let settledWidth = library.previewLayoutWidth
        let selectedIDs = library.selectedAssetIDs
        let hoveredID = dragController.hoveredID
        let hoveredStep = dragController.hoveredStep
        let isDragging = dragController.draggingID != nil
        let hiddenIDs = dragController.hiddenIDs
        let glideHidden = dragController.glideHidden
        let cached = resolveCachedLayout(
            items: items, mode: mode, columns: renderedColumns, settledWidth: settledWidth
        )

        let frames = cached.result.frames
        let tileRoles = cached.tileRoles
        let cols = max(1, renderedColumns)
        // Settled width, not the live one: while the sidebar/Inspector slide, the layout resizes the cards
        // itself, and nothing here rebuilds or reloads until the width stops changing.
        let colWidth = max(40, (settledWidth - 14 * CGFloat(cols - 1)) / CGFloat(cols))
        let screenScale = displayScale > 0 ? displayScale : 2

        // Which cards to build: the hysteresis band around the viewport plus any dragged/gliding cards.
        // If `window` still belongs to the previous folder, snap straight to the top on Frame 1 so we
        // never build cards at the old folder's scroll position and rebuild a frame later.
        let viewKey = library.currentViewKey
        let isFreshFolder = !window.viewKey.isEmpty && window.viewKey != viewKey
        let activeWindow = isFreshFolder ? GridWindow(low: 0, high: 1800, basis: 0, viewKey: viewKey) : window
        let settledHeight = cached.result.totalHeight + 40 // plus the grid's top and bottom padding
        let _ = recordSettledHeight(settledHeight)
        let viewH = max(400, dragController.gridViewport.height > 50 ? dragController.gridViewport.height : 900)
        let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
        let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
        let liveWidth = library.gridLayoutWidth
        let liveFrames: [CGRect]? = mode.wholePictures
            ? dragController.liveResizeBox.lookup(
                listVersion: library.listVersion, mode: mode, columns: renderedColumns,
                columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                width: liveWidth, count: frames.count
            )?.frames
            : nil
        let approxLiveH: CGFloat = {
            if mode == .uniform {
                return AssetGalleryLayout.uniformTotalHeight(count: items.count, containerWidth: liveWidth, columns: renderedColumns, spacing: 14) + 40
            }
            if mode == .masonry, let plan = cached.masonryPlan {
                return plan.totalHeight(for: liveWidth) + 40
            }
            return settledHeight
        }()
        let anchorInfo: (idx: Int?, ratio: CGFloat) = {
            guard !isFreshFolder,
                  let anchor = dragController.resizeAnchor,
                  let inputs = dragController.cachedInputs,
                  inputs.listVersion == library.listVersion,
                  let idx = inputs.indexByID[anchor.id],
                  idx < frames.count else { return (nil, 0) }
            return (idx, anchor.ratio)
        }()
        let visBand = AssetGalleryLayout.resizeSafeSettledBand(
            liveOffsetY: isFreshFolder ? 0 : dragController.scrollOffsetY,
            viewportHeight: viewH,
            liveWidth: liveWidth,
            liveHeight: approxLiveH,
            settledFrames: frames,
            settledHeight: settledHeight,
            mode: mode,
            columns: renderedColumns,
            spacing: 14,
            masonryPlan: cached.masonryPlan,
            liveFrames: liveFrames,
            anchorIndex: anchorInfo.idx,
            anchorRatio: anchorInfo.ratio
        )
        let anchorSettledFrame = anchorInfo.idx.map { frames[$0] }
        let buildRange = AssetGalleryLayout.effectiveBuildRange(
            window: activeWindow,
            settledHeight: settledHeight,
            visBand: visBand,
            anchorSettledFrame: anchorSettledFrame,
            viewportHeight: viewH
        )
        let low = buildRange.low
        let high = buildRange.high
        let pinned: Set<String> = (dragController.draggingID != nil || dragController.hiddenID != nil)
            ? Set([dragController.draggingID, dragController.hiddenID].compactMap { $0 } + dragController.liftedCompanions.map(\.id))
            : []
        let keep: Set<String> = Date() < dragController.switchUntil ? dragController.glideKeepBuilt : []
        let resizeKeep: Set<Int> = Date() < dragController.resizeKeepUntil ? dragController.resizeKeepIndices : []
        let built: [Int] = (isCrossfading && !dragController.crossfadeBuiltIndices.isEmpty && (dragController.crossfadeBuiltIndices.last ?? -1) < items.count)
            ? dragController.crossfadeBuiltIndices
            : visibleBuiltIndices(
                items: items, cached: cached, low: low, high: high, pinned: pinned, keep: keep, resizeKeep: resizeKeep
            )

        let visLow = visBand.visTop - 220
        let visHigh = visBand.visBot + 220
        let scrollDir = dragController.scrollDirection

        AssetGalleryLayout(
            columns: renderedColumns,
            spacing: 14,
            mode: mode,
            aspectRatios: cached.ratios,
            pixelSizes: cached.sizes,
            sizeSeeds: cached.seeds,
            sizeRoles: cached.roles,
            columnHints: cached.hints,
            fastMosaicCacheKey: cached.fastMosaicCacheKey,
            precomputedTrueRatios: cached.trueRatios,
            masonryPlan: cached.masonryPlan,
            liveResizeBox: dragController.liveResizeBox,
            listVersion: library.listVersion,
            columnMemoryVersion: colMemVer,
            mosaicRolesVersion: rolesVer,
            builtIndices: built,
            precomputedWidth: settledWidth,
            precomputedResult: cached.result
        ) {
            ForEach(built.map { BuiltTile(index: $0, item: items[$0]) }) { tile in
                let index = tile.index
                let item = tile.item
                let tileFrame = index < frames.count ? frames[index] : .zero
                let zone: TileLoadZone = (tileFrame.maxY >= visLow && tileFrame.minY <= visHigh)
                    ? .visible
                    : ((scrollDir >= 0 ? tileFrame.minY > visHigh : tileFrame.maxY < visLow) ? .ahead : .behind)
                let cardHovered = item.id == hoveredID && !isDragging
                AssetTileView(
                    item: item,
                    library: library,
                    mosaicRole: index < tileRoles.count ? tileRoles[index] : nil,
                    previewTier: ThumbnailCache.gridTier(
                        forCard: mode.wholePictures && index < frames.count
                            ? tileFrame.size
                            : CGSize(
                                width: colWidth,
                                height: mode == .uniform ? colWidth : colWidth / max(0.05, item.aspectRatio)
                            ),
                        aspectRatio: item.aspectRatio,
                        scale: screenScale
                    ),
                    isSelected: selectedIDs.contains(item.id),
                    isHovered: cardHovered,
                    hoveredStep: cardHovered ? hoveredStep : nil,
                    isHidden: hiddenIDs.contains(item.id) || (!glideHidden.isEmpty && glideHidden.contains(item.id)),
                    isInViewport: zone == .visible,
                    initialZone: zone
                )
                .equatable()
                .id(item.id)
                .zIndex(selectedIDs.contains(item.id) ? 2 : (cardHovered ? 1 : 0))
            }
        }
        .animation(nil, value: library.currentViewKey)
        .modifier(GridRevealModifier(token: library.gridRevealToken))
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
        .onGeometryChange(for: CGFloat.self) { geo in
            max(100, geo.size.width)
        } action: { oldWidth, newWidth in
            library.gridLayoutWidth = newWidth
            if oldWidth > 100, abs(newWidth - oldWidth) > 0.25 {
                dragController.keepTopCard?(oldWidth, newWidth, renderedColumns)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        // Fill at least the visible viewport height and cover the outer 24/20pt margins so
        // `GridInteractionOverlay` (`mouseDownCanMoveWindow = false`) catches marquee drags anywhere
        // on the grid canvas (margins, gutters, and below the last row) instead of moving the window.
        .frame(
            maxWidth: .infinity,
            minHeight: max(100, minCanvasHeight),
            alignment: .topLeading
        )
        .overlay {
            GridInteractionOverlay(library: library, contentInset: CGSize(width: 24, height: 20))
        }
    }

    /// How cards glide to a new layout (the grid scrolls with the same curve, see keepTopCard(fromMode:)).
    static var modeSpring: Animation { GridMotion.layoutChange }

    private func resolveCachedLayout(
        items: [AssetItem],
        mode: GridViewMode,
        columns renderedColumns: Int,
        settledWidth: CGFloat
    ) -> GridDragController.CachedGridLayout {
        let builtCache = dragController.resolveLayout(
            items: items,
            mode: mode,
            columns: renderedColumns,
            width: settledWidth,
            library: library,
            makeActive: true
        )
        let inputs = dragController.layoutInputs(for: items, listVersion: library.listVersion)
        dragController.noteLayout(
            ids: inputs.ids, frames: builtCache.result.frames, mode: mode, sort: library.sortOrder, view: library.currentViewKey
        )
        return builtCache
    }

    private func visibleBuiltIndices(
        items: [AssetItem],
        cached: GridDragController.CachedGridLayout,
        low: CGFloat,
        high: CGFloat,
        pinned: Set<String>,
        keep: Set<String>,
        resizeKeep: Set<Int> = []
    ) -> [Int] {
        let frames = cached.result.frames
        var built = AssetGalleryLayout.indicesInBand(
            frames: frames,
            mode: cached.key.mode,
            columns: cached.key.columns,
            spacing: 14,
            masonryPlan: cached.masonryPlan,
            low: low,
            high: high
        )
        if pinned.isEmpty && keep.isEmpty && resizeKeep.isEmpty {
            return built
        }
        var seen = Set(built)
        var addedExtra = false
        for i in resizeKeep where i >= 0 && i < items.count {
            if seen.insert(i).inserted {
                built.append(i)
                addedExtra = true
            }
        }
        for id in pinned {
            if let i = cached.indexByID[id], i < items.count, seen.insert(i).inserted {
                built.append(i)
                addedExtra = true
            }
        }
        for id in keep {
            if let i = cached.indexByID[id], i < items.count, seen.insert(i).inserted {
                built.append(i)
                addedExtra = true
            }
        }
        if addedExtra {
            built.sort()
        }
        return built
    }

    private func recordSettledHeight(_ height: CGFloat) {
        if dragController.settledContentHeight != height {
            dragController.settledContentHeight = height
        }
    }
}
