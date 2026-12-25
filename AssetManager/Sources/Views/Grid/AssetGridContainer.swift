import SwiftUI

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore
    /// The view shown before this update; it still holds the old value while a folder switch is drawn.
    @ViewState private var shownSelection: SidebarSelection?
    @ViewState private var crossWindowDropAction: ResolvedDropAction? = nil
    @ViewState private var dropArrivalOpacity: Double = 1.0
    private var dragController: GridDragController { library.drag }

    var body: some View {
        let isTrashEmpty = library.selection == .trash && library.trashedCount == 0
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ZStack {
            if library.filteredAssets.isEmpty {
                if library.isScanning {
                    ScanLoadingView(library: library)
                } else {
                    emptyStateView
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                }
            } else {
                let liftingOut = library.selection == .trash && library.isRestoringAllTrash
                let lift = Self.trashLift(liftingOut: liftingOut, reduceMotion: reduceMotion)
                Group {
                    if NativeGridFeature.isEnabled {
                        NativeGridScroller(
                            library: library,
                            columns: library.renderedGridColumns,
                            crossWindowDropAction: $crossWindowDropAction
                        )
                    } else {
                        GridScroller(library: library, columns: library.renderedGridColumns)
                    }
                }
                .background(StudioTheme.bgCanvas)
                .overlay(alignment: .top) {
                    PreviewPrepBar(library: library)
                }
                .scaleEffect(lift.scale)
                .offset(y: lift.offsetY)
                .opacity(liftingOut ? 0 : 1)
                .allowsHitTesting(!liftingOut)
                .animation(.easeOut(duration: 0.22), value: liftingOut)
                .background {
                    ColumnCommitObserver(library: library)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    if library.core.dragCoordinator.activeDrag?.sourceSessionID == library.sessionID {
                        library.core.dragCoordinator.finishDrag(accepted: false)
                    }
                    if dragController.draggingID != nil {
                        dragController.endDrag()
                    }
                }
            }
        }
        .opacity(dropArrivalOpacity)
        .background(StudioTheme.bgCanvas)
        .overlay {
            CrossWindowDropOverlay(action: crossWindowDropAction, reduceMotion: reduceMotion)
        }
        .onDrop(
            of: [.assetManagerID],
            delegate: CrossWindowGridDropDelegate(
                library: library,
                activeDropAction: $crossWindowDropAction
            )
        )
        .animation(
            Self.fadesTrashEmptyState(from: shownSelection, to: library.selection) ? .easeOut(duration: 0.2) : nil,
            value: isTrashEmpty
        )
        .onChange(of: library.selection, initial: true) { _, selection in
            shownSelection = selection
            crossWindowDropAction = nil
        }
        .onChange(of: library.dropArrivalToken) { _, _ in
            guard !reduceMotion else { return }
            dropArrivalOpacity = 0.86
            withAnimation(GridMotion.dropArrival) {
                dropArrivalOpacity = 1.0
            }
        }
    }

    /// Restore All's lift. Reduce Motion keeps the fade and drops the movement.
    nonisolated static func trashLift(liftingOut: Bool, reduceMotion: Bool) -> (scale: CGFloat, offsetY: CGFloat) {
        liftingOut && !reduceMotion ? (0.97, -14) : (1, 0)
    }

    /// "Trash is empty" fades only while Trash stays on screen. Switching folders is always instant.
    nonisolated static func fadesTrashEmptyState(from shown: SidebarSelection?, to selection: SidebarSelection) -> Bool {
        shown == .trash && selection == .trash
    }

    enum EmptyStateKind: Equatable {
        case searchNoMatches(query: String)
        case offlineRoot(StorageRoot)
        case offlineDevice(name: String, roots: [StorageRoot])
        case emptyFavorites
        case emptyRecent
        case emptyTrash
        case emptyLibraryFolder
        case emptySourceFolder(name: String, roots: [StorageRoot])
        case emptyLibrary
    }

    nonisolated static func resolveEmptyState(
        selection: SidebarSelection,
        searchQuery: String,
        roots: [StorageRoot],
        devices: [StorageDevice],
        isRootAccessible: (StorageRoot) -> Bool
    ) -> EmptyStateKind {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            return .searchNoMatches(query: trimmedQuery)
        }
        switch selection {
        case .favorites:
            return .emptyFavorites
        case .recent:
            return .emptyRecent
        case .trash:
            return .emptyTrash
        case .libraryFolder:
            return .emptyLibraryFolder
        case .root(let rootID):
            if let root = roots.first(where: { $0.id == rootID }) {
                return isRootAccessible(root)
                    ? .emptySourceFolder(name: root.name, roots: [root])
                    : .offlineRoot(root)
            }
            return .emptyLibrary
        case .folder(let folderURL, let rootID):
            if let root = roots.first(where: { $0.id == rootID }) {
                if !isRootAccessible(root) {
                    return .offlineRoot(root)
                }
                return .emptySourceFolder(name: folderURL.lastPathComponent, roots: [root])
            }
            return .emptySourceFolder(name: folderURL.lastPathComponent, roots: [])
        case .device(let deviceID):
            if let device = devices.first(where: { $0.id == deviceID }) {
                let anyReachable = device.roots.contains(where: isRootAccessible)
                return anyReachable
                    ? .emptySourceFolder(name: device.name, roots: device.roots)
                    : .offlineDevice(name: device.name, roots: device.roots)
            }
            return .emptyLibrary
        case .allAssets, .downloads, .settings:
            return .emptyLibrary
        }
    }

    private var emptyStateView: some View {
        let kind = Self.resolveEmptyState(
            selection: library.selection,
            searchQuery: library.searchQuery,
            roots: library.roots,
            devices: library.devices,
            isRootAccessible: { library.isRootAccessible($0) }
        )

        let iconName: String
        let iconColor: Color
        let title: String
        let subtitle: String
        switch kind {
        case .searchNoMatches(let query):
            iconName = "magnifyingglass"
            iconColor = StudioTheme.textMuted
            title = "No matches for \"\(query)\""
            subtitle = "Try a different filename, file extension, or source URL"
        case .offlineRoot(let root):
            iconName = "externaldrive.badge.xmark"
            iconColor = StudioTheme.accentOffline
            title = "\"\(root.name)\" is offline"
            subtitle = root.kind == .local
                ? "This folder was moved or removed on disk. Relocate it to keep your favorites and custom order."
                : "Reconnect your drive or NAS share, then refresh to load its files."
        case .offlineDevice(let name, _):
            iconName = "externaldrive.badge.xmark"
            iconColor = StudioTheme.accentOffline
            title = "\"\(name)\" is offline"
            subtitle = "Reconnect this drive or NAS share, then refresh to load its files."
        case .emptyFavorites:
            iconName = "star"
            iconColor = StudioTheme.textMuted
            title = "No favorites yet"
            subtitle = "Press F on any selected photo or video, or right-click and choose Add to Favorites."
        case .emptyRecent:
            iconName = "clock"
            iconColor = StudioTheme.textMuted
            title = "No recent assets"
            subtitle = "Photos and videos modified in the last 7 days will appear here automatically."
        case .emptyTrash:
            iconName = "trash"
            iconColor = StudioTheme.textMuted
            title = "Trash is empty"
            subtitle = "Items moved to Trash stay here until you restore them or empty Trash."
        case .emptyLibraryFolder:
            iconName = "folder"
            iconColor = StudioTheme.textMuted
            title = "This folder is empty"
            subtitle = "Drag assets onto this folder in the sidebar, or right-click any asset and choose Add to Folder."
        case .emptySourceFolder(let name, _):
            iconName = "folder"
            iconColor = StudioTheme.textMuted
            title = "No media in \"\(name)\""
            subtitle = "Add images or videos to this folder, or press ⌘D to download directly into it."
        case .emptyLibrary:
            iconName = "photo.on.rectangle.angled"
            iconColor = StudioTheme.textMuted
            title = "No assets yet"
            subtitle = "Add a local folder, mount your NAS share, or press ⌘D to download from a URL."
        }

        return VStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(iconColor)
                .padding(.bottom, 2)

            Text(title)
                .font(StudioTheme.ui(15, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)

            Text(subtitle)
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    emptyStateActions(for: kind)
                }
                VStack(spacing: 8) {
                    emptyStateActions(for: kind)
                }
            }
            .padding(.top, 8)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.bgCanvas)
    }

    @ViewBuilder
    private func emptyStateActions(for kind: EmptyStateKind) -> some View {
        switch kind {
        case .offlineRoot(let root):
            EmptyStatePrimaryButton(title: "Refresh") {
                Task {
                    await library.remapRemountedVolumesAsync()
                    if let updated = library.roots.first(where: { $0.id == root.id }) {
                        await library.refresh(roots: [updated])
                    }
                }
            }
            EmptyStateSecondaryButton(title: "Relocate Folder…") {
                library.relocateStorageRootViaPanel(root)
            }
        case .offlineDevice(_, let roots):
            if !roots.isEmpty {
                EmptyStatePrimaryButton(title: "Refresh") {
                    Task { await library.refresh(roots: roots) }
                }
            }
        case .emptySourceFolder(_, let roots):
            if !roots.isEmpty {
                EmptyStateSecondaryButton(title: "Refresh") {
                    Task { await library.refresh(roots: roots) }
                }
            }
        case .emptyLibrary:
            EmptyStatePrimaryButton(title: "Add Storage Folder") {
                library.addStorageRootViaPanel()
            }
        case .searchNoMatches, .emptyFavorites, .emptyRecent, .emptyTrash, .emptyLibraryFolder:
            EmptyView()
        }
    }
}

/// Observation-isolated size-slider listener so dragging the column slider never rebuilds
/// `AssetGridContainer.body` or `GridScroller.body` until a column step actually commits.
/// Folder switches update `library.renderedGridColumns` synchronously in `applyViewSettings()`,
/// so the new folder opens in its saved column count on Frame 1 without a stale-column crossfade.
private struct ColumnCommitObserver: View {
    let library: LibraryStore
    @ViewState private var columnCommitTask: Task<Void, Never>?
    private var dragController: GridDragController { library.drag }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onAppear {
                if library.renderedGridColumns != library.gridColumnCount {
                    library.renderedGridColumns = library.gridColumnCount
                }
            }
            .onDisappear {
                columnCommitTask?.cancel()
                columnCommitTask = nil
            }
            .onChange(of: library.currentViewKey) { _, _ in
                columnCommitTask?.cancel()
                columnCommitTask = nil
                if library.renderedGridColumns != library.gridColumnCount {
                    library.renderedGridColumns = library.gridColumnCount
                }
            }
            .onChange(of: library.isSizeSliderDragging) { _, dragging in
                // Letting go of the size slider rearranges at once if it hadn't yet.
                if !dragging { commitColumns(library.gridColumnCount) }
            }
            .onChange(of: library.gridColumnCount) { _, targetCols in
                // Folder switches & `.board` restores already set `renderedGridColumns` synchronously
                // inside `applyViewSettings()` — skip the timer and never crossfade across folders.
                if targetCols == library.renderedGridColumns {
                    columnCommitTask?.cancel()
                    columnCommitTask = nil
                    return
                }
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
    }

    /// Moves to a new column count; the grid scrolls with the cards' own spring so the top card holds
    /// still while the rest glide (see keepTopCard).
    private func commitColumns(_ targetCols: Int) {
        columnCommitTask?.cancel()
        columnCommitTask = nil
        guard targetCols != library.renderedGridColumns else { return }
        let from = library.renderedGridColumns
        let change = {
            library.renderedGridColumns = targetCols
        }
        if let crossfade = dragController.crossfadeColumns {
            crossfade(from, targetCols, change)
        } else {
            change()
        }
    }
}

private struct EmptyStatePrimaryButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12.5, weight: .medium))
                .foregroundStyle(StudioTheme.bgCanvas)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    StudioTheme.textPrimary.opacity(isHovered ? 0.90 : 1.0),
                    in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct EmptyStateSecondaryButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(isHovered ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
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
        let liveFrames: [CGRect]? = (mode.wholePictures && !(mode == .mosaic && cached.mosaicPlan != nil))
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
            if mode == .mosaic, let plan = cached.mosaicPlan {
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
            mosaicPlan: cached.mosaicPlan,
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

        let canvasMinHeight = max(
            100,
            settledHeight <= viewH + 120
                ? max(minCanvasHeight, dragController.gridViewport.height)
                : minCanvasHeight
        )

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
            mosaicPlan: cached.mosaicPlan,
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
                    isHidden: hiddenIDs.contains(item.id) || (!glideHidden.isEmpty && glideHidden.contains(item.id)),
                    isInViewport: zone == .visible,
                    initialZone: zone
                )
                .equatable()
                .id(item.id)
                .zIndex(selectedIDs.contains(item.id) ? 2 : 0)
            }
        }
        .animation(nil, value: library.currentViewKey)
        .modifier(GridRevealModifier(token: library.gridRevealToken))
        .overlay(alignment: .topLeading) {
            GridHoverOverlay(library: library)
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
        .onGeometryChange(for: CGFloat.self) { geo in
            max(100, geo.size.width)
        } action: { oldWidth, newWidth in
            library.gridLayoutWidth = newWidth
            if oldWidth > 100, abs(newWidth - oldWidth) > 0.25 {
                if dragController.hoveredID != nil {
                    dragController.hoveredID = nil
                    dragController.hoveredStep = nil
                }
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
            minHeight: canvasMinHeight,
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

/// Full-viewport destination grid outline + bottom-center floating action pill shown when dragging
/// items from another window onto a collection, Favorites, or Trash grid canvas (Emil Kowalski
/// 140ms strong ease-out, never scaling from 0, zero layout shift, full Reduce Motion parity).
private struct CrossWindowDropOverlay: View {
    let action: ResolvedDropAction?
    let reduceMotion: Bool

    var body: some View {
        let active = (action?.isAllowed == true) ? action : nil
        ZStack(alignment: .bottom) {
            if active != nil {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .stroke(StudioTheme.accentFocus.opacity(0.65), lineWidth: 1.5)
                    .padding(6)
                    .transition(.opacity)
            }

            if let active, let label = active.pillLabel {
                HStack(spacing: 8) {
                    if let icon = active.pillIcon {
                        Image(systemName: icon)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(StudioTheme.accentFocus)
                    }
                    Text(label)
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(StudioTheme.bgSurface.opacity(0.96))
                        .overlay(
                            Capsule()
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.45), radius: 14, y: 6)
                )
                .padding(.horizontal, 20)
                .padding(.bottom, 22)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .opacity.combined(with: .scale(scale: 0.96))
                )
            }
        }
        .animation(GridMotion.dragHighlight, value: active)
        .allowsHitTesting(false)
    }
}

/// Full-viewport cross-window grid drop delegate covering populated grids, empty states, padding,
/// and margins. Same-window drags are handled by the inner `GridReorderDropDelegate`.
@MainActor
private struct CrossWindowGridDropDelegate: DropDelegate {
    let library: LibraryStore
    @Binding var activeDropAction: ResolvedDropAction?

    private var destination: CrossWindowDropDestination {
        .gridCanvas(
            targetSessionID: library.sessionID,
            targetSelection: library.selection,
            targetSearchActive: !library.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    private func resolvedCrossWindowAction() -> ResolvedDropAction? {
        let coordinator = library.core.dragCoordinator
        guard let active = coordinator.activeDrag,
              active.sourceSessionID != library.sessionID else {
            return nil
        }
        return coordinator.resolve(destination: destination, in: library)
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.assetManagerID]),
              let action = resolvedCrossWindowAction() else {
            return false
        }
        return action.isAllowed
    }

    func dropEntered(info: DropInfo) {
        updateTarget(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateTarget(info: info)
    }

    @discardableResult
    private func updateTarget(info: DropInfo) -> DropProposal {
        guard info.hasItemsConforming(to: [.assetManagerID]),
              let action = resolvedCrossWindowAction(),
              action.isAllowed else {
            if activeDropAction != nil { activeDropAction = nil }
            return DropProposal(operation: .forbidden)
        }
        library.core.dragCoordinator.noteHoveredWindow(library.sessionID)
        if activeDropAction != action {
            activeDropAction = action
        }
        return DropProposal(operation: action.dropOperation)
    }

    func dropExited(info: DropInfo) {
        activeDropAction = nil
        library.core.dragCoordinator.clearHoveredWindow(library.sessionID)
    }

    func performDrop(info: DropInfo) -> Bool {
        activeDropAction = nil
        guard info.hasItemsConforming(to: [.assetManagerID]),
              let active = library.core.dragCoordinator.activeDrag,
              active.sourceSessionID != library.sessionID else {
            return false
        }
        return library.core.dragCoordinator.performDrop(destination: destination, in: library)
    }
}
