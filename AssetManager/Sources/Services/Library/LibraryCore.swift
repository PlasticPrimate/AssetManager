import AppKit
import Foundation
import Observation
import SwiftUI

/// Shared application-wide library state owned once per app (or per isolated test harness).
///
/// Each open window creates its own `LibraryStore` session pointing at this `LibraryCore`, so
/// windows browse different folders, searches, layouts, selections, and Lightbox/PDF documents
/// independently while staying live-synced on assets, favorites, virtual folders, Trash, renames,
/// scans, and `.board` sync.
@MainActor
@Observable
final class LibraryCore {
    private struct WeakSession {
        weak var store: LibraryStore?
    }

    // MARK: - Shared Observable Library State

    var roots: [StorageRoot] = [] {
        didSet {
            devicesVersion &+= 1
            rootsContentVersion &+= 1
            invalidateFilteredData()
            syncLocalFolderWatcher()
        }
    }

    /// Cached online/offline status per storage root, updated off the main thread so SwiftUI views never
    /// issue synchronous SMB `stat()` calls while rendering the sidebar, toolbar, or inspector.
    var rootReachability: [UUID: Bool] = [:] {
        didSet { devicesVersion &+= 1 }
    }

    var subfoldersByRoot: [UUID: [FolderNode]] = [:]

    var allAssets: [AssetItem] = [] {
        didSet {
            invalidateFilteredData()
            allAssetsContentVersion &+= 1
            assetsVersion &+= 1
        }
    }

    var favoritePaths: Set<String> = [] {
        didSet {
            favoriteCountVersion &+= 1
            invalidateFilteredFavorites()
        }
    }

    /// In-app soft trash paths persisted in `catalog.sqlite`. Hidden from normal views until restored
    /// or explicitly emptied. Originals are read for verification and left in place until Empty Trash.
    var trashedPaths: Set<String> = [] {
        didSet {
            invalidateFilteredData()
            trashedContentVersion &+= 1
            assetsVersion &+= 1
        }
    }

    /// True while the Trash grid is playing its gentle lift-and-fade Restore All animation.
    var isRestoringAllTrash: Bool = false
    /// Prevents concurrent Empty Trash runs across multiple open windows.
    var isEmptyingTrash: Bool = false

    /// ON by default: prevents Empty Trash from deleting original files on SMB/NAS shares.
    var nasReadOnly: Bool = (UserDefaults.standard.object(forKey: LibraryStore.nasReadOnlyDefaultsKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(nasReadOnly, forKey: LibraryStore.nasReadOnlyDefaultsKey)
        }
    }

    /// Scans in progress (several can overlap, e.g. a download finishing during a refresh).
    var activeScans = 0
    var isScanning: Bool { activeScans > 0 }
    /// Progress of the latest scan. Only the loading screen watches this.
    var scanProgress: ScanProgress?
    /// Progress of making small copies ahead of time. Only the slim bar watches this.
    var previewPrep: PreviewPrepProgress?

    var customDeviceNames: [String: String] = [:] {
        didSet { devicesVersion &+= 1 }
    }
    var collapsedDeviceIDs: Set<String> = []
    var isSidebarLibraryExpanded: Bool = true
    var isSidebarSourcesExpanded: Bool = true
    var expandedFolderPaths: Set<String> = []

    var libraryFolders: [LibraryFolder] = [] {
        didSet {
            libraryFoldersCountVersion &+= 1
            invalidateFilteredLibraryFolders()
        }
    }
    var libraryTopLevelOrder: [String] = BuiltInLibraryKind.allCases.map {
        LibrarySidebarItemID.builtIn($0).persistenceKey
    }
    var builtInCustomNames: [String: String] = [:]
    var hiddenBuiltIns: Set<String> = []
    var expandedLibraryFolderIDs: Set<UUID> = []

    var customOrderByView: [String: [String]] = [:] {
        didSet { invalidateFilteredCustomOrder() }
    }
    var customNamesByPath: [String: String] = [:] {
        didSet { invalidateFilteredCustomNames() }
    }

    /// Masonry remembered column hints (`"\(viewKey)|\(columns)" -> [assetPath: columnIndex]`).
    var columnMemory: [String: [String: Int]] = [:] {
        didSet { columnMemoryVersion &+= 1 }
    }
    /// Mosaic card roles (`viewKey -> [assetPath: 0|1|2]`).
    var mosaicRoles: [String: [String: Int]] = [:] {
        didSet { mosaicRolesVersion &+= 1 }
    }

    /// Bumps when background color-key extraction populates new keys; only color-sorted views observe this.
    var colorSortVersion: Int = 0

    // MARK: - Shared Non-Observed Storage, Caches & Background Tasks

    @ObservationIgnored let catalog: CatalogStore
    /// Per-folder persisted Layout, Sort, and Grid Size Step.
    @ObservationIgnored var viewSettings: [String: StoredViewSettings] = [:]
    /// Frozen disk-identity snapshots captured when each path entered Trash (never overwritten by scans).
    @ObservationIgnored var trashedSnapshotsByPath: [String: TrashFileSnapshot] = [:]
    @ObservationIgnored var trashFingerprintTask: Task<Void, Never>?
    @ObservationIgnored var onTrashSnapshotPersisted: ((String) -> Void)?
    @ObservationIgnored var previewPrepTask: Task<Void, Never>?
    @ObservationIgnored var microWarmTask: Task<Void, Never>?
    @ObservationIgnored var colorKeyByPath: [String: UInt32] = [:]
    @ObservationIgnored var colorWarmTask: Task<Void, Never>?
    @ObservationIgnored var scanToken = 0
    /// Per-root scan generation so an older slow scan can never replace a newer scan's results.
    @ObservationIgnored var scanGenerationByRoot: [UUID: Int] = [:]
    @ObservationIgnored var orderSaveTask: Task<Void, Never>?
    @ObservationIgnored var draggingLibraryItemKey: String?

    @ObservationIgnored var dataVersion = 0
    /// Globally unique across all open windows so `MosaicCache.shared` keys never collide.
    @ObservationIgnored var nextListVersionID = 1
    @ObservationIgnored var filteredCacheLRU: [LibraryStore.FilteredCacheEntry] = []
    @ObservationIgnored var columnMemoryVersion = 0
    @ObservationIgnored var mosaicRolesVersion = 0
    @ObservationIgnored var assetsVersion = 0
    @ObservationIgnored var allAssetsContentVersion = 0
    @ObservationIgnored var trashedContentVersion = 0
    @ObservationIgnored var rootsContentVersion = 0
    @ObservationIgnored var lookupAllAssetsVersion = -1
    @ObservationIgnored var lookupCountsVersion: (Int, Int, Int) = (-1, -1, -1)
    @ObservationIgnored var cachedByID: [String: AssetItem] = [:]
    @ObservationIgnored var cachedAssetsByRoot: [UUID: [AssetItem]] = [:]
    @ObservationIgnored var cachedAssetsByParentFolder: [String: [AssetItem]] = [:]
    @ObservationIgnored var cachedCountByRoot: [UUID: Int] = [:]
    @ObservationIgnored var cachedCountByFolder: [String: Int] = [:]
    @ObservationIgnored var cachedTrashedCount = 0
    @ObservationIgnored var favoriteCountVersion = 0
    @ObservationIgnored var cachedFavoriteCountKey: (Int, Int) = (-1, -1)
    @ObservationIgnored var cachedFavoriteCount = 0
    @ObservationIgnored var libraryFoldersCountVersion = 0
    @ObservationIgnored var cachedLibraryFolderCountsKey: (Int, Int) = (-1, -1)
    @ObservationIgnored var cachedLibraryFolderCounts: [UUID: Int] = [:]
    @ObservationIgnored var boardFileMetaByKey: [String: [String: BoardFileMeta]] = [:]
    @ObservationIgnored var didCompleteSmallCopyPrep = false
    @ObservationIgnored var volumeRefreshTask: Task<Void, Never>?
    @ObservationIgnored var devicesVersion = 0
    @ObservationIgnored var cachedDevicesVersion = -1
    @ObservationIgnored var cachedDevices: [StorageDevice] = []

    /// Board sync state (shared across windows; polled per distinct open folder key).
    @ObservationIgnored var boardStamps: [String: [String: BoardStamp]] = [:]
    @ObservationIgnored var boardWriteTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var boardReadInFlightKeys: Set<String> = []
    @ObservationIgnored var boardSyncPendingKeys: Set<String> = []
    @ObservationIgnored nonisolated(unsafe) var boardTimer: Timer?
    @ObservationIgnored var boardClock: Double = 0
    @ObservationIgnored var dirtyBoardKeys: Set<String> = []
    @ObservationIgnored let boardFileName: String = {
        let defaultsKey = "AssetManager.BoardMacID.v1"
        if let saved = UserDefaults.standard.string(forKey: defaultsKey) { return "mac-\(saved).json" }
        let made = String(UUID().uuidString.prefix(8)).lowercased()
        UserDefaults.standard.set(made, forKey: defaultsKey)
        return "mac-\(made).json"
    }()

    @ObservationIgnored nonisolated(unsafe) var volumeObservers: [NSObjectProtocol] = []
    @ObservationIgnored nonisolated(unsafe) var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) var localFolderWatcher: LocalFolderWatcher?
    @ObservationIgnored nonisolated(unsafe) var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored var isMonitoringEnabled = false
    @ObservationIgnored private var hasStartedMonitoring = false

    /// Saved UI defaults applied when spawning a new window.
    @ObservationIgnored var defaultSortOrder: AssetSortOrder = .dateNewest
    @ObservationIgnored var defaultSidebarWidth: CGFloat = 240
    @ObservationIgnored var defaultInspectorWidth: CGFloat = 296

    /// Weak registry of open window sessions (`LibraryStore` instances).
    @ObservationIgnored private var sessionEntries: [WeakSession] = []
    /// Most recently focused window session (updated by `WindowRegistry`), used for background toasts.
    @ObservationIgnored weak var preferredToastSession: LibraryStore?
    /// Per-window visible/ahead thumbnail preheat demand, merged across windows with key window prioritized.
    @ObservationIgnored private var preheatDemandBySession: [UUID: (visible: [AssetItem], ahead: [AssetItem], isScrubbingFast: Bool)] = [:]
    @ObservationIgnored private var isDownloadsHooked = false

    /// Shared cross-window / inter-folder drag coordinator.
    @ObservationIgnored let dragCoordinator = ActiveDragCoordinator()
    @ObservationIgnored var onLocalFolderChanges: ((Set<UUID>, [UUID: Set<String>], Bool) -> Void)?

    init(catalog: CatalogStore = CatalogStore(), startMonitoring: Bool = true) {
        self.catalog = catalog
        self.isMonitoringEnabled = startMonitoring

        self.catalog.onWriteError = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showToastOnPreferredSession(
                    "Couldn't save changes to catalog",
                    icon: "exclamationmark.triangle",
                    isError: true
                )
            }
        }

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let source = self.memoryPressureSource else { return }
                self.handleMemoryPressure(critical: source.data.contains(.critical))
            }
        }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource

        loadPersistedState()
    }

    deinit {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        boardTimer?.invalidate()
        localFolderWatcher?.stop()
        for obs in volumeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
        }
    }

    // MARK: - Session Registry

    var activeSessions: [LibraryStore] {
        sessionEntries.compactMap(\.store)
    }

    func registerSession(_ session: LibraryStore) {
        sessionEntries.removeAll { $0.store == nil || $0.store === session }
        sessionEntries.append(WeakSession(store: session))
        if preferredToastSession == nil {
            preferredToastSession = session
        }
        if isMonitoringEnabled && !hasStartedMonitoring {
            hasStartedMonitoring = true
            startBackgroundServices(initialSession: session)
        }
    }

    func unregisterSession(_ session: LibraryStore) {
        sessionEntries.removeAll { $0.store == nil || $0.store === session }
        preheatDemandBySession.removeValue(forKey: session.sessionID)
        if preferredToastSession === session {
            preferredToastSession = activeSessions.first
        }
        if !preheatDemandBySession.isEmpty {
            pushCombinedPreheatDemand()
        }
    }

    func forEachSession(_ body: (LibraryStore) -> Void) {
        var alive: [WeakSession] = []
        alive.reserveCapacity(sessionEntries.count)
        for entry in sessionEntries {
            if let store = entry.store {
                alive.append(entry)
                body(store)
            }
        }
        sessionEntries = alive
    }

    func showToastOnPreferredSession(
        _ message: String,
        icon: String? = "checkmark.circle",
        undoLabel: String? = nil,
        isError: Bool = false,
        duration: Double? = nil,
        onUndo: (@MainActor () -> Void)? = nil
    ) {
        let target = preferredToastSession ?? activeSessions.first
        target?.showToast(
            message,
            icon: icon,
            undoLabel: undoLabel,
            isError: isError,
            duration: duration,
            onUndo: onUndo
        )
    }

    /// Installs the download-completion hook once on the shared core so multiple windows never overwrite it.
    func attachDownloads(_ downloads: DownloadManager) {
        guard !isDownloadsHooked else { return }
        isDownloadsHooked = true
        downloads.onDownloadCompleted = { [weak self] folder in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let session = self.preferredToastSession ?? self.activeSessions.first {
                    await session.refresh(containing: folder)
                    session.showToast("Download saved to library", icon: "arrow.down.circle.fill")
                }
            }
        }
    }

    // MARK: - Combined Multi-Window Thumbnail Preheat

    func updateVisiblePreheat(sessionID: UUID, visible: [AssetItem], ahead: [AssetItem], isScrubbingFast: Bool = false) {
        preheatDemandBySession[sessionID] = (visible, ahead, isScrubbingFast)
        pushCombinedPreheatDemand()
    }

    private func pushCombinedPreheatDemand() {
        let sessions = activeSessions
        guard !sessions.isEmpty else { return }
        let preferredID = preferredToastSession?.sessionID
        let orderedSessions = sessions.sorted { a, b in
            if a.sessionID == preferredID { return true }
            if b.sessionID == preferredID { return false }
            return false
        }

        var seenVisible = Set<String>()
        var combinedVisible: [AssetItem] = []
        for session in orderedSessions {
            guard let demand = preheatDemandBySession[session.sessionID] else { continue }
            for item in demand.visible where seenVisible.insert(item.id).inserted {
                combinedVisible.append(item)
            }
        }

        var seenAhead = seenVisible
        var combinedAhead: [AssetItem] = []
        for session in orderedSessions {
            guard let demand = preheatDemandBySession[session.sessionID] else { continue }
            for item in demand.ahead where seenAhead.insert(item.id).inserted {
                combinedAhead.append(item)
            }
        }

        guard !combinedVisible.isEmpty || !combinedAhead.isEmpty else { return }
        let keyScrubbingFast = orderedSessions.first.flatMap { preheatDemandBySession[$0.sessionID]?.isScrubbingFast } ?? false
        ThumbnailCache.shared.updateRollingSmallPreheat(
            visible: combinedVisible,
            ahead: combinedAhead,
            isScrubbingFast: keyScrubbingFast
        )
    }

    // MARK: - Globally Unique List Versions & Scoped Invalidations

    func allocateListVersion() -> Int {
        let id = nextListVersionID
        nextListVersionID &+= 1
        return id
    }

    func invalidateFilteredData() {
        dataVersion &+= 1
        filteredCacheLRU.removeAll(keepingCapacity: true)
        forEachSession { session in
            session.invalidateLocalFilteredList()
        }
    }

    func invalidateFilteredFavorites() {
        filteredCacheLRU.removeAll { $0.key.viewKey == "favorites" }
        forEachSession { session in
            if session.selection == .favorites {
                session.invalidateLocalFilteredList()
            }
        }
    }

    func invalidateFilteredLibraryFolders() {
        filteredCacheLRU.removeAll { $0.key.viewKey.hasPrefix(LibraryStore.libraryFolderViewPrefix) }
        forEachSession { session in
            if case .libraryFolder = session.selection {
                session.invalidateLocalFilteredList()
            }
        }
    }

    func invalidateFilteredCustomOrder() {
        filteredCacheLRU.removeAll { $0.key.sortOrder == .custom }
        forEachSession { session in
            if session.sortOrder == .custom {
                session.invalidateLocalFilteredList()
            }
        }
    }

    func invalidateFilteredCustomNames() {
        filteredCacheLRU.removeAll {
            $0.key.sortOrder == .nameAsc || $0.key.sortOrder == .nameDesc || !$0.key.searchQuery.isEmpty
        }
        forEachSession { session in
            if session.sortOrder == .nameAsc || session.sortOrder == .nameDesc || !session.searchQuery.isEmpty {
                session.invalidateLocalFilteredList()
            }
        }
    }

    func invalidateFilteredColorSort() {
        colorSortVersion &+= 1
        filteredCacheLRU.removeAll { $0.key.sortOrder.kind == .color }
        forEachSession { session in
            if session.sortOrder.kind == .color {
                session.invalidateLocalFilteredList()
            }
        }
    }

    func handleMemoryPressure(critical: Bool) {
        if critical {
            filteredCacheLRU.removeAll(keepingCapacity: false)
        } else {
            let activeKeys = Set(activeSessions.map { session in
                LibraryStore.FilteredCacheKey(
                    dataVersion: dataVersion,
                    viewKey: session.currentViewKey,
                    sortOrder: session.sortOrder,
                    searchQuery: ""
                )
            })
            filteredCacheLRU = filteredCacheLRU.filter { activeKeys.contains($0.key) }
        }
    }

    // MARK: - Lookups & Persistence Helpers

    func rebuildLookupsIfNeeded() {
        _ = allAssets
        _ = trashedPaths
        if lookupAllAssetsVersion != allAssetsContentVersion {
            var byID: [String: AssetItem] = [:]
            var byRoot: [UUID: [AssetItem]] = [:]
            var byParent: [String: [AssetItem]] = [:]
            byID.reserveCapacity(allAssets.count)
            byRoot.reserveCapacity(roots.count)
            for item in allAssets {
                let path = item.id
                byID[path] = item
                byRoot[item.rootID, default: []].append(item)
                if let slash = path.lastIndex(of: "/"), slash > path.startIndex {
                    let parent = String(path[..<slash])
                    byParent[parent, default: []].append(item)
                }
            }
            cachedByID = byID
            cachedAssetsByRoot = byRoot
            cachedAssetsByParentFolder = byParent
            lookupAllAssetsVersion = allAssetsContentVersion
        }

        let countsKey = (allAssetsContentVersion, trashedContentVersion, rootsContentVersion)
        guard lookupCountsVersion != countsKey else { return }

        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(cachedAssetsByRoot.count)
        for (rootID, items) in cachedAssetsByRoot where !items.isEmpty {
            counts[rootID] = items.count
        }

        var trashedCountTotal = 0
        var trashedByParent: [String: Int] = [:]
        if !trashedPaths.isEmpty {
            for path in trashedPaths {
                guard let item = cachedByID[path] else { continue }
                trashedCountTotal += 1
                let next = (counts[item.rootID] ?? 0) - 1
                if next > 0 {
                    counts[item.rootID] = next
                } else {
                    counts.removeValue(forKey: item.rootID)
                }
                if let slash = path.lastIndex(of: "/"), slash > path.startIndex {
                    let parent = String(path[..<slash])
                    trashedByParent[parent, default: 0] += 1
                }
            }
        }

        var rootPathByID: [UUID: String] = [:]
        var rootPrefixByID: [UUID: String] = [:]
        for root in roots {
            let norm = StorageDeviceResolver.normalizePath(root.path)
            rootPathByID[root.id] = norm
            rootPrefixByID[root.id] = norm + "/"
        }

        var folderCounts: [String: Int] = [:]
        for (parent, items) in cachedAssetsByParentFolder {
            let activeCount = items.count - (trashedByParent[parent] ?? 0)
            guard activeCount > 0,
                  let rootID = items.first?.rootID,
                  let rootPath = rootPathByID[rootID],
                  let rootPrefix = rootPrefixByID[rootID] else { continue }
            var cursor = parent[...]
            var guardDepth = 0
            while guardDepth < 64 {
                if cursor == rootPath[...] { break }
                if !cursor.hasPrefix(rootPrefix) { break }
                folderCounts[String(cursor), default: 0] += activeCount
                guard let slash = cursor.lastIndex(of: "/"), slash > cursor.startIndex else { break }
                cursor = cursor[..<slash]
                guardDepth += 1
            }
        }

        cachedCountByRoot = counts
        cachedCountByFolder = folderCounts
        cachedTrashedCount = trashedCountTotal
        lookupCountsVersion = countsKey
    }

    func syncLocalFolderWatcher() {
        guard isMonitoringEnabled, let watcher = localFolderWatcher else { return }
        let localTargets = roots
            .filter { $0.kind == .local }
            .map { LocalFolderWatcher.WatchedRoot(id: $0.id, path: $0.path) }
        watcher.update(roots: localTargets)
    }

    func flushPendingWrites() {
        if orderSaveTask != nil {
            orderSaveTask?.cancel()
            orderSaveTask = nil
            catalog.saveCustomOrder(customOrderByView)
        }
        catalog.flush()
    }

    // MARK: - Initial Load & Startup Monitoring

    private func loadPersistedState() {
        let snap = catalog.loadSnapshot()

        if !snap.roots.isEmpty {
            self.roots = snap.roots
        } else if let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
            self.roots = [StorageRoot(name: "Pictures", path: pictures.path, kind: .local)]
            catalog.saveRoots(self.roots)
        }

        self.favoritePaths = snap.favorites
        self.trashedPaths = snap.trashedPaths
        self.trashedSnapshotsByPath = snap.trashedSnapshots
        self.colorKeyByPath = snap.assetColors
        self.customDeviceNames = snap.uiState.customDeviceNames
        self.collapsedDeviceIDs = Set(snap.uiState.collapsedDeviceIDs)
        self.expandedFolderPaths = Set(snap.uiState.expandedFolderPaths)
        self.expandedLibraryFolderIDs = Set(snap.uiState.expandedLibraryFolderIDs.compactMap(UUID.init(uuidString:)))
        self.isSidebarLibraryExpanded = snap.uiState.isSidebarLibraryExpanded ?? true
        self.isSidebarSourcesExpanded = snap.uiState.isSidebarSourcesExpanded ?? true

        if let savedSort = AssetSortOrder(rawValue: snap.uiState.sortOrder) {
            self.defaultSortOrder = savedSort
        }
        if snap.uiState.sidebarWidth >= 190 && snap.uiState.sidebarWidth <= 400 {
            self.defaultSidebarWidth = CGFloat(snap.uiState.sidebarWidth)
        }
        if snap.uiState.inspectorWidth >= 240 && snap.uiState.inspectorWidth <= 460 {
            self.defaultInspectorWidth = CGFloat(snap.uiState.inspectorWidth)
        }

        self.customOrderByView = snap.customOrderByView
        self.columnMemory = snap.columnMemory
        self.mosaicRoles = snap.mosaicRoles
        self.viewSettings = snap.viewSettings
        self.boardStamps = snap.boardStamps
        for byKind in snap.boardStamps.values {
            for st in byKind.values {
                if st.at > self.boardClock { self.boardClock = st.at }
            }
        }
        self.customNamesByPath = snap.customNamesByPath

        if let lib = snap.librarySidebar {
            self.libraryFolders = lib.folders
            self.libraryTopLevelOrder = lib.topLevelOrder
            self.builtInCustomNames = lib.builtInCustomNames
            self.hiddenBuiltIns = Set(lib.hiddenBuiltIns)
            reconcileLibraryTopLevelOrder()
        }

        let validRootIDs = Set(roots.map(\.id))
        if snap.assets.allSatisfy({ validRootIDs.contains($0.rootID) }) {
            self.allAssets = snap.assets
        } else {
            self.allAssets = snap.assets.filter { validRootIDs.contains($0.rootID) }
        }
        self.subfoldersByRoot = snap.subfolders.filter { validRootIDs.contains($0.key) }

        deduplicateOverlappingRoots()
    }

    func reconcileLibraryTopLevelOrder() {
        let topFolderIDs = Set(libraryFolders.filter { $0.parentID == nil }.map(\.id))
        var seen = Set<String>()
        var cleaned: [String] = []
        for key in libraryTopLevelOrder {
            guard !seen.contains(key), let item = LibrarySidebarItemID(persistenceKey: key) else { continue }
            switch item {
            case .builtIn:
                seen.insert(key)
                cleaned.append(key)
            case .folder(let id):
                if topFolderIDs.contains(id) {
                    seen.insert(key)
                    cleaned.append(key)
                }
            }
        }
        for kind in BuiltInLibraryKind.allCases {
            let key = LibrarySidebarItemID.builtIn(kind).persistenceKey
            if !seen.contains(key) {
                seen.insert(key)
                cleaned.append(key)
            }
        }
        for folder in libraryFolders where folder.parentID == nil {
            let key = LibrarySidebarItemID.folder(folder.id).persistenceKey
            if !seen.contains(key) {
                seen.insert(key)
                cleaned.append(key)
            }
        }
        libraryTopLevelOrder = cleaned
    }

    func deduplicateOverlappingRoots() {
        var kept: [StorageRoot] = []
        var absorbedChildIDs = Set<UUID>()
        var remapToParent: [UUID: UUID] = [:]

        let sorted = roots.sorted {
            StorageDeviceResolver.normalizePath($0.path).count < StorageDeviceResolver.normalizePath($1.path).count
        }
        for root in sorted {
            let norm = StorageDeviceResolver.normalizePath(root.path)
            if let parent = kept.first(where: {
                let p = StorageDeviceResolver.normalizePath($0.path)
                return p == norm || StorageDeviceResolver.isPath(norm, inside: p)
            }) {
                absorbedChildIDs.insert(root.id)
                remapToParent[root.id] = parent.id
            } else {
                kept.append(root)
            }
        }

        guard !absorbedChildIDs.isEmpty else { return }
        roots = kept
        for cid in absorbedChildIDs { subfoldersByRoot.removeValue(forKey: cid) }
        var seen = Set<String>()
        var droppedDuplicate = false
        allAssets = allAssets.compactMap { item in
            guard seen.insert(item.id).inserted else {
                droppedDuplicate = true
                return nil
            }
            guard let newRootID = remapToParent[item.rootID] else { return item }
            return AssetItem(
                url: item.url,
                rootID: newRootID,
                filename: item.filename,
                fileExtension: item.fileExtension,
                mediaType: item.mediaType,
                fileSize: item.fileSize,
                dateModified: item.dateModified,
                dateAdded: item.dateAdded,
                pixelWidth: item.pixelWidth,
                pixelHeight: item.pixelHeight,
                durationSeconds: item.durationSeconds,
                pageCount: item.pageCount,
                frameCount: item.frameCount,
                sourceURL: item.sourceURL,
                sourceTool: item.sourceTool,
                metadataProbed: item.metadataProbed,
                cachedPath: item.id
            )
        }
        if droppedDuplicate {
            catalog.saveRoots(roots)
            catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
        } else {
            for (oldID, newID) in remapToParent {
                catalog.reassignRoot(from: oldID, to: newID)
            }
            catalog.saveRoots(roots)
            catalog.saveSubfolders(subfoldersByRoot)
        }
    }

    private func startBackgroundServices(initialSession: LibraryStore) {
        initialSession.setupVolumeMonitoring()
        initialSession.setupLocalFolderWatcher()
        let initialPreheat = Array(initialSession.filteredAssets.prefix(40))
        if !initialPreheat.isEmpty {
            Task.detached(priority: .userInitiated) {
                await ThumbnailCache.shared.preheatSmallThumbnails(for: initialPreheat, highPriority: true)
            }
        }
        initialSession.warmMicroThumbnails()
        Task { [weak initialSession] in
            await initialSession?.refreshAll()
        }
        initialSession.startBoardSync()
    }
}
