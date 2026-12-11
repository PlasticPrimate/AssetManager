import AppKit
import Foundation
import Observation
import SwiftUI

enum GridNavDirection {
    case left, right, up, down
}

/// What a scan is doing, for the loading screen shown while a newly added folder is scanned.
struct ScanProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case finding   // listing the files (total not known yet)
        case reading   // reading each new picture's size
        case preparing // making the first screenful of previews so the grid opens filled in
    }
    var phase: Phase
    var done: Int
    var total: Int
}

/// Small copies being made ahead of time for newly added pictures (the slim bar at the top of the grid).
struct PreviewPrepProgress: Equatable {
    var done: Int
    var total: Int
}

struct ToastNotice: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let icon: String?
    let undoLabel: String?
    let isError: Bool
}

enum UtilityPane: Equatable {
    case downloads
    case settings
}

@MainActor
@Observable
final class LibraryStore {
    var roots: [StorageRoot] = [] {
        didSet { devicesVersion &+= 1; invalidateFilteredData() }
    }
    /// Cached online/offline status per storage root, updated off the main thread so SwiftUI views never
    /// issue synchronous SMB `stat()` calls while rendering the sidebar, toolbar, or inspector.
    var rootReachability: [UUID: Bool] = [:] {
        didSet { devicesVersion &+= 1 }
    }
    var subfoldersByRoot: [UUID: [FolderNode]] = [:]
    var allAssets: [AssetItem] = [] {
        didSet { invalidateFilteredData(); assetsVersion &+= 1 }
    }
    var favoritePaths: Set<String> = [] {
        didSet { invalidateFilteredData() }
    }
    /// Full-size floating overlay pane (Settings or Downloads) shown over the dimmed workspace so the
    /// grid stays mounted underneath with zero scroll or selection loss.
    var activeUtilityPane: UtilityPane? = nil {
        didSet {
            if activeUtilityPane != nil {
                isSortMenuOpen = false
                isLayoutMenuOpen = false
                drag.hoveredID = nil
                drag.hoveredStep = nil
            }
        }
    }

    func openUtilityPane(_ pane: UtilityPane) {
        withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.18)) {
            activeUtilityPane = pane
        }
    }

    func returnFromUtilityView() {
        withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.16)) {
            activeUtilityPane = nil
        }
        if selection == .downloads || selection == .settings {
            selection = lastLibrarySelection
        }
    }

    /// Remembers the last non-utility folder/view so closing Settings or Downloads returns right back to it.
    @ObservationIgnored var lastLibrarySelection: SidebarSelection = .allAssets

    var selection: SidebarSelection = .allAssets {
        didSet {
            if oldValue != selection {
                if oldValue != .downloads && oldValue != .settings {
                    lastLibrarySelection = oldValue
                }
                pendingOpenWaitTask?.cancel()
                pendingOpenWaitTask = nil
                isSortMenuOpen = false
                isLayoutMenuOpen = false
                drag.scrollOffsetY = 0
                drag.builtWindow = nil
                applyViewSettings()
                resolveFilteredListVersion()
                gridRevealToken += 1
                syncBoard()
                // Kick off top-of-folder thumbnail preheat immediately on the click tick.
                let items = filteredAssets
                if !items.isEmpty {
                    let visible = Array(items.prefix(28))
                    let ahead = Array(items.dropFirst(28).prefix(84))
                    ThumbnailCache.shared.updateRollingSmallPreheat(visible: visible, ahead: ahead)
                }
            }
        }
    }
    var viewMode: GridViewMode = .masonry {
        didSet {
            guard oldValue != viewMode, !isApplyingViewSettings else { return }
            drag.keepTopCardAcrossMode?(oldValue)
            saveViewSettings()
        }
    }

    // MARK: Layout and Sort per folder

    /// Each folder and view remembers its own Layout and Sort, like Finder's per-folder view options
    /// (owner, v0.5.154). Saved only when chosen there; a folder never set shows what was last on screen.
    @ObservationIgnored var viewSettings: [String: StoredViewSettings] = [:]
    /// True while a folder's saved Layout and Sort are put back: no glide, and nothing saved.
    @ObservationIgnored var isApplyingViewSettings = false

    func applyViewSettings() {
        guard let saved = viewSettings[currentViewKey] else { return }
        isApplyingViewSettings = true
        // The folder's own fade-in shows the change; the layout glide would move the old folder's cards.
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            if let mode = GridViewMode(rawValue: saved.mode) { viewMode = mode }
            if let sort = AssetSortOrder(rawValue: saved.sort) { sortOrder = sort }
        }
        isApplyingViewSettings = false
    }

    func saveViewSettings() {
        guard !isApplyingViewSettings else { return }
        viewSettings[currentViewKey] = StoredViewSettings(mode: viewMode.rawValue, sort: sortOrder.rawValue)
        markBoardChanged([.settings])
        persistViewSettings()
    }

    func persistViewSettings() {
        catalog.saveViewSettings(viewSettings)
    }
    var isSortMenuOpen = false {
        didSet {
            if isSortMenuOpen {
                drag.hoveredID = nil
                drag.hoveredStep = nil
            }
        }
    }
    var isLayoutMenuOpen = false {
        didSet {
            if isLayoutMenuOpen {
                drag.hoveredID = nil
                drag.hoveredStep = nil
            }
        }
    }
    /// True whenever a modal overlay (Sort/Layout toolbar menu, floating Settings/Downloads pane,
    /// or Lightbox/hero zoom) sits above the grid so AppKit ignores hover, clicks, drags, and context menus.
    var isGridInteractionBlocked: Bool {
        isSortMenuOpen || isLayoutMenuOpen || activeUtilityPane != nil || lightboxAssetID != nil || heroZoom != nil
    }
    /// Changes whenever the user picks a sort or opens another folder, in the same update as the
    /// new order, so the tiles hide and replay their entrance without a flash of the new layout.
    var gridRevealToken = 0 {
        didSet { gridRevealDate = Date() }
    }
    /// When the current fade-in started. Cards built later (scrolled into view) skip the fade.
    @ObservationIgnored var gridRevealDate = Date()
    var sortOrder: AssetSortOrder = .dateNewest {
        didSet {
            if !isApplyingViewSettings {
                resolveFilteredListVersion()
                persistUIState()
            }
            if oldValue != sortOrder { saveViewSettings() }
        }
    }
    var sidebarWidth: CGFloat = 240
    var inspectorWidth: CGFloat = 296
    var searchQuery: String = "" {
        didSet { resolveFilteredListVersion() }
    }
    @ObservationIgnored var selectionPreloadTask: Task<Void, Never>?
    var selectedAssetID: String? {
        didSet {
            guard selectedAssetID != oldValue else { return }
            preloadSelectedAssetIfLocal()
        }
    }

    /// Quietly warms the selected card into RAM so click 2 of a double-click (or Space) opens at 0 ms.
    /// Reads full-res only for local-drive images; for NAS items, only warms an already-saved local SSD copy.
    func preloadSelectedAssetIfLocal() {
        selectionPreloadTask?.cancel()
        selectionPreloadTask = nil
        guard lightboxAssetID == nil,
              let item = selectedAsset,
              item.mediaType == .image,
              ThumbnailCache.shared.syncFullImage(for: item) == nil else { return }
        let isLocalFile = Self.isLocalFastPath(item: item, roots: roots)
        selectionPreloadTask = Task(priority: .userInitiated) {
            if isLocalFile {
                _ = await ThumbnailCache.shared.fullImage(for: item, lane: .viewer)
            } else if ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: ThumbnailCache.largeTier) == nil {
                _ = await ThumbnailCache.shared.thumbnail(
                    for: item, maxPixelSize: CGFloat(ThumbnailCache.largeTier),
                    lane: .viewer, generate: false, highPriority: true
                )
            }
        }
    }

    nonisolated static func isLocalFastPath(item: AssetItem, roots: [StorageRoot]) -> Bool {
        if item.url.path.hasPrefix("/Volumes/") { return false }
        if let root = roots.first(where: { $0.id == item.rootID }) {
            return root.kind == .local
        }
        return true
    }
    var lightboxAssetID: String? {
        didSet {
            if lightboxAssetID != nil {
                isSortMenuOpen = false
                isLayoutMenuOpen = false
            }
            if pendingHeroOpen?.assetID != lightboxAssetID { pendingHeroOpen = nil }
        }
    }
    /// The picture zooming between a card and the viewer (HeroZoom.swift). Changes only at the
    /// start, a turn-around and the end of a flight, never per frame.
    var heroZoom: HeroZoom?
    /// Progressive higher-res texture swapped into `HeroZoomLayer` mid-flight without disturbing animation state.
    var heroZoomImage: NSImage?
    /// The picture in flight, so the viewer hides its own copy. Cards don't watch this (see HeroCardGap).
    var heroHiddenID: String?
    /// In-flight open preload started at click time so local SSD / cached 1,600px copies sharpen mid-zoom.
    @ObservationIgnored var heroPreloadTask: Task<Void, Never>?
    /// Bounded (≤150ms) pre-zoom wait for local-drive images so the open animation starts at full resolution.
    @ObservationIgnored var pendingOpenWaitTask: Task<Void, Never>?
    /// Grid scroll position when a closing flight began; scrolling away from it ends the flight.
    @ObservationIgnored var heroScrollStart: CGFloat?
    /// Pending target waiting for `HeroZoomLayer` to mount at `from` before starting the animated flight.
    @ObservationIgnored var pendingHeroFlight: PendingHeroFlight?
    /// Flight ID whose Frame 0 (`from`) has been committed to Core Animation by `HeroZoomLayer`.
    @ObservationIgnored var heroLayerMountedFlightID: UUID?
    var pendingHeroOpen: PendingHeroOpen?
    /// Written by the viewer so a close knows where its picture is. Not watched by any view.
    @ObservationIgnored var lightboxStageFrame: CGRect?
    /// The exact image currently displayed in the viewer, keyed by asset ID, so closing always
    /// flies the sharp on-screen texture even if `fullImageCache` evicted it. Not watched by any view.
    @ObservationIgnored var activeLightboxImage: (assetID: String, image: NSImage)?
    @ObservationIgnored var lightboxIsChromeless = false
    /// Zoomed in, cropping or rotated: the picture isn't at its plain fitted spot, so close fades instead.
    @ObservationIgnored var lightboxBlocksZoomBack = false
    /// True while Lightbox crop overlay is open so Space doesn't accidentally dismiss the viewer.
    @ObservationIgnored var isLightboxCropping = false
    var isSidebarVisible: Bool = true
    /// In macOS full screen the traffic lights only show in macOS's slide-down bar, so the room kept
    /// for them at the top left is given back to the interface. Set as the transition starts.
    var isWindowFullScreen = false
    /// Where the sidebar button sits: just right of the traffic lights, or at the edge in full screen.
    var sidebarButtonLeading: CGFloat { isWindowFullScreen ? 16 : 82 }
    /// Room the top bars keep at the left for the traffic lights + sidebar button (sidebar hidden).
    var topBarLeadingClearance: CGFloat { sidebarButtonLeading + 20 }
    var isInspectorVisible: Bool = false {
        didSet {
            if oldValue != isInspectorVisible {
                endHeroZoomNow()
            }
        }
    }
    /// Scans in progress (several can overlap, e.g. a download finishing during a refresh).
    var activeScans = 0
    var isScanning: Bool { activeScans > 0 }
    /// Progress of the latest scan. Only the loading screen watches this.
    var scanProgress: ScanProgress?
    /// Progress of making small copies ahead of time. Only the slim bar watches this.
    var previewPrep: PreviewPrepProgress?
    @ObservationIgnored var previewPrepTask: Task<Void, Never>?
    @ObservationIgnored var microWarmTask: Task<Void, Never>?
    @ObservationIgnored var scanToken = 0
    /// Per-root scan generation so an older slow scan can never replace a newer scan's results.
    @ObservationIgnored var scanGenerationByRoot: [UUID: Int] = [:]
    var focusSearchTrigger: Int = 0
    var pendingSearchFocus: Bool = false
    var keyboardNavTrigger: Int = 0
    var lightboxZoomTrigger: Int = 0
    var pendingLightboxZoomDelta: Double = 0
    /// Live grid width, updated on every frame while the sidebar/Inspector slide. Deliberately not
    /// observed: the cards must not rebuild on every frame of those animations (that made them sluggish).
    @ObservationIgnored var gridLayoutWidth: CGFloat = 1000 {
        didSet { schedulePreviewWidthUpdate() }
    }
    /// The grid width once it has stopped changing; cards pick their preview size from this.
    var previewLayoutWidth: CGFloat = 1000
    /// True while the user is actively dragging a window edge so settled preview width waits for release.
    @ObservationIgnored var isWindowLiveResizing = false
    @ObservationIgnored var previewWidthTask: Task<Void, Never>?
    @ObservationIgnored var hasMeasuredGridWidth = false

    func beginWindowLiveResize() {
        isWindowLiveResizing = true
        previewWidthTask?.cancel()
    }

    func endWindowLiveResize() {
        isWindowLiveResizing = false
        schedulePreviewWidthUpdate(delayMs: 60)
    }

    func schedulePreviewWidthUpdate(delayMs: Int = 250) {
        previewWidthTask?.cancel()
        guard hasMeasuredGridWidth else {
            hasMeasuredGridWidth = true
            previewLayoutWidth = gridLayoutWidth
            return
        }
        guard !isWindowLiveResizing else { return }
        previewWidthTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled, !self.isWindowLiveResizing else { return }
            if abs(self.previewLayoutWidth - self.gridLayoutWidth) > 0.5 {
                self.previewLayoutWidth = self.gridLayoutWidth
            }
        }
    }
    var renderedGridColumns: Int = 4
    /// Pointer position when arrow-key navigation last moved the selection. While the pointer stays there,
    /// tiles scrolling underneath it don't light up their hover state (no flashing).
    @ObservationIgnored var hoverFrozenAt: NSPoint?
    /// Shared so the lifted tile can be drawn at window level (above sidebar/inspector), not clipped by the grid.
    let drag = GridDragController()
    var lastSelectionPreservingTap: TimeInterval = 0
    var renamingAsset: AssetItem?
    var renamingDevice: StorageDevice?
    var libraryFolderEditor: LibraryFolderEditorRequest?
    var customDeviceNames: [String: String] = [:] {
        didSet { devicesVersion &+= 1 }
    }
    var collapsedDeviceIDs: Set<String> = []
    var isSidebarLibraryExpanded: Bool = true
    var isSidebarSourcesExpanded: Bool = true
    /// Preserves the sidebar scroll offset across sidebar hide/show toggles without triggering view rebuilds.
    @ObservationIgnored var sidebarScrollOffsetY: CGFloat = 0
    var expandedFolderPaths: Set<String> = []
    var libraryFolders: [LibraryFolder] = [] {
        didSet { invalidateFilteredData() }
    }
    var libraryTopLevelOrder: [String] = BuiltInLibraryKind.allCases.map {
        LibrarySidebarItemID.builtIn($0).persistenceKey
    }
    var builtInCustomNames: [String: String] = [:]
    var hiddenBuiltIns: Set<String> = []
    var expandedLibraryFolderIDs: Set<UUID> = []
    @ObservationIgnored var draggingLibraryItemKey: String?
    var customOrderByView: [String: [String]] = [:] {
        didSet { invalidateFilteredData() }
    }
    var customNamesByPath: [String: String] = [:] {
        didSet { invalidateFilteredData() }
    }

    struct FilteredCacheKey: Hashable {
        let dataVersion: Int
        let viewKey: String
        let sortOrder: AssetSortOrder
        let searchQuery: String
    }

    struct FilteredCacheEntry {
        let key: FilteredCacheKey
        let listVersion: Int
        let items: [AssetItem]
    }

    // Saved results, so the sorted list and lookups aren't rebuilt on every read or folder switch.
    // `dataVersion` bumps only when underlying asset/folder/order data mutates; switching sidebar
    // folders restores a cached `listVersion` so both `filteredAssets` and `GridDragController`'s
    // layout LRU hit in O(1) with zero main-thread re-sort or re-layout.
    @ObservationIgnored var dataVersion = 0
    @ObservationIgnored var nextListVersionID = 1
    @ObservationIgnored var listVersion = 0
    @ObservationIgnored var filteredCacheLRU: [FilteredCacheEntry] = []
    @ObservationIgnored var columnMemoryVersion = 0
    @ObservationIgnored var mosaicRolesVersion = 0
    @ObservationIgnored var cachedListVersion = -1
    @ObservationIgnored var cachedList: [AssetItem] = []
    @ObservationIgnored var assetsVersion = 0
    @ObservationIgnored var cachedLookupVersion = -1
    @ObservationIgnored var cachedByID: [String: AssetItem] = [:]
    @ObservationIgnored var cachedCountByRoot: [UUID: Int] = [:]
    @ObservationIgnored var cachedCountByFolder: [String: Int] = [:]
    @ObservationIgnored var devicesVersion = 0
    @ObservationIgnored var cachedDevicesVersion = -1
    @ObservationIgnored var cachedDevices: [StorageDevice] = []

    func rebuildLookupsIfNeeded() {
        _ = allAssets // keep screens that read the lookups updating when files change
        guard cachedLookupVersion != assetsVersion else { return }
        var byID: [String: AssetItem] = [:]
        var counts: [UUID: Int] = [:]
        var folderCounts: [String: Int] = [:]
        var rootPathByID: [UUID: String] = [:]
        for root in roots {
            rootPathByID[root.id] = StorageDeviceResolver.normalizePath(root.path)
        }
        byID.reserveCapacity(allAssets.count)
        for item in allAssets {
            let path = item.id
            byID[path] = item
            counts[item.rootID, default: 0] += 1
            if let rootPath = rootPathByID[item.rootID] {
                let rootPrefix = rootPath + "/"
                var cursor = path[...]
                var guardDepth = 0
                while let slash = cursor.lastIndex(of: "/"), slash > cursor.startIndex, guardDepth < 64 {
                    cursor = cursor[..<slash]
                    if cursor == rootPath[...] { break }
                    if !cursor.hasPrefix(rootPrefix) { break }
                    folderCounts[String(cursor), default: 0] += 1
                    guardDepth += 1
                }
            }
        }
        cachedByID = byID
        cachedCountByRoot = counts
        cachedCountByFolder = folderCounts
        cachedLookupVersion = assetsVersion
    }
    var activeToast: ToastNotice?
    var orderSaveTask: Task<Void, Never>?
    var toastUndoAction: (@MainActor () -> Void)?
    var toastDismissTask: Task<Void, Never>?
    /// Discrete thumbnail size step (1 = 8 columns smallest ... 7 = 2 columns largest).
    var gridSizeStep: Double = 5
    /// True while the size slider is held: the grid rearranges only when it pauses or is let go.
    var isSizeSliderDragging = false

    func showToast(
        _ message: String,
        icon: String? = "checkmark.circle",
        undoLabel: String? = nil,
        isError: Bool = false,
        duration: Double? = nil,
        onUndo: (@MainActor () -> Void)? = nil
    ) {
        toastDismissTask?.cancel()
        let notice = ToastNotice(message: message, icon: icon, undoLabel: undoLabel, isError: isError)
        toastUndoAction = onUndo
        activeToast = notice

        let displaySeconds = duration ?? (undoLabel != nil ? 4.5 : 2.4)
        let noticeID = notice.id
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(displaySeconds))
            if !Task.isCancelled && activeToast?.id == noticeID {
                activeToast = nil
                toastUndoAction = nil
            }
        }
    }

    func triggerToastUndo() {
        let action = toastUndoAction
        dismissToast()
        action?()
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        activeToast = nil
        toastUndoAction = nil
    }

    func requestSearchFocus() {
        if lightboxAssetID != nil {
            endHeroZoomNow()
            lightboxAssetID = nil
        }
        if selection == .downloads || selection == .settings {
            selection = .allAssets
        }
        isSidebarVisible = true
        pendingSearchFocus = true
        focusSearchTrigger += 1
    }

    var gridColumnCount: Int {
        min(max(9 - Int(gridSizeStep.rounded()), 2), 8)
    }

    @ObservationIgnored let catalog: CatalogStore
    @ObservationIgnored nonisolated(unsafe) var volumeObservers: [NSObjectProtocol] = []
    @ObservationIgnored nonisolated(unsafe) var appActiveObserver: NSObjectProtocol?

    init(catalog: CatalogStore = CatalogStore(), startMonitoring: Bool = true) {
        self.catalog = catalog
        self.catalog.onWriteError = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showToast("Couldn't save changes to catalog", icon: "exclamationmark.triangle", isError: true)
            }
        }

        isApplyingViewSettings = true
        loadPersistedState()
        isApplyingViewSettings = false
        applyViewSettings()
        guard startMonitoring else { return }
        setupVolumeMonitoring()
        // Start decoding the first screenful of saved SSD thumbnails into RAM immediately, and warm
        // ~112px micro-thumbnails for the entire library in the background (100% local SSD, zero NAS reads)
        // so even rapid scrollbar drags never show a wall of placeholders.
        let initialPreheat = Array(filteredAssets.prefix(40))
        if !initialPreheat.isEmpty {
            Task.detached(priority: .userInitiated) {
                await ThumbnailCache.shared.preheatSmallThumbnails(for: initialPreheat, highPriority: true)
            }
        }
        warmMicroThumbnails()
        Task { await refreshAll() }
        startBoardSync()
    }

    deinit {
        boardTimer?.invalidate()
        for obs in volumeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
        }
    }

    var currentViewKey: String {
        switch selection {
        case .allAssets: return "all"
        case .recent: return "recent"
        case .favorites: return "favorites"
        case .downloads: return "downloads"
        case .settings: return "settings"
        case .libraryFolder(let id): return "libfolder:\(id.uuidString)"
        case .device(let id): return "device:\(id)"
        case .root(let id): return "root:\(id.uuidString)"
        case .folder(let url, _): return "folder:\(url.path)"
        }
    }

    // MARK: - Board sync, Masonry column memory, and Mosaic role state

    /// When each kind of arrangement was last changed, per view, by this Mac or adopted from another.
    @ObservationIgnored var boardStamps: [String: [String: BoardStamp]] = [:]
    @ObservationIgnored var boardWriteTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var boardReadInFlight = false
    @ObservationIgnored var boardSyncPending = false
    @ObservationIgnored nonisolated(unsafe) var boardTimer: Timer?
    /// Newest time seen, so a Mac whose clock runs behind still stamps its changes as newer.
    @ObservationIgnored var boardClock: Double = 0
    /// Views whose `.board` write failed (e.g. NAS offline) so they retry automatically once the NAS reconnects.
    @ObservationIgnored var dirtyBoardKeys: Set<String> = []

    /// This Mac's file name in every `.board` folder, made once and kept.
    @ObservationIgnored let boardFileName: String = {
        let defaultsKey = "AssetManager.BoardMacID.v1"
        if let saved = UserDefaults.standard.string(forKey: defaultsKey) { return "mac-\(saved).json" }
        let made = String(UUID().uuidString.prefix(8)).lowercased()
        UserDefaults.standard.set(made, forKey: defaultsKey)
        return "mac-\(made).json"
    }()

    // MARK: Remembered Masonry columns

    /// Masonry with Custom sort remembers each picture's column (per view and column count), so moving
    /// a picture only changes the column it left and the one it joined; shortest-column-first alone
    /// reshuffled whole columns after every move. New pictures go in the shorter nearest column. Another
    /// column count deals pictures out afresh; Tidy Columns forgets the memory for this view.
    var columnMemory: [String: [String: Int]] = [:] {
        didSet { columnMemoryVersion &+= 1 }
    }

    // MARK: Mosaic sizes chosen with − and +

    /// Mosaic: sizes chosen with the card's − and + buttons (0 small, 1 medium, 2 big), per view like the
    /// custom order. The size stays with the picture wherever it's moved.
    var mosaicRoles: [String: [String: Int]] = [:] {
        didSet { mosaicRolesVersion &+= 1 }
    }
}
