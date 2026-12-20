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

/// Optional launch configuration when spawning a new independent window (`⌘N`, `⌘`-click folder,
/// or right-click → "Open in New Window"). Each instance carries a unique `id` so repeated opens
/// of the same folder or PDF always spawn a fresh window rather than focusing an existing one.
struct WindowLaunchRequest: Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var selection: SidebarSelection? = nil
    var openAssetID: String? = nil

    init(id: UUID = UUID(), selection: SidebarSelection? = nil, openAssetID: String? = nil) {
        self.id = id
        self.selection = selection
        self.openAssetID = openAssetID
    }
}

/// Per-window session facade backed by a shared `LibraryCore`.
///
/// Every open window owns its own `LibraryStore` (independent folder/view, search, sort, layout,
/// thumbnail size, selection, Lightbox/PDF reader, HeroZoom, sidebar/inspector, menus, toasts,
/// drag controller, and hover-play controller) while forwarding shared library data, catalog
/// persistence, scans, and `.board` sync to `core`.
@MainActor
@Observable
final class LibraryStore {
    nonisolated static let nasReadOnlyDefaultsKey = "AssetManager.NASReadOnly.v1"
    static let libraryFolderViewPrefix = "libfolder:"

    @ObservationIgnored let sessionID = UUID()
    @ObservationIgnored let core: LibraryCore
    @ObservationIgnored weak var hostWindow: NSWindow?

    // MARK: - Shared Library Forwarding (Observation-Selective via `core`)

    var roots: [StorageRoot] {
        get { core.roots }
        set { core.roots = newValue }
    }
    var rootReachability: [UUID: Bool] {
        get { core.rootReachability }
        set { core.rootReachability = newValue }
    }
    var subfoldersByRoot: [UUID: [FolderNode]] {
        get { core.subfoldersByRoot }
        set { core.subfoldersByRoot = newValue }
    }
    var allAssets: [AssetItem] {
        get { core.allAssets }
        set { core.allAssets = newValue }
    }
    var favoritePaths: Set<String> {
        get { core.favoritePaths }
        set { core.favoritePaths = newValue }
    }
    var trashedPaths: Set<String> {
        get { core.trashedPaths }
        set { core.trashedPaths = newValue }
    }
    var trashedSnapshotsByPath: [String: TrashFileSnapshot] {
        get { core.trashedSnapshotsByPath }
        set { core.trashedSnapshotsByPath = newValue }
    }
    var trashFingerprintTask: Task<Void, Never>? {
        get { core.trashFingerprintTask }
        set { core.trashFingerprintTask = newValue }
    }
    var onTrashSnapshotPersisted: ((String) -> Void)? {
        get { core.onTrashSnapshotPersisted }
        set { core.onTrashSnapshotPersisted = newValue }
    }
    var isRestoringAllTrash: Bool {
        get { core.isRestoringAllTrash }
        set { core.isRestoringAllTrash = newValue }
    }
    var isEmptyingTrash: Bool { core.isEmptyingTrash }
    var nasReadOnly: Bool {
        get { core.nasReadOnly }
        set { core.nasReadOnly = newValue }
    }
    var activeScans: Int {
        get { core.activeScans }
        set { core.activeScans = newValue }
    }
    var isScanning: Bool { core.isScanning }
    var scanProgress: ScanProgress? {
        get { core.scanProgress }
        set { core.scanProgress = newValue }
    }
    var previewPrep: PreviewPrepProgress? {
        get { core.previewPrep }
        set { core.previewPrep = newValue }
    }
    var previewPrepTask: Task<Void, Never>? {
        get { core.previewPrepTask }
        set { core.previewPrepTask = newValue }
    }
    var microWarmTask: Task<Void, Never>? {
        get { core.microWarmTask }
        set { core.microWarmTask = newValue }
    }
    var colorKeyByPath: [String: UInt32] {
        get { core.colorKeyByPath }
        set { core.colorKeyByPath = newValue }
    }
    var colorWarmTask: Task<Void, Never>? {
        get { core.colorWarmTask }
        set { core.colorWarmTask = newValue }
    }
    var scanToken: Int {
        get { core.scanToken }
        set { core.scanToken = newValue }
    }
    var scanGenerationByRoot: [UUID: Int] {
        get { core.scanGenerationByRoot }
        set { core.scanGenerationByRoot = newValue }
    }
    var customDeviceNames: [String: String] {
        get { core.customDeviceNames }
        set { core.customDeviceNames = newValue }
    }
    var collapsedDeviceIDs: Set<String> {
        get { core.collapsedDeviceIDs }
        set { core.collapsedDeviceIDs = newValue }
    }
    var isSidebarLibraryExpanded: Bool {
        get { core.isSidebarLibraryExpanded }
        set { core.isSidebarLibraryExpanded = newValue }
    }
    var isSidebarSourcesExpanded: Bool {
        get { core.isSidebarSourcesExpanded }
        set { core.isSidebarSourcesExpanded = newValue }
    }
    var expandedFolderPaths: Set<String> {
        get { core.expandedFolderPaths }
        set { core.expandedFolderPaths = newValue }
    }
    var libraryFolders: [LibraryFolder] {
        get { core.libraryFolders }
        set { core.libraryFolders = newValue }
    }
    var libraryTopLevelOrder: [String] {
        get { core.libraryTopLevelOrder }
        set { core.libraryTopLevelOrder = newValue }
    }
    var builtInCustomNames: [String: String] {
        get { core.builtInCustomNames }
        set { core.builtInCustomNames = newValue }
    }
    var hiddenBuiltIns: Set<String> {
        get { core.hiddenBuiltIns }
        set { core.hiddenBuiltIns = newValue }
    }
    var expandedLibraryFolderIDs: Set<UUID> {
        get { core.expandedLibraryFolderIDs }
        set { core.expandedLibraryFolderIDs = newValue }
    }
    var draggingLibraryItemKey: String? {
        get { core.draggingLibraryItemKey }
        set { core.draggingLibraryItemKey = newValue }
    }
    var customOrderByView: [String: [String]] {
        get { core.customOrderByView }
        set { core.customOrderByView = newValue }
    }
    var customNamesByPath: [String: String] {
        get { core.customNamesByPath }
        set { core.customNamesByPath = newValue }
    }
    var columnMemory: [String: [String: Int]] {
        get { core.columnMemory }
        set { core.columnMemory = newValue }
    }
    var mosaicRoles: [String: [String: Int]] {
        get { core.mosaicRoles }
        set { core.mosaicRoles = newValue }
    }
    var viewSettings: [String: StoredViewSettings] {
        get { core.viewSettings }
        set { core.viewSettings = newValue }
    }
    var orderSaveTask: Task<Void, Never>? {
        get { core.orderSaveTask }
        set { core.orderSaveTask = newValue }
    }
    var catalog: CatalogStore { core.catalog }
    var dataVersion: Int {
        get { core.dataVersion }
        set { core.dataVersion = newValue }
    }
    var nextListVersionID: Int {
        get { core.nextListVersionID }
        set { core.nextListVersionID = newValue }
    }
    var filteredCacheLRU: [FilteredCacheEntry] {
        get { core.filteredCacheLRU }
        set { core.filteredCacheLRU = newValue }
    }
    var columnMemoryVersion: Int {
        get { core.columnMemoryVersion }
        set { core.columnMemoryVersion = newValue }
    }
    var mosaicRolesVersion: Int {
        get { core.mosaicRolesVersion }
        set { core.mosaicRolesVersion = newValue }
    }
    var assetsVersion: Int {
        get { core.assetsVersion }
        set { core.assetsVersion = newValue }
    }
    var allAssetsContentVersion: Int {
        get { core.allAssetsContentVersion }
        set { core.allAssetsContentVersion = newValue }
    }
    var trashedContentVersion: Int {
        get { core.trashedContentVersion }
        set { core.trashedContentVersion = newValue }
    }
    var rootsContentVersion: Int {
        get { core.rootsContentVersion }
        set { core.rootsContentVersion = newValue }
    }
    var lookupAllAssetsVersion: Int {
        get { core.lookupAllAssetsVersion }
        set { core.lookupAllAssetsVersion = newValue }
    }
    var lookupCountsVersion: (Int, Int, Int) {
        get { core.lookupCountsVersion }
        set { core.lookupCountsVersion = newValue }
    }
    var cachedByID: [String: AssetItem] {
        get { core.cachedByID }
        set { core.cachedByID = newValue }
    }
    var cachedAssetsByRoot: [UUID: [AssetItem]] {
        get { core.cachedAssetsByRoot }
        set { core.cachedAssetsByRoot = newValue }
    }
    var cachedAssetsByParentFolder: [String: [AssetItem]] {
        get { core.cachedAssetsByParentFolder }
        set { core.cachedAssetsByParentFolder = newValue }
    }
    var cachedCountByRoot: [UUID: Int] {
        get { core.cachedCountByRoot }
        set { core.cachedCountByRoot = newValue }
    }
    var cachedCountByFolder: [String: Int] {
        get { core.cachedCountByFolder }
        set { core.cachedCountByFolder = newValue }
    }
    var cachedTrashedCount: Int {
        get { core.cachedTrashedCount }
        set { core.cachedTrashedCount = newValue }
    }
    var favoriteCountVersion: Int {
        get { core.favoriteCountVersion }
        set { core.favoriteCountVersion = newValue }
    }
    var cachedFavoriteCountKey: (Int, Int) {
        get { core.cachedFavoriteCountKey }
        set { core.cachedFavoriteCountKey = newValue }
    }
    var cachedFavoriteCount: Int {
        get { core.cachedFavoriteCount }
        set { core.cachedFavoriteCount = newValue }
    }
    var libraryFoldersCountVersion: Int {
        get { core.libraryFoldersCountVersion }
        set { core.libraryFoldersCountVersion = newValue }
    }
    var cachedLibraryFolderCountsKey: (Int, Int) {
        get { core.cachedLibraryFolderCountsKey }
        set { core.cachedLibraryFolderCountsKey = newValue }
    }
    var cachedLibraryFolderCounts: [UUID: Int] {
        get { core.cachedLibraryFolderCounts }
        set { core.cachedLibraryFolderCounts = newValue }
    }
    var boardFileMetaByKey: [String: [String: BoardFileMeta]] {
        get { core.boardFileMetaByKey }
        set { core.boardFileMetaByKey = newValue }
    }
    var didCompleteSmallCopyPrep: Bool {
        get { core.didCompleteSmallCopyPrep }
        set { core.didCompleteSmallCopyPrep = newValue }
    }
    var volumeRefreshTask: Task<Void, Never>? {
        get { core.volumeRefreshTask }
        set { core.volumeRefreshTask = newValue }
    }
    var devicesVersion: Int {
        get { core.devicesVersion }
        set { core.devicesVersion = newValue }
    }
    var cachedDevicesVersion: Int {
        get { core.cachedDevicesVersion }
        set { core.cachedDevicesVersion = newValue }
    }
    var cachedDevices: [StorageDevice] {
        get { core.cachedDevices }
        set { core.cachedDevices = newValue }
    }
    var boardStamps: [String: [String: BoardStamp]] {
        get { core.boardStamps }
        set { core.boardStamps = newValue }
    }
    var boardWriteTasks: [String: Task<Void, Never>] {
        get { core.boardWriteTasks }
        set { core.boardWriteTasks = newValue }
    }
    var boardTimer: Timer? {
        get { core.boardTimer }
        set { core.boardTimer = newValue }
    }
    var boardClock: Double {
        get { core.boardClock }
        set { core.boardClock = newValue }
    }
    var dirtyBoardKeys: Set<String> {
        get { core.dirtyBoardKeys }
        set { core.dirtyBoardKeys = newValue }
    }
    var boardFileName: String { core.boardFileName }
    var isMonitoringEnabled: Bool {
        get { core.isMonitoringEnabled }
        set { core.isMonitoringEnabled = newValue }
    }
    var localFolderWatcher: LocalFolderWatcher? {
        get { core.localFolderWatcher }
        set { core.localFolderWatcher = newValue }
    }
    var volumeObservers: [NSObjectProtocol] {
        get { core.volumeObservers }
        set { core.volumeObservers = newValue }
    }
    var appActiveObserver: NSObjectProtocol? {
        get { core.appActiveObserver }
        set { core.appActiveObserver = newValue }
    }

    // MARK: - Per-Window Navigation, Layout, Sort & Search State

    /// Remembers the last non-utility folder/view so closing Settings or Downloads (`×`) returns right back to it.
    @ObservationIgnored var lastLibrarySelection: SidebarSelection = .allAssets

    func returnFromUtilityView() {
        selection = lastLibrarySelection
    }

    var selection: SidebarSelection = .allAssets {
        didSet {
            if oldValue != selection {
                if oldValue != .downloads && oldValue != .settings {
                    lastLibrarySelection = oldValue
                }
                hasLocalViewSettingsOverride = false
                pendingOpenWaitTask?.cancel()
                pendingOpenWaitTask = nil
                isSortMenuOpen = false
                isLayoutMenuOpen = false
                if selection != .downloads && selection != .settings {
                    clearSelection()
                }
                drag.scrollOffsetY = 0
                drag.builtWindow = nil
                applyViewSettings()
                resolveFilteredListVersion()
                gridRevealToken += 1
                syncBoard()
                let items = filteredAssets
                if !items.isEmpty {
                    let visible = Array(items.prefix(28))
                    let ahead = Array(items.dropFirst(28).prefix(84))
                    updateVisiblePreheat(visible: visible, ahead: ahead)
                }
            }
        }
    }

    var viewMode: GridViewMode = .masonry {
        didSet {
            guard oldValue != viewMode, !isApplyingViewSettings else { return }
            hasLocalViewSettingsOverride = true
            drag.keepTopCardAcrossMode?(oldValue)
            saveViewSettings(mode: viewMode)
        }
    }

    /// True while a folder's saved Layout, Sort, and Size are put back: no glide, and nothing saved.
    @ObservationIgnored var isApplyingViewSettings = false
    /// Set when the user explicitly customizes layout/sort/size in this window so background `.board`
    /// sync won't clobber an independently configured multi-window view while it stays open.
    @ObservationIgnored var hasLocalViewSettingsOverride = false

    func applyViewSettings() {
        guard selection != .downloads && selection != .settings else { return }
        let saved = viewSettings[currentViewKey]
        let targetSort = saved.flatMap { AssetSortOrder(rawValue: $0.sort) } ?? .dateNewest
        let targetMode = saved.flatMap { GridViewMode(rawValue: $0.mode) }
        let targetStep = saved?.gridSizeStep.map { min(max($0.rounded(), 1), 7) }
        let previousSort = sortOrder
        isApplyingViewSettings = true
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            if let targetMode { viewMode = targetMode }
            sortOrder = targetSort
            if let targetStep { gridSizeStep = targetStep }
            renderedGridColumns = gridColumnCount
        }
        isApplyingViewSettings = false
        if sortOrder != previousSort {
            resolveFilteredListVersion()
        }
        if sortOrder.kind == .color {
            warmColorSortKeys()
        }
    }

    /// Persists ONLY the property explicitly changed by this window, preserving other saved fields
    /// so independent windows on the same folder never overwrite each other's unrelated settings.
    func saveViewSettings(
        mode: GridViewMode? = nil,
        sort: AssetSortOrder? = nil,
        gridSizeStep step: Double? = nil
    ) {
        guard !isApplyingViewSettings, selection != .downloads && selection != .settings else { return }
        let key = currentViewKey
        var entry = viewSettings[key] ?? StoredViewSettings(
            mode: viewMode.rawValue,
            sort: sortOrder.rawValue,
            gridSizeStep: gridSizeStep
        )
        if let mode { entry.mode = mode.rawValue }
        if let sort { entry.sort = sort.rawValue }
        if let step { entry.gridSizeStep = min(max(step.rounded(), 1), 7) }
        viewSettings[key] = entry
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
    /// Active custom dropdown dismiss handler (Settings / Downloads) so `Esc` closes it cleanly.
    @ObservationIgnored var dismissActiveDropdown: (() -> Bool)?
    /// True whenever a modal overlay (Sort/Layout toolbar menu or Lightbox/hero zoom) sits above the grid
    /// so the grid's AppKit interaction view ignores hover, clicks, drags, and context menus beneath it.
    var isGridInteractionBlocked: Bool {
        isSortMenuOpen || isLayoutMenuOpen || lightboxAssetID != nil || heroZoom != nil
    }
    /// Changes whenever the user picks a sort or opens another folder, in the same update as the
    /// new order, so the tiles hide and replay their entrance without a flash of the new layout.
    var gridRevealToken = 0
    /// Incremented when cross-window/sidebar drops land in this window so new items arrive smoothly.
    var dropArrivalToken = 0

    func noteDropArrival() {
        dropArrivalToken &+= 1
    }
    var sortOrder: AssetSortOrder = .dateNewest {
        didSet {
            if !isApplyingViewSettings {
                resolveFilteredListVersion()
                persistUIState()
            }
            if oldValue != sortOrder, !isApplyingViewSettings {
                hasLocalViewSettingsOverride = true
                saveViewSettings(sort: sortOrder)
            }
        }
    }
    var sidebarWidth: CGFloat = 240
    var inspectorWidth: CGFloat = 296
    var searchQuery: String = "" {
        didSet { resolveFilteredListVersion() }
    }

    // MARK: - Per-Window Selection & Preload

    @ObservationIgnored var selectionPreloadTask: Task<Void, Never>?
    @ObservationIgnored var selectionAnchorID: String?
    @ObservationIgnored var isUpdatingSelectionSet = false
    var selectedAssetIDs: Set<String> = []
    var selectedAssetID: String? {
        didSet {
            if !isUpdatingSelectionSet {
                isUpdatingSelectionSet = true
                if let id = selectedAssetID {
                    if selectedAssetIDs.count != 1 || !selectedAssetIDs.contains(id) {
                        selectedAssetIDs = [id]
                    }
                    selectionAnchorID = id
                } else {
                    if !selectedAssetIDs.isEmpty { selectedAssetIDs = [] }
                    selectionAnchorID = nil
                }
                isUpdatingSelectionSet = false
            }
            guard selectedAssetID != oldValue else { return }
            preloadSelectedAssetIfLocal()
        }
    }

    /// Quietly warms the selected card into RAM so click 2 of a double-click (or Space) opens at 0 ms.
    func preloadSelectedAssetIfLocal(pdfCache: PDFPreloadCache? = nil) {
        selectionPreloadTask?.cancel()
        selectionPreloadTask = nil
        guard lightboxAssetID == nil,
              let item = selectedAsset else { return }

        let isLocalFile = Self.isLocalFastPath(item: item, roots: roots)
        if item.isPDF {
            let cache = pdfCache ?? .shared
            guard cache.syncEntry(for: item.id, url: item.url, dateModified: item.dateModified) == nil else { return }
            selectionPreloadTask = Task(priority: .utility) {
                if !isLocalFile {
                    try? await Task.sleep(for: .milliseconds(PDFPreloadCache.nasSelectionDwellMilliseconds))
                    guard !Task.isCancelled else { return }
                }
                _ = await cache.preload(
                    url: item.url,
                    assetID: item.id,
                    dateModified: item.dateModified,
                    sidebarThumbCount: isLocalFile ? PDFPreloadCache.defaultSidebarWarmCount : 6,
                    priority: .utility
                )
            }
            return
        }

        guard item.mediaType == .image,
              ThumbnailCache.shared.syncFullImage(for: item) == nil else { return }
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

    // MARK: - Per-Window Lightbox, HeroZoom & PDF Hooks

    var lightboxAssetID: String? {
        didSet {
            if lightboxAssetID != nil {
                isSortMenuOpen = false
                isLayoutMenuOpen = false
            }
            if oldValue != lightboxAssetID {
                isPDFSidebarVisible = nil
                if lightboxAssetID == nil {
                    lightboxIsChromeless = false
                    lightboxStepDirection = 0
                }
            }
            if pendingHeroOpen?.assetID != lightboxAssetID { pendingHeroOpen = nil }
        }
    }
    var heroZoom: HeroZoom?
    var heroZoomImage: NSImage?
    var heroHiddenID: String?
    @ObservationIgnored var heroPreloadTask: Task<Void, Never>?
    @ObservationIgnored var pendingOpenWaitTask: Task<Void, Never>?
    @ObservationIgnored var heroScrollStart: CGFloat?
    var pendingHeroOpen: PendingHeroOpen?
    @ObservationIgnored var lightboxStageFrame: CGRect?
    @ObservationIgnored var activeLightboxImage: (assetID: String, image: NSImage)?
    var lightboxIsChromeless = false
    var isPDFSidebarVisible: Bool? = nil
    var isSidebarToggleVisible: Bool {
        guard lightboxAssetID != nil else { return true }
        return lightboxAsset?.isPDF == true && !lightboxIsChromeless
    }
    @ObservationIgnored var lightboxBlocksZoomBack = false
    @ObservationIgnored var lightboxStepDirection: Int = 0
    @ObservationIgnored var isLightboxCropping = false
    @ObservationIgnored var activePDFCopySelectedText: (@MainActor () -> Bool)?
    @ObservationIgnored var activePDFOpenSearch: (@MainActor () -> Void)?
    @ObservationIgnored var activePDFDismissSearch: (@MainActor () -> Bool)?
    @ObservationIgnored var activePDFHasInputFocus: (@MainActor () -> Bool)?
    @ObservationIgnored var activePDFToggleSidebar: (@MainActor () -> Void)?
    @ObservationIgnored var activePDFStepPage: (@MainActor (Int) -> Bool)?
    @ObservationIgnored var activePDFCloseSnapshot: (@MainActor () -> (rect: CGRect, image: NSImage)?)?

    // MARK: - Per-Window Chrome, Triggers, Resize & Controllers

    var isSidebarVisible: Bool = true
    var isWindowFullScreen = false
    var sidebarButtonLeading: CGFloat { isWindowFullScreen ? 16 : 82 }
    var topBarLeadingClearance: CGFloat { sidebarButtonLeading + 20 }
    var isInspectorVisible: Bool = false {
        didSet {
            if oldValue != isInspectorVisible {
                endHeroZoomNow()
            }
        }
    }

    var focusSearchTrigger: Int = 0
    var pendingSearchFocus: Bool = false
    var focusDownloadURLTrigger: Int = 0
    var keyboardNavTrigger: Int = 0
    var lightboxZoomTrigger: Int = 0
    var pendingLightboxZoomDelta: Double = 0

    @ObservationIgnored var gridLayoutWidth: CGFloat = 1000 {
        didSet { schedulePreviewWidthUpdate() }
    }
    var previewLayoutWidth: CGFloat = 1000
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
    @ObservationIgnored var hoverFrozenAt: NSPoint?
    let drag = GridDragController()
    let hoverController = AnimatedHoverController()
    /// Per-window grid frame lookup (replaces static global `TileFrames`).
    @ObservationIgnored var gridVisibleFrameProvider: ((String) -> CGRect?)?
    @ObservationIgnored var gridClipRectProvider: (() -> CGRect?)?
    /// Wired by the window's scene host so menus and ⌘-clicks can open a new independent window.
    @ObservationIgnored var openInNewWindow: ((WindowLaunchRequest) -> Void)?
    var lastSelectionPreservingTap: TimeInterval = 0
    var renamingAsset: AssetItem?
    var renamingDevice: StorageDevice?
    var libraryFolderEditor: LibraryFolderEditorRequest?
    @ObservationIgnored var sidebarScrollOffsetY: CGFloat = 0

    // MARK: - Per-Window Filtered List Pointer & Cache Types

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

    @ObservationIgnored var listVersion = 0
    @ObservationIgnored var cachedListVersion = -1
    @ObservationIgnored var cachedList: [AssetItem] = []

    func invalidateLocalFilteredList() {
        listVersion = core.allocateListVersion()
        cachedListVersion = -1
    }

    func rebuildLookupsIfNeeded() {
        core.rebuildLookupsIfNeeded()
    }

    func updateVisiblePreheat(visible: [AssetItem], ahead: [AssetItem], isScrubbingFast: Bool = false) {
        core.updateVisiblePreheat(sessionID: sessionID, visible: visible, ahead: ahead, isScrubbingFast: isScrubbingFast)
    }

    // MARK: - Per-Window Toast & Size Step

    var activeToast: ToastNotice?
    var toastUndoAction: (@MainActor () -> Void)?
    var toastDismissTask: Task<Void, Never>?

    /// Discrete thumbnail size step (1 = 8 columns smallest ... 7 = 2 columns largest).
    var gridSizeStep: Double = 5 {
        didSet {
            guard oldValue != gridSizeStep, !isApplyingViewSettings else { return }
            hasLocalViewSettingsOverride = true
            if !isSizeSliderDragging {
                saveViewSettings(gridSizeStep: gridSizeStep)
            }
        }
    }
    /// True while the size slider is held: the grid rearranges only when it pauses or is let go.
    var isSizeSliderDragging = false {
        didSet {
            if oldValue == true && !isSizeSliderDragging && !isApplyingViewSettings {
                hasLocalViewSettingsOverride = true
                saveViewSettings(gridSizeStep: gridSizeStep)
            }
        }
    }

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
        if lightboxAsset?.isPDF == true {
            activePDFOpenSearch?()
            return
        }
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

    func handleMemoryPressure(critical: Bool) {
        core.handleMemoryPressure(critical: critical)
    }

    // MARK: - Initializers & Teardown

    /// Primary initializer: binds a new independent window session to a shared `LibraryCore`.
    init(core: LibraryCore, launchRequest: WindowLaunchRequest? = nil) {
        self.core = core
        self.sidebarWidth = core.defaultSidebarWidth
        self.inspectorWidth = core.defaultInspectorWidth
        self.listVersion = core.allocateListVersion()

        isApplyingViewSettings = true
        self.sortOrder = core.defaultSortOrder
        if let requestedSelection = launchRequest?.selection {
            self.selection = requestedSelection
        }
        isApplyingViewSettings = false

        applyViewSettings()
        resolveFilteredListVersion()

        if let openID = launchRequest?.openAssetID {
            self.selectedAssetID = openID
            self.lightboxAssetID = openID
        }

        core.registerSession(self)
    }

    /// Backwards-compatible standalone initializer (used by all unit tests and isolated fixtures).
    convenience init(catalog: CatalogStore = CatalogStore(), startMonitoring: Bool = true) {
        let isolatedCore = LibraryCore(catalog: catalog, startMonitoring: startMonitoring)
        self.init(core: isolatedCore, launchRequest: nil)
    }

    /// Releases per-window tasks, timers, and registrations when a window closes.
    func closeSession() {
        selectionPreloadTask?.cancel()
        selectionPreloadTask = nil
        heroPreloadTask?.cancel()
        heroPreloadTask = nil
        pendingOpenWaitTask?.cancel()
        pendingOpenWaitTask = nil
        previewWidthTask?.cancel()
        previewWidthTask = nil
        toastDismissTask?.cancel()
        toastDismissTask = nil
        hoverController.hoverChanged(to: nil)
        if core.dragCoordinator.activeDrag?.sourceSessionID == sessionID {
            core.dragCoordinator.finishDrag(accepted: false)
        }
        drag.endDrag()
        endHeroZoomNow()
        core.unregisterSession(self)
    }

    var currentViewKey: String {
        switch selection {
        case .allAssets: return "all"
        case .recent: return "recent"
        case .favorites: return "favorites"
        case .trash: return "trash"
        case .downloads: return "downloads"
        case .settings: return "settings"
        case .libraryFolder(let id): return Self.libraryFolderViewPrefix + id.uuidString
        case .device(let id): return "device:\(id)"
        case .root(let id): return "root:\(id.uuidString)"
        case .folder(let url, _): return "folder:\(url.path)"
        }
    }
}
