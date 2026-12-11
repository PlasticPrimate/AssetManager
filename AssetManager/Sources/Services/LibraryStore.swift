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

@MainActor
@Observable
final class LibraryStore {
    var roots: [StorageRoot] = [] {
        didSet { devicesVersion &+= 1 }
    }
    /// Cached online/offline status per storage root, updated off the main thread so SwiftUI views never
    /// issue synchronous SMB `stat()` calls while rendering the sidebar, toolbar, or inspector.
    var rootReachability: [UUID: Bool] = [:] {
        didSet { devicesVersion &+= 1 }
    }
    var subfoldersByRoot: [UUID: [FolderNode]] = [:]
    var allAssets: [AssetItem] = [] {
        didSet { listVersion &+= 1; assetsVersion &+= 1 }
    }
    var favoritePaths: Set<String> = [] {
        didSet { listVersion &+= 1 }
    }
    var selection: SidebarSelection = .allAssets {
        didSet {
            listVersion &+= 1
            if oldValue != selection {
                isSortMenuOpen = false
                isLayoutMenuOpen = false
                gridRevealToken += 1
                applyViewSettings()
                syncBoard()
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
    @ObservationIgnored private var isApplyingViewSettings = false

    private func applyViewSettings() {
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

    private func saveViewSettings() {
        guard !isApplyingViewSettings else { return }
        viewSettings[currentViewKey] = StoredViewSettings(mode: viewMode.rawValue, sort: sortOrder.rawValue)
        markBoardChanged([.settings])
        persistViewSettings()
    }

    private func persistViewSettings() {
        catalog.saveViewSettings(viewSettings)
    }
    var isSortMenuOpen = false
    var isLayoutMenuOpen = false
    /// Changes whenever the user picks a sort or opens another folder, in the same update as the
    /// new order, so the tiles hide and replay their entrance without a flash of the new layout.
    var gridRevealToken = 0 {
        didSet { gridRevealDate = Date() }
    }
    /// When the current fade-in started. Cards built later (scrolled into view) skip the fade.
    @ObservationIgnored var gridRevealDate = Date()
    var sortOrder: AssetSortOrder = .dateNewest {
        didSet {
            listVersion &+= 1
            if !isApplyingViewSettings {
                persistUIState()
            }
            if oldValue != sortOrder { saveViewSettings() }
        }
    }
    var sidebarWidth: CGFloat = 240
    var inspectorWidth: CGFloat = 296
    var searchQuery: String = "" {
        didSet { listVersion &+= 1 }
    }
    var selectedAssetID: String?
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
    /// The picture in flight, so the viewer hides its own copy. Cards don't watch this (see HeroCardGap).
    var heroHiddenID: String?
    /// Grid scroll position when a closing flight began; scrolling away from it ends the flight.
    @ObservationIgnored var heroScrollStart: CGFloat?
    /// Pending target waiting for `HeroZoomLayer` to mount at `from` before starting the animated flight.
    @ObservationIgnored var pendingHeroFlight: PendingHeroFlight?
    var pendingHeroOpen: PendingHeroOpen?
    /// Written by the viewer so a close knows where its picture is. Not watched by any view.
    @ObservationIgnored var lightboxStageFrame: CGRect?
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
    var isInspectorVisible: Bool = false
    /// Scans in progress (several can overlap, e.g. a download finishing during a refresh).
    var activeScans = 0
    var isScanning: Bool { activeScans > 0 }
    /// Progress of the latest scan. Only the loading screen watches this.
    var scanProgress: ScanProgress?
    /// Progress of making small copies ahead of time. Only the slim bar watches this.
    var previewPrep: PreviewPrepProgress?
    @ObservationIgnored private var previewPrepTask: Task<Void, Never>?
    @ObservationIgnored private var microWarmTask: Task<Void, Never>?
    @ObservationIgnored private var scanToken = 0
    /// Per-root scan generation so an older slow scan can never replace a newer scan's results.
    @ObservationIgnored private var scanGenerationByRoot: [UUID: Int] = [:]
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
    @ObservationIgnored private var previewWidthTask: Task<Void, Never>?
    @ObservationIgnored private var hasMeasuredGridWidth = false

    func beginWindowLiveResize() {
        isWindowLiveResizing = true
        previewWidthTask?.cancel()
    }

    func endWindowLiveResize() {
        isWindowLiveResizing = false
        schedulePreviewWidthUpdate(delayMs: 60)
    }

    private func schedulePreviewWidthUpdate(delayMs: Int = 250) {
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
    var expandedFolderPaths: Set<String> = []
    var libraryFolders: [LibraryFolder] = [] {
        didSet { listVersion &+= 1 }
    }
    var libraryTopLevelOrder: [String] = BuiltInLibraryKind.allCases.map {
        LibrarySidebarItemID.builtIn($0).persistenceKey
    }
    var builtInCustomNames: [String: String] = [:]
    var hiddenBuiltIns: Set<String> = []
    var expandedLibraryFolderIDs: Set<UUID> = []
    @ObservationIgnored var draggingLibraryItemKey: String?
    var customOrderByView: [String: [String]] = [:] {
        didSet { listVersion &+= 1 }
    }
    var customNamesByPath: [String: String] = [:] {
        didSet { listVersion &+= 1 }
    }

    // Saved results, so the sorted list and lookups aren't rebuilt on every read.
    // Each input above bumps a counter when it changes; a read rebuilds only if the
    // counter moved since the last build. See "Smoothness rules" in ARCHITECTURE.md.
    @ObservationIgnored private(set) var listVersion = 0
    @ObservationIgnored private(set) var columnMemoryVersion = 0
    @ObservationIgnored private(set) var mosaicRolesVersion = 0
    @ObservationIgnored private var cachedListVersion = -1
    @ObservationIgnored private var cachedList: [AssetItem] = []
    @ObservationIgnored private var assetsVersion = 0
    @ObservationIgnored private var cachedLookupVersion = -1
    @ObservationIgnored private var cachedByID: [String: AssetItem] = [:]
    @ObservationIgnored private var cachedCountByRoot: [UUID: Int] = [:]
    @ObservationIgnored private var cachedCountByFolder: [String: Int] = [:]
    @ObservationIgnored private var devicesVersion = 0
    @ObservationIgnored private var cachedDevicesVersion = -1
    @ObservationIgnored private var cachedDevices: [StorageDevice] = []

    private func rebuildLookupsIfNeeded() {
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
    private var orderSaveTask: Task<Void, Never>?
    private var toastUndoAction: (@MainActor () -> Void)?
    private var toastDismissTask: Task<Void, Never>?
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
        if selection == .downloads {
            selection = .allAssets
        }
        isSidebarVisible = true
        pendingSearchFocus = true
        focusSearchTrigger += 1
    }

    var gridColumnCount: Int {
        min(max(9 - Int(gridSizeStep.rounded()), 2), 8)
    }

    @ObservationIgnored private let catalog: CatalogStore
    @ObservationIgnored nonisolated(unsafe) private var volumeObservers: [NSObjectProtocol] = []
    @ObservationIgnored nonisolated(unsafe) private var appActiveObserver: NSObjectProtocol?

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
        case .libraryFolder(let id): return "libfolder:\(id.uuidString)"
        case .device(let id): return "device:\(id)"
        case .root(let id): return "root:\(id.uuidString)"
        case .folder(let url, _): return "folder:\(url.path)"
        }
    }

    // MARK: - Virtual Library Folders & Editable Built-in Items

    enum LibraryDropPlacement: Equatable, Sendable {
        case before
        case after
        case into
    }

    func builtInTitle(for kind: BuiltInLibraryKind) -> String {
        if let custom = builtInCustomNames[kind.rawValue], !custom.isEmpty {
            return custom
        }
        return kind.defaultTitle
    }

    func hasCustomBuiltInName(_ kind: BuiltInLibraryKind) -> Bool {
        if let custom = builtInCustomNames[kind.rawValue], !custom.isEmpty {
            return true
        }
        return false
    }

    func isBuiltInHidden(_ kind: BuiltInLibraryKind) -> Bool {
        kind.canHide && hiddenBuiltIns.contains(kind.rawValue)
    }

    var hiddenBuiltInKinds: [BuiltInLibraryKind] {
        BuiltInLibraryKind.allCases.filter { isBuiltInHidden($0) }
    }

    var hasCustomLibraryBuiltIns: Bool {
        if !builtInCustomNames.isEmpty || !hiddenBuiltIns.isEmpty { return true }
        let builtInOrder = topLevelLibraryItems.compactMap { item -> BuiltInLibraryKind? in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
        return builtInOrder != BuiltInLibraryKind.allCases
    }

    var hasAnyNestedLibraryFolders: Bool {
        libraryFolders.contains { $0.parentID != nil }
    }

    var topLevelLibraryItems: [LibrarySidebarItemID] {
        let topFolderIDs = Set(libraryFolders.filter { $0.parentID == nil }.map(\.id))
        var seen = Set<LibrarySidebarItemID>()
        var result: [LibrarySidebarItemID] = []

        for key in libraryTopLevelOrder {
            guard let item = LibrarySidebarItemID(persistenceKey: key), !seen.contains(item) else { continue }
            switch item {
            case .builtIn(let kind):
                seen.insert(item)
                if !isBuiltInHidden(kind) {
                    result.append(item)
                }
            case .folder(let id):
                if topFolderIDs.contains(id) {
                    seen.insert(item)
                    result.append(item)
                }
            }
        }

        // Ensure any built-in or top-level folder missing from order still appears cleanly
        for kind in BuiltInLibraryKind.allCases {
            let item = LibrarySidebarItemID.builtIn(kind)
            if !seen.contains(item) {
                seen.insert(item)
                if !isBuiltInHidden(kind) {
                    result.append(item)
                }
            }
        }
        for folder in libraryFolders where folder.parentID == nil {
            let item = LibrarySidebarItemID.folder(folder.id)
            if !seen.contains(item) {
                seen.insert(item)
                result.append(item)
            }
        }

        return result
    }

    func libraryFolder(withID id: UUID) -> LibraryFolder? {
        libraryFolders.first { $0.id == id }
    }

    func childLibraryFolders(of parentID: UUID) -> [LibraryFolder] {
        libraryFolders.filter { $0.parentID == parentID }
    }

    func flattenedLibraryFolders() -> [(folder: LibraryFolder, depth: Int)] {
        var result: [(folder: LibraryFolder, depth: Int)] = []
        var visited = Set<UUID>()

        func appendBranch(_ folder: LibraryFolder, depth: Int) {
            guard visited.insert(folder.id).inserted else { return }
            result.append((folder, depth))
            for child in childLibraryFolders(of: folder.id) {
                appendBranch(child, depth: depth + 1)
            }
        }

        for item in topLevelLibraryItems {
            if case .folder(let id) = item, let folder = libraryFolder(withID: id) {
                appendBranch(folder, depth: 0)
            }
        }
        return result
    }

    func isLibraryFolderExpanded(_ id: UUID) -> Bool {
        expandedLibraryFolderIDs.contains(id)
    }

    func toggleLibraryFolderExpanded(_ id: UUID) {
        if expandedLibraryFolderIDs.contains(id) {
            expandedLibraryFolderIDs.remove(id)
        } else {
            expandedLibraryFolderIDs.insert(id)
        }
        persistExpandedLibraryFolders()
    }

    func isLibraryFolder(_ candidateID: UUID, descendantOf ancestorID: UUID) -> Bool {
        var cursor = libraryFolder(withID: candidateID)?.parentID
        var hops = 0
        while let parent = cursor, hops < 64 {
            if parent == ancestorID { return true }
            cursor = libraryFolder(withID: parent)?.parentID
            hops += 1
        }
        return false
    }

    func recursiveAssetPaths(forLibraryFolder folderID: UUID) -> Set<String> {
        var paths = Set<String>()
        var visited = Set<UUID>()

        func collect(_ id: UUID) {
            guard visited.insert(id).inserted, let folder = libraryFolder(withID: id) else { return }
            for path in folder.assetPaths {
                paths.insert(path)
            }
            for child in libraryFolders where child.parentID == id {
                collect(child.id)
            }
        }

        collect(folderID)
        return paths
    }

    func assetCount(forLibraryFolder folderID: UUID) -> Int {
        rebuildLookupsIfNeeded()
        let paths = recursiveAssetPaths(forLibraryFolder: folderID)
        var count = 0
        for path in paths where cachedByID[path] != nil {
            count += 1
        }
        return count
    }

    func folderContainsAssetDirectly(_ folderID: UUID, assetPath: String) -> Bool {
        libraryFolder(withID: folderID)?.assetPaths.contains(assetPath) ?? false
    }

    func folderContainsAsset(_ folderID: UUID, assetPath: String) -> Bool {
        recursiveAssetPaths(forLibraryFolder: folderID).contains(assetPath)
    }

    func createLibraryFolder(name rawName: String, parentID: UUID? = nil, initialAssetPath: String? = nil) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let validParentID = parentID.flatMap { pid in libraryFolder(withID: pid)?.id }
        let initialPaths = initialAssetPath.map { [$0] } ?? []
        let folder = LibraryFolder(name: trimmed, parentID: validParentID, assetPaths: initialPaths)
        libraryFolders.append(folder)

        if let validParentID {
            expandedLibraryFolderIDs.insert(validParentID)
            persistExpandedLibraryFolders()
        } else {
            reconcileLibraryTopLevelOrder()
            libraryTopLevelOrder.append(LibrarySidebarItemID.folder(folder.id).persistenceKey)
        }
        persistLibrarySidebar()

        if initialAssetPath != nil {
            showToast("Created \(trimmed) and added asset", icon: "folder.badge.plus")
        } else {
            showToast("Created folder \(trimmed)", icon: "folder.badge.plus")
        }
    }

    func renameLibraryFolder(_ folderID: UUID, to rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = libraryFolders.firstIndex(where: { $0.id == folderID }),
              libraryFolders[idx].name != trimmed else { return }
        libraryFolders[idx].name = trimmed
        persistLibrarySidebar()
        showToast("Renamed folder to \(trimmed)", icon: "pencil")
    }

    func renameBuiltInLibraryItem(_ kind: BuiltInLibraryKind, to rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == kind.defaultTitle {
            builtInCustomNames.removeValue(forKey: kind.rawValue)
            persistLibrarySidebar()
            showToast("Reset name to \(kind.defaultTitle)", icon: "arrow.uturn.backward")
        } else {
            builtInCustomNames[kind.rawValue] = trimmed
            persistLibrarySidebar()
            showToast("Renamed to \(trimmed)", icon: "pencil")
        }
    }

    func setBuiltIn(_ kind: BuiltInLibraryKind, hidden: Bool) {
        guard kind.canHide else { return }
        let label = builtInTitle(for: kind)
        if hidden {
            hiddenBuiltIns.insert(kind.rawValue)
            let wasSelected = (selection == kind.selection)
            if wasSelected {
                selection = .allAssets
            }
            persistLibrarySidebar()
            showToast("Hidden \(label)", icon: "eye.slash", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                self.hiddenBuiltIns.remove(kind.rawValue)
                if wasSelected {
                    self.selection = kind.selection
                }
                self.persistLibrarySidebar()
                self.showToast("Restored \(label)", icon: "eye")
            }
        } else {
            hiddenBuiltIns.remove(kind.rawValue)
            persistLibrarySidebar()
            showToast("Showing \(label)", icon: "eye")
        }
    }

    func resetBuiltInLibraryItems() {
        builtInCustomNames.removeAll()
        hiddenBuiltIns.removeAll()
        let customTopKeys = libraryTopLevelOrder.filter { key in
            if case .folder = LibrarySidebarItemID(persistenceKey: key) { return true }
            return false
        }
        let defaultBuiltIns = BuiltInLibraryKind.allCases.map { LibrarySidebarItemID.builtIn($0).persistenceKey }
        libraryTopLevelOrder = defaultBuiltIns + customTopKeys
        reconcileLibraryTopLevelOrder()
        persistLibrarySidebar()
        showToast("Reset Library items", icon: "arrow.uturn.backward")
    }

    func deleteLibraryFolder(_ folderID: UUID) {
        guard let target = libraryFolder(withID: folderID) else { return }

        var toDelete = Set<UUID>()
        func collect(_ id: UUID) {
            guard toDelete.insert(id).inserted else { return }
            for child in libraryFolders where child.parentID == id {
                collect(child.id)
            }
        }
        collect(folderID)

        let removedFolders = libraryFolders.filter { toDelete.contains($0.id) }
        let removedOrderPositions: [(key: String, index: Int)] = libraryTopLevelOrder.enumerated().compactMap { idx, key in
            let deletedKeys = Set(toDelete.map { LibrarySidebarItemID.folder($0).persistenceKey })
            return deletedKeys.contains(key) ? (key, idx) : nil
        }
        let previousSelection = selection
        let wasSelected: Bool
        if case .libraryFolder(let activeID) = selection, toDelete.contains(activeID) {
            wasSelected = true
        } else {
            wasSelected = false
        }

        libraryFolders.removeAll { toDelete.contains($0.id) }
        let deletedKeys = Set(toDelete.map { LibrarySidebarItemID.folder($0).persistenceKey })
        libraryTopLevelOrder.removeAll { deletedKeys.contains($0) }
        expandedLibraryFolderIDs.subtract(toDelete)
        if wasSelected {
            selection = .allAssets
        }
        persistLibrarySidebar()
        persistExpandedLibraryFolders()

        showToast("Deleted \(target.name)", icon: "folder.badge.minus", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            // Merge deleted folders back without overwriting any new folders created in the meantime.
            let existingIDs = Set(self.libraryFolders.map(\.id))
            for folder in removedFolders where !existingIDs.contains(folder.id) {
                self.libraryFolders.append(folder)
            }
            for entry in removedOrderPositions where !self.libraryTopLevelOrder.contains(entry.key) {
                let idx = min(entry.index, self.libraryTopLevelOrder.count)
                self.libraryTopLevelOrder.insert(entry.key, at: idx)
            }
            self.reconcileLibraryTopLevelOrder()
            if wasSelected {
                self.selection = previousSelection
            }
            self.persistLibrarySidebar()
            self.showToast("Restored \(target.name)", icon: "folder")
        }
    }

    func addAsset(_ assetPath: String, toLibraryFolder folderID: UUID) {
        guard let idx = libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
        let folderName = libraryFolders[idx].name
        if libraryFolders[idx].assetPaths.contains(assetPath) {
            showToast("Already in \(folderName)", icon: "folder")
            return
        }
        libraryFolders[idx].assetPaths.append(assetPath)
        persistLibrarySidebar()
        showToast("Added to \(folderName)", icon: "folder.badge.plus", undoLabel: "Undo") { [weak self] in
            guard let self,
                  let restoreIdx = self.libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
            self.libraryFolders[restoreIdx].assetPaths.removeAll { $0 == assetPath }
            self.persistLibrarySidebar()
            self.showToast("Removed from \(folderName)", icon: "arrow.uturn.backward")
        }
    }

    func toggleAsset(_ assetPath: String, inLibraryFolder folderID: UUID) {
        guard let idx = libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
        if libraryFolders[idx].assetPaths.contains(assetPath) {
            removeAsset(assetPath, fromLibraryFolder: folderID)
        } else {
            addAsset(assetPath, toLibraryFolder: folderID)
        }
    }

    func removeAsset(_ assetPath: String, fromLibraryFolder folderID: UUID) {
        guard let target = libraryFolder(withID: folderID) else { return }

        var affectedIDs: [UUID] = []
        var visited = Set<UUID>()
        func collect(_ id: UUID) {
            guard visited.insert(id).inserted else { return }
            if let idx = libraryFolders.firstIndex(where: { $0.id == id }),
               libraryFolders[idx].assetPaths.contains(assetPath) {
                affectedIDs.append(id)
                libraryFolders[idx].assetPaths.removeAll { $0 == assetPath }
            }
            for child in libraryFolders where child.parentID == id {
                collect(child.id)
            }
        }
        collect(folderID)
        guard !affectedIDs.isEmpty else { return }

        persistLibrarySidebar()
        showToast("Removed from \(target.name)", icon: "folder.badge.minus", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            for id in affectedIDs {
                if let idx = self.libraryFolders.firstIndex(where: { $0.id == id }),
                   !self.libraryFolders[idx].assetPaths.contains(assetPath) {
                    self.libraryFolders[idx].assetPaths.append(assetPath)
                }
            }
            self.persistLibrarySidebar()
            self.showToast("Restored to \(target.name)", icon: "arrow.uturn.backward")
        }
    }

    func addFavoriteByPath(_ assetPath: String) {
        let favTitle = builtInTitle(for: .favorites)
        if favoritePaths.contains(assetPath) {
            showToast("Already in \(favTitle)", icon: "star.fill")
            return
        }
        favoritePaths.insert(assetPath)
        catalog.saveFavorites(favoritePaths)
        showToast("Added to \(favTitle)", icon: "star.fill", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            self.favoritePaths.remove(assetPath)
            self.catalog.saveFavorites(self.favoritePaths)
            self.showToast("Removed from \(favTitle)", icon: "star")
        }
    }

    /// Live count of favorited assets that currently exist in the library (never drifts after deletions).
    var liveFavoriteCount: Int {
        rebuildLookupsIfNeeded()
        var count = 0
        for path in favoritePaths where cachedByID[path] != nil {
            count += 1
        }
        return count
    }

    func canNudgeLibraryItem(_ item: LibrarySidebarItemID, direction: Int) -> Bool {
        switch item {
        case .builtIn:
            let visible = topLevelLibraryItems
            guard let idx = visible.firstIndex(of: item) else { return false }
            let next = idx + direction
            return visible.indices.contains(next)
        case .folder(let id):
            guard let folder = libraryFolder(withID: id) else { return false }
            if let parentID = folder.parentID {
                let siblings = childLibraryFolders(of: parentID)
                guard let idx = siblings.firstIndex(where: { $0.id == id }) else { return false }
                return siblings.indices.contains(idx + direction)
            } else {
                let visible = topLevelLibraryItems
                guard let idx = visible.firstIndex(of: item) else { return false }
                return visible.indices.contains(idx + direction)
            }
        }
    }

    func nudgeLibraryItem(_ item: LibrarySidebarItemID, direction: Int) {
        switch item {
        case .builtIn:
            let visible = topLevelLibraryItems
            guard let idx = visible.firstIndex(of: item) else { return }
            let targetIdx = idx + direction
            guard visible.indices.contains(targetIdx) else { return }
            moveLibrarySidebarItem(
                key: item.persistenceKey,
                targetKey: visible[targetIdx].persistenceKey,
                placement: direction < 0 ? .before : .after
            )
        case .folder(let id):
            guard let folder = libraryFolder(withID: id) else { return }
            if let parentID = folder.parentID {
                let siblings = childLibraryFolders(of: parentID)
                guard let idx = siblings.firstIndex(where: { $0.id == id }) else { return }
                let targetIdx = idx + direction
                guard siblings.indices.contains(targetIdx) else { return }
                moveLibrarySidebarItem(
                    key: item.persistenceKey,
                    targetKey: LibrarySidebarItemID.folder(siblings[targetIdx].id).persistenceKey,
                    placement: direction < 0 ? .before : .after
                )
            } else {
                let visible = topLevelLibraryItems
                guard let idx = visible.firstIndex(of: item) else { return }
                let targetIdx = idx + direction
                guard visible.indices.contains(targetIdx) else { return }
                moveLibrarySidebarItem(
                    key: item.persistenceKey,
                    targetKey: visible[targetIdx].persistenceKey,
                    placement: direction < 0 ? .before : .after
                )
            }
        }
    }

    func moveLibraryFolderToTopLevel(_ folderID: UUID) {
        guard let idx = libraryFolders.firstIndex(where: { $0.id == folderID }),
              libraryFolders[idx].parentID != nil else { return }
        libraryFolders[idx].parentID = nil
        reconcileLibraryTopLevelOrder()
        let key = LibrarySidebarItemID.folder(folderID).persistenceKey
        if !libraryTopLevelOrder.contains(key) {
            libraryTopLevelOrder.append(key)
        }
        persistLibrarySidebar()
    }

    func canMoveLibrarySidebarItem(key draggedKey: String, targetKey: String, placement: LibraryDropPlacement) -> Bool {
        guard draggedKey != targetKey,
              let dragged = LibrarySidebarItemID(persistenceKey: draggedKey),
              let target = LibrarySidebarItemID(persistenceKey: targetKey) else { return false }

        switch (dragged, target) {
        case (.builtIn, .builtIn):
            return placement != .into
        case (.builtIn, .folder(let targetID)):
            guard placement != .into,
                  let targetFolder = libraryFolder(withID: targetID) else { return false }
            return targetFolder.parentID == nil
        case (.folder(let dragID), .builtIn):
            return placement != .into && libraryFolder(withID: dragID) != nil
        case (.folder(let dragID), .folder(let targetID)):
            guard dragID != targetID,
                  libraryFolder(withID: dragID) != nil,
                  libraryFolder(withID: targetID) != nil else { return false }
            if isLibraryFolder(targetID, descendantOf: dragID) { return false }
            return true
        }
    }

    func moveLibrarySidebarItem(key draggedKey: String, targetKey: String, placement: LibraryDropPlacement) {
        guard canMoveLibrarySidebarItem(key: draggedKey, targetKey: targetKey, placement: placement),
              let dragged = LibrarySidebarItemID(persistenceKey: draggedKey),
              let target = LibrarySidebarItemID(persistenceKey: targetKey) else { return }

        reconcileLibraryTopLevelOrder()

        switch placement {
        case .into:
            guard case .folder(let dragID) = dragged,
                  case .folder(let targetID) = target,
                  let dragIdx = libraryFolders.firstIndex(where: { $0.id == dragID }) else { return }
            var folder = libraryFolders.remove(at: dragIdx)
            folder.parentID = targetID
            libraryFolders.append(folder)
            libraryTopLevelOrder.removeAll { $0 == draggedKey }
            expandedLibraryFolderIDs.insert(targetID)
            persistExpandedLibraryFolders()
            persistLibrarySidebar()

        case .before, .after:
            let targetParentID: UUID?
            if case .folder(let targetID) = target {
                targetParentID = libraryFolder(withID: targetID)?.parentID
            } else {
                targetParentID = nil
            }

            if let newParentID = targetParentID {
                // Reordering or moving into a nested parent's sibling list
                guard case .folder(let dragID) = dragged,
                      case .folder(let targetID) = target,
                      let dragIdx = libraryFolders.firstIndex(where: { $0.id == dragID }) else { return }
                var moved = libraryFolders.remove(at: dragIdx)
                moved.parentID = newParentID
                libraryTopLevelOrder.removeAll { $0 == draggedKey }

                if let targetIdx = libraryFolders.firstIndex(where: { $0.id == targetID }) {
                    let insertAt = placement == .before ? targetIdx : targetIdx + 1
                    libraryFolders.insert(moved, at: min(insertAt, libraryFolders.count))
                } else {
                    libraryFolders.append(moved)
                }
                persistLibrarySidebar()
            } else {
                // Moving to / reordering in the top-level Library list
                if case .folder(let dragID) = dragged,
                   let dragIdx = libraryFolders.firstIndex(where: { $0.id == dragID }) {
                    libraryFolders[dragIdx].parentID = nil
                }
                libraryTopLevelOrder.removeAll { $0 == draggedKey }
                if let targetIdx = libraryTopLevelOrder.firstIndex(of: targetKey) {
                    let insertAt = placement == .before ? targetIdx : targetIdx + 1
                    libraryTopLevelOrder.insert(draggedKey, at: min(insertAt, libraryTopLevelOrder.count))
                } else {
                    libraryTopLevelOrder.append(draggedKey)
                }
                persistLibrarySidebar()
            }
        }
    }

    private func reconcileLibraryTopLevelOrder() {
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

    private func persistLibrarySidebar() {
        let snapshot = PersistedLibrarySidebar(
            folders: libraryFolders,
            topLevelOrder: libraryTopLevelOrder,
            builtInCustomNames: builtInCustomNames,
            hiddenBuiltIns: Array(hiddenBuiltIns)
        )
        catalog.saveLibrarySidebar(snapshot)
    }

    private func persistExpandedLibraryFolders() {
        persistUIState()
    }

    // MARK: - Devices & Collapsible Folder Tree

    func effectiveDeviceID(for root: StorageRoot) -> String {
        if let id = root.deviceID, !id.isEmpty {
            return id
        }
        return StorageDeviceResolver.resolve(path: root.path, fallbackKind: root.kind).id
    }

    func displayName(for root: StorageRoot) -> String {
        if root.kind == .local && root.name == "Pictures (Local)" {
            return "Pictures"
        }
        return root.name
    }

    func defaultDeviceName(for deviceID: String, roots deviceRoots: [StorageRoot], kind: StorageKind) -> String {
        if deviceID == StorageDeviceResolver.localDeviceID || kind == .local {
            return StorageDeviceResolver.localComputerName()
        }
        if let stored = deviceRoots.compactMap(\.deviceName).first(where: { !$0.isEmpty }) {
            return stored
        }
        if let first = deviceRoots.first {
            return StorageDeviceResolver.resolve(path: first.path, fallbackKind: first.kind).name
        }
        return "Device"
    }

    func deviceDisplayName(for deviceID: String, roots deviceRoots: [StorageRoot], kind: StorageKind) -> String {
        if let custom = customDeviceNames[deviceID], !custom.isEmpty {
            return custom
        }
        return defaultDeviceName(for: deviceID, roots: deviceRoots, kind: kind)
    }

    func hasCustomDeviceName(_ deviceID: String) -> Bool {
        if let custom = customDeviceNames[deviceID], !custom.isEmpty {
            return true
        }
        return false
    }

    func renameDevice(_ device: StorageDevice, to rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName = defaultDeviceName(for: device.id, roots: device.roots, kind: device.kind)
        if trimmed.isEmpty || trimmed == defaultName {
            customDeviceNames.removeValue(forKey: device.id)
            persistDeviceNames()
            showToast("Reset device name to \(defaultName)", icon: "arrow.uturn.backward")
        } else {
            customDeviceNames[device.id] = trimmed
            persistDeviceNames()
            showToast("Renamed device to \(trimmed)", icon: "pencil")
        }
    }

    private func deviceSortRank(_ kind: StorageKind) -> Int {
        switch kind {
        case .smb: return 0
        case .local: return 1
        case .external: return 2
        }
    }

    func isRootAccessible(_ root: StorageRoot) -> Bool {
        if root.kind == .local { return true }
        return rootReachability[root.id] ?? true
    }

    var devices: [StorageDevice] {
        _ = (roots, customDeviceNames, rootReachability)
        if cachedDevicesVersion == devicesVersion { return cachedDevices }
        var grouped: [String: [StorageRoot]] = [:]
        for root in roots {
            grouped[effectiveDeviceID(for: root), default: []].append(root)
        }
        let list: [StorageDevice] = grouped.map { devID, deviceRoots in
            let sortedRoots = deviceRoots.sorted {
                displayName(for: $0).localizedStandardCompare(displayName(for: $1)) == .orderedAscending
            }
            let kind: StorageKind
            if devID == StorageDeviceResolver.localDeviceID {
                kind = .local
            } else if deviceRoots.contains(where: { $0.kind == .smb }) {
                kind = .smb
            } else if deviceRoots.contains(where: { $0.kind == .external }) {
                kind = .external
            } else {
                kind = deviceRoots.first?.kind ?? .local
            }
            let name = deviceDisplayName(for: devID, roots: sortedRoots, kind: kind)
            let accessibleCount = sortedRoots.filter { isRootAccessible($0) }.count
            let allOnline = kind == .local || accessibleCount == sortedRoots.count
            return StorageDevice(
                id: devID,
                name: name,
                kind: kind,
                roots: sortedRoots,
                allOnline: allOnline
            )
        }
        let sorted = list.sorted { a, b in
            let ra = deviceSortRank(a.kind)
            let rb = deviceSortRank(b.kind)
            if ra != rb { return ra < rb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        cachedDevices = sorted
        cachedDevicesVersion = devicesVersion
        return sorted
    }

    func roots(forDevice deviceID: String) -> [StorageRoot] {
        roots.filter { effectiveDeviceID(for: $0) == deviceID }
    }

    func device(for root: StorageRoot) -> StorageDevice? {
        let id = effectiveDeviceID(for: root)
        return devices.first(where: { $0.id == id })
    }

    func assetCount(forDevice deviceID: String) -> Int {
        rebuildLookupsIfNeeded()
        return roots(forDevice: deviceID).reduce(0) { $0 + (cachedCountByRoot[$1.id] ?? 0) }
    }

    func assetCount(forFolder url: URL, fallback: Int = 0) -> Int {
        rebuildLookupsIfNeeded()
        let key = StorageDeviceResolver.normalizePath(url.path)
        return cachedCountByFolder[key] ?? fallback
    }

    func isDeviceExpanded(_ deviceID: String) -> Bool {
        !collapsedDeviceIDs.contains(deviceID)
    }

    func toggleDeviceExpanded(_ deviceID: String) {
        if collapsedDeviceIDs.contains(deviceID) {
            collapsedDeviceIDs.remove(deviceID)
        } else {
            collapsedDeviceIDs.insert(deviceID)
        }
        persistSidebarExpansion()
    }

    func isFolderExpanded(_ path: String) -> Bool {
        expandedFolderPaths.contains(StorageDeviceResolver.normalizePath(path))
    }

    func toggleFolderExpanded(_ path: String) {
        let key = StorageDeviceResolver.normalizePath(path)
        if expandedFolderPaths.contains(key) {
            expandedFolderPaths.remove(key)
        } else {
            expandedFolderPaths.insert(key)
        }
        persistSidebarExpansion()
    }

    private func persistDeviceNames() {
        persistUIState()
    }

    private func persistSidebarExpansion() {
        persistUIState()
    }

    private func persistUIState() {
        catalog.saveUIState(PersistedUIState(
            sortOrder: sortOrder.rawValue,
            sidebarWidth: Double(sidebarWidth),
            inspectorWidth: Double(inspectorWidth),
            customDeviceNames: customDeviceNames,
            collapsedDeviceIDs: Array(collapsedDeviceIDs),
            expandedFolderPaths: Array(expandedFolderPaths),
            expandedLibraryFolderIDs: expandedLibraryFolderIDs.map(\.uuidString)
        ))
    }

    private func applyResolvedDevices(_ resolvedByRootID: [UUID: ResolvedStorageDevice]) {
        guard !resolvedByRootID.isEmpty else { return }
        var changed = false
        var migratedIDs: [String: String] = [:]

        for idx in roots.indices {
            let root = roots[idx]
            guard let resolved = resolvedByRootID[root.id] else { continue }
            let previousID = root.deviceID
            if root.deviceID != resolved.id || root.deviceName != resolved.name || root.kind != resolved.kind || (resolved.volumeUUID != nil && root.volumeUUID != resolved.volumeUUID) {
                if let previousID, previousID.hasPrefix("smb-vol:"), resolved.id.hasPrefix("smb:") {
                    migratedIDs[previousID] = resolved.id
                }
                roots[idx].deviceID = resolved.id
                roots[idx].deviceName = resolved.name
                roots[idx].kind = resolved.kind
                if let volUUID = resolved.volumeUUID {
                    roots[idx].volumeUUID = volUUID
                }
                changed = true
            }
        }

        if !migratedIDs.isEmpty {
            var expansionChanged = false
            var namesChanged = false
            for (oldID, newID) in migratedIDs {
                if case .device(let currentID) = selection, currentID == oldID {
                    selection = .device(newID)
                }
                if collapsedDeviceIDs.remove(oldID) != nil {
                    collapsedDeviceIDs.insert(newID)
                    expansionChanged = true
                }
                if let customName = customDeviceNames.removeValue(forKey: oldID) {
                    if customDeviceNames[newID] == nil {
                        customDeviceNames[newID] = customName
                    }
                    namesChanged = true
                }
            }
            if expansionChanged { persistSidebarExpansion() }
            if namesChanged { persistDeviceNames() }
        }

        if changed {
            listVersion &+= 1
            persistRoots()
        }
    }

    func displayName(for item: AssetItem) -> String {
        customNamesByPath[item.id] ?? item.filename
    }

    func isVirtualName(for item: AssetItem) -> Bool {
        customNamesByPath[item.id] != nil
    }

    /// Sort menu click. Choosing the active Alphabetical or Date option again flips its direction.
    func chooseSort(_ kind: SortKind) {
        // Replay the grid's fade-in only if the order on screen actually changed (not when clicking the
        // active Custom option, or switching to Custom for the first time, which keeps the current order).
        let before = filteredAssets.map(\.id)
        defer { if filteredAssets.map(\.id) != before { gridRevealToken += 1 } }
        switch kind {
        case .alphabetical:
            if sortOrder.kind == .alphabetical {
                sortOrder = sortOrder == .nameAsc ? .nameDesc : .nameAsc
                return
            }
            sortOrder = .nameAsc
        case .date:
            if sortOrder.kind == .date {
                sortOrder = sortOrder == .dateNewest ? .dateOldest : .dateNewest
                return
            }
            sortOrder = .dateNewest
        case .custom:
            if sortOrder == .custom { return }
            // Never arranged here: start from the full view's current order, so nothing jumps and
            // hidden search results aren't dropped.
            if (customOrderByView[currentViewKey] ?? []).isEmpty {
                customOrderByView[currentViewKey] = filterAndSort(allAssets, ignoreSearch: true).map(\.id)
                persistCustomOrder()
                markBoardChanged([.order])
            }
            sortOrder = .custom
        }
    }

    /// Saves a new order for the pictures on screen (from a drag). Pictures saved in this view's order
    /// but not on screen (e.g. filtered out by Search) keep their slots; on-screen ones take the new sequence.
    func applyOrder(_ newVisibleOrder: [String], columns: [String: Int]? = nil, columnCount: Int = 0) {
        let key = currentViewKey
        guard !newVisibleOrder.isEmpty else { return }
        let isFilteredBySearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let fullViewIDs = isFilteredBySearch
            ? filterAndSort(allAssets, ignoreSearch: true).map(\.id)
            : filteredAssets.map(\.id)

        if sortOrder != .custom {
            // Preserve any existing custom order when dragging during a search; otherwise seed from
            // the full view's current order so items outside the search filter aren't wiped out.
            if !isFilteredBySearch || (customOrderByView[key] ?? []).isEmpty {
                customOrderByView[key] = fullViewIDs
            }
            sortOrder = .custom
        }

        // Deduplicate order so a duplicate ID can never shift the visible slot iterator.
        var seen = Set<String>()
        var order = (customOrderByView[key] ?? fullViewIDs).filter { seen.insert($0).inserted }
        let missing = fullViewIDs.filter { !seen.contains($0) }
        if !missing.isEmpty { order = missing + order }

        let visible = Set(newVisibleOrder)
        var next = newVisibleOrder.makeIterator()
        order = order.map { visible.contains($0) ? (next.next() ?? $0) : $0 }
        customOrderByView[key] = order
        persistCustomOrder()
        if let columns {
            let memKey = "\(key)|\(columnCount)"
            if isFilteredBySearch, var existingCols = columnMemory[memKey] {
                for (id, col) in columns { existingCols[id] = col }
                columnMemory[memKey] = existingCols
            } else {
                columnMemory[memKey] = columns
            }
            persistColumnMemory()
        }
        markBoardChanged(columns == nil ? [.order] : [.order, .columns])
    }

    // MARK: Saving each folder's arrangement in the folder (BoardSync.swift)

    /// When each kind of arrangement was last changed, per view, by this Mac or adopted from another.
    @ObservationIgnored private var boardStamps: [String: [String: BoardStamp]] = [:]
    @ObservationIgnored private var boardWriteTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var boardReadInFlight = false
    @ObservationIgnored private var boardSyncPending = false
    @ObservationIgnored nonisolated(unsafe) private var boardTimer: Timer?
    /// Newest time seen, so a Mac whose clock runs behind still stamps its changes as newer.
    @ObservationIgnored var boardClock: Double = 0
    /// Views whose `.board` write failed (e.g. NAS offline) so they retry automatically once the NAS reconnects.
    @ObservationIgnored var dirtyBoardKeys: Set<String> = []

    /// Exact match for `columnMemory` keys (`"\(viewKey)|\(columns)"`) so folders containing `|` in their
    /// name (e.g., `Ref|v2`) never collide with sibling folder `Ref`.
    static func columnMemoryColumnCount(memKey: String, viewKey: String) -> String? {
        guard memKey.hasPrefix(viewKey + "|") else { return nil }
        let suffix = String(memKey.dropFirst(viewKey.count + 1))
        guard !suffix.isEmpty, Int(suffix) != nil else { return nil }
        return suffix
    }

    /// This Mac's file name in every `.board` folder, made once and kept.
    @ObservationIgnored private let boardFileName: String = {
        let defaultsKey = "AssetManager.BoardMacID.v1"
        if let saved = UserDefaults.standard.string(forKey: defaultsKey) { return "mac-\(saved).json" }
        let made = String(UUID().uuidString.prefix(8)).lowercased()
        UserDefaults.standard.set(made, forKey: defaultsKey)
        return "mac-\(made).json"
    }()

    /// The folder a view's arrangement is saved in: only real folders have one.
    private func boardFolder(for key: String) -> URL? {
        if key.hasPrefix("folder:") { return URL(fileURLWithPath: String(key.dropFirst(7)), isDirectory: true) }
        if key.hasPrefix("root:"), let id = UUID(uuidString: String(key.dropFirst(5))),
           let root = roots.first(where: { $0.id == id }) {
            return URL(fileURLWithPath: root.path, isDirectory: true)
        }
        return nil
    }

    private func nextBoardStamp() -> BoardStamp {
        boardClock = max(Date().timeIntervalSince1970, boardClock + 0.001)
        return BoardStamp(at: boardClock, by: boardFileName)
    }

    private func persistBoardStamps() {
        catalog.saveBoardStamps(boardStamps)
    }

    func markBoardChanged(_ kinds: [BoardKind], key: String? = nil) {
        let key = key ?? currentViewKey
        guard boardFolder(for: key) != nil else { return }
        let stamp = nextBoardStamp()
        for kind in kinds { boardStamps[key, default: [:]][kind.rawValue] = stamp }
        persistBoardStamps()
        scheduleBoardWrite(key)
    }

    private func markBoardChangedAfterRename(_ newPath: String) {
        for key in Set(customOrderByView.keys).union(mosaicRoles.keys) where boardFolder(for: key) != nil {
            let inOrder = customOrderByView[key]?.contains(newPath) ?? false
            let inMosaic = mosaicRoles[key]?[newPath] != nil
            let inColumns = columnMemory.contains { Self.columnMemoryColumnCount(memKey: $0.key, viewKey: key) != nil && $0.value[newPath] != nil }
            var kinds: [BoardKind] = []
            if inOrder { kinds.append(.order) }
            if inColumns { kinds.append(.columns) }
            if inMosaic { kinds.append(.mosaic) }
            if !kinds.isEmpty { markBoardChanged(kinds, key: key) }
        }
    }

    /// Writes a second after the last change, so a burst of changes is one write to the NAS.
    private func scheduleBoardWrite(_ key: String) {
        boardWriteTasks[key]?.cancel()
        boardWriteTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let folder = self.boardFolder(for: key) else { return }
            let file = self.boardFile(for: key, folder: folder)
            let name = self.boardFileName
            let ok = await Task.detached(priority: .utility) { BoardIO.write(file, named: name, folder: folder) }.value
            if ok {
                self.dirtyBoardKeys.remove(key)
            } else {
                self.dirtyBoardKeys.insert(key)
            }
        }
    }

    /// This Mac's arrangement of a view, with paths made relative to the folder.
    private func boardFile(for key: String, folder: URL) -> BoardFile {
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        func rel(_ path: String) -> String? { path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil }
        let stamps = boardStamps[key] ?? [:]
        var file = BoardFile()
        if let st = stamps[BoardKind.settings.rawValue], let v = viewSettings[key] {
            file.settings = Stamped(stamp: st, value: BoardSettings(mode: v.mode, sort: v.sort))
        }
        if let st = stamps[BoardKind.order.rawValue] {
            file.order = Stamped(stamp: st, value: (customOrderByView[key] ?? []).compactMap(rel))
        }
        if let st = stamps[BoardKind.columns.rawValue] {
            var cols: [String: [String: Int]] = [:]
            for (memKey, memory) in columnMemory {
                guard let count = Self.columnMemoryColumnCount(memKey: memKey, viewKey: key) else { continue }
                cols[count] = Dictionary(memory.compactMap { k, v in rel(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
            }
            file.columns = Stamped(stamp: st, value: cols)
        }
        if let st = stamps[BoardKind.mosaic.rawValue] {
            let chosen = mosaicRoles[key] ?? [:]
            file.mosaic = Stamped(stamp: st, value: Dictionary(chosen.compactMap { k, v in rel(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a }))
        }
        return file
    }

    /// Checks the open folder for changes from the other Mac every few seconds, and when the app comes
    /// back to the front. (A Mac isn't told when a file on the NAS changes, so it has to look.)
    private func startBoardSync() {
        boardTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard NSApp?.isActive ?? false else { return }
                self?.syncBoard()
            }
        }
        appActiveObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.syncBoard() }
        }
    }

    /// Reads the open folder's `.board` files and takes any newer arrangement from another Mac.
    func syncBoard() {
        let key = currentViewKey
        guard drag.draggingID == nil, heroZoom == nil,
              let folder = boardFolder(for: key) else { return }
        if boardReadInFlight {
            boardSyncPending = true
            return
        }
        boardReadInFlight = true
        boardSyncPending = false
        Task { @MainActor [weak self] in
            let files = await Task.detached(priority: .utility) { BoardIO.read(folder: folder) }.value
            guard let self else { return }
            self.boardReadInFlight = false
            // Re-check after the NAS read returns: never pull cards out from under a drag or zoom.
            if self.drag.draggingID == nil, self.heroZoom == nil {
                self.mergeBoard(files, key: key, folder: folder)
            } else {
                self.boardSyncPending = true
            }
            if self.boardSyncPending, self.drag.draggingID == nil, self.heroZoom == nil {
                self.boardSyncPending = false
                if self.currentViewKey != key {
                    self.syncBoard()
                }
            }
        }
    }

    private func mergeBoard(_ files: [String: BoardFile], key: String, folder: URL) {
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        func full(_ rel: String) -> String { prefix + rel }
        var stamps = boardStamps[key] ?? [:]
        func newest<V>(_ pick: (BoardFile) -> Stamped<V>?) -> Stamped<V>? {
            var best: Stamped<V>?
            for file in files.values {
                if let s = pick(file), s.stamp.isNewer(than: best?.stamp) { best = s }
            }
            return best
        }
        func adopt(_ kind: BoardKind, _ stamp: BoardStamp) -> Bool {
            guard stamp.isNewer(than: stamps[kind.rawValue]) else { return false }
            stamps[kind.rawValue] = stamp
            boardClock = max(boardClock, stamp.at)
            return true
        }
        var changedOnScreen = false
        if let s = newest({ $0.settings }), adopt(.settings, s.stamp) {
            viewSettings[key] = StoredViewSettings(mode: s.value.mode, sort: s.value.sort)
            persistViewSettings()
            if key == currentViewKey { applyViewSettings(); changedOnScreen = true }
        }
        if let s = newest({ $0.order }), adopt(.order, s.stamp) {
            customOrderByView[key] = s.value.map(full)
            persistCustomOrder()
            changedOnScreen = changedOnScreen || key == currentViewKey
        }
        if let s = newest({ $0.columns }), adopt(.columns, s.stamp) {
            for memKey in columnMemory.keys where Self.columnMemoryColumnCount(memKey: memKey, viewKey: key) != nil {
                columnMemory[memKey] = nil
            }
            for (count, memory) in s.value {
                columnMemory["\(key)|\(count)"] = Dictionary(memory.map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            }
            persistColumnMemory()
            changedOnScreen = changedOnScreen || key == currentViewKey
        }
        if let s = newest({ $0.mosaic }), adopt(.mosaic, s.stamp) {
            mosaicRoles[key] = Dictionary(s.value.map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            persistMosaicRoles()
            changedOnScreen = changedOnScreen || key == currentViewKey
        }
        // Retry any earlier offline write once the folder is reachable again.
        if dirtyBoardKeys.contains(key) {
            scheduleBoardWrite(key)
        }
        // Moving over from before: this Mac's arrangement of the folder, saved only on this Mac, is
        // written into the folder once (stamped as old, so anything the other Mac changed since wins).
        if files[boardFileName] == nil {
            var migrated = false
            func old(_ kind: BoardKind, has: Bool) {
                guard has, stamps[kind.rawValue] == nil else { return }
                stamps[kind.rawValue] = BoardStamp(at: 1, by: boardFileName)
                migrated = true
            }
            old(.settings, has: viewSettings[key] != nil)
            old(.order, has: !(customOrderByView[key] ?? []).isEmpty)
            old(.columns, has: columnMemory.keys.contains { Self.columnMemoryColumnCount(memKey: $0, viewKey: key) != nil })
            old(.mosaic, has: !(mosaicRoles[key] ?? [:]).isEmpty)
            let hasOwn = BoardKind.allCases.contains { stamps[$0.rawValue]?.by == boardFileName }
            if migrated || hasOwn {
                boardStamps[key] = stamps
                persistBoardStamps()
                scheduleBoardWrite(key)
            }
        }
        if boardStamps[key] != stamps {
            boardStamps[key] = stamps
            persistBoardStamps()
        }
        // A change from the other Mac fades in like a new sort.
        if changedOnScreen { gridRevealToken += 1 }
    }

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

    /// One per picture (-1 = automatic); empty when none is chosen or not in Mosaic.
    func mosaicRoleOverrides(for items: [AssetItem]) -> [Int] {
        guard viewMode == .mosaic, let chosen = mosaicRoles[currentViewKey], !chosen.isEmpty else { return [] }
        return items.map { chosen[$0.id] ?? -1 }
    }

    func setMosaicRole(_ item: AssetItem, to role: Int) {
        mosaicRoles[currentViewKey, default: [:]][item.id] = min(max(role, 0), 2)
        persistMosaicRoles()
        markBoardChanged([.mosaic])
    }

    func hasChosenMosaicRole(_ item: AssetItem) -> Bool {
        mosaicRoles[currentViewKey]?[item.id] != nil
    }

    func resetMosaicRole(_ item: AssetItem) {
        guard mosaicRoles[currentViewKey]?.removeValue(forKey: item.id) != nil else { return }
        persistMosaicRoles()
        markBoardChanged([.mosaic])
    }

    private func persistMosaicRoles() {
        catalog.saveMosaicRoles(mosaicRoles)
    }

    func columnHints(for items: [AssetItem], columns: Int) -> [Int] {
        guard viewMode == .masonry, sortOrder == .custom,
              let memory = columnMemory["\(currentViewKey)|\(columns)"], !memory.isEmpty else { return [] }
        return items.map { memory[$0.id] ?? -1 }
    }

    func tidyColumns() {
        guard columnMemory.removeValue(forKey: "\(currentViewKey)|\(renderedGridColumns)") != nil else { return }
        persistColumnMemory()
        markBoardChanged([.columns])
    }

    private func persistColumnMemory() {
        catalog.saveColumnMemory(columnMemory)
    }

    func renameAsset(_ item: AssetItem, to rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.contains("/") || trimmed.contains(":") || trimmed == "." || trimmed == ".." || trimmed.hasPrefix(".") {
            showToast("Name can't start with . or contain / or :", icon: "exclamationmark.triangle", isError: true)
            return
        }

        let ext = item.url.pathExtension
        let finalName: String
        if !ext.isEmpty && !trimmed.lowercased().hasSuffix(".\(ext.lowercased())") {
            finalName = "\(trimmed).\(ext)"
        } else {
            finalName = trimmed
        }

        let oldDisplay = displayName(for: item)
        guard finalName != oldDisplay else { return }

        let rootKind = roots.first(where: { $0.id == item.rootID })?.kind
        let isSMB = rootKind == .smb || (rootKind == nil && item.url.path.hasPrefix("/Volumes/"))
        if isSMB {
            let previousVirtual = customNamesByPath[item.url.path]
            if finalName == item.filename {
                customNamesByPath.removeValue(forKey: item.url.path)
            } else {
                customNamesByPath[item.url.path] = finalName
            }
            persistCustomNames()
            showToast("Renamed to \(finalName)", icon: "pencil", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                if let previousVirtual {
                    self.customNamesByPath[item.url.path] = previousVirtual
                } else {
                    self.customNamesByPath.removeValue(forKey: item.url.path)
                }
                self.persistCustomNames()
                self.showToast("Restored name", icon: "arrow.uturn.backward")
            }
        } else {
            let oldURL = item.url
            let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(finalName)
            guard oldURL != newURL else { return }
            let isCaseOnlyRename = oldURL.path.lowercased() == newURL.path.lowercased()
            if !isCaseOnlyRename, FileManager.default.fileExists(atPath: newURL.path) {
                showToast("A file named \(finalName) already exists", icon: "exclamationmark.triangle", isError: true)
                return
            }
            do {
                try FileManager.default.moveItem(at: oldURL, to: newURL)
                replaceAssetURL(from: oldURL, to: newURL)
                showToast("Renamed to \(finalName)", icon: "pencil", undoLabel: "Undo") { [weak self] in
                    guard let self else { return }
                    do {
                        try FileManager.default.moveItem(at: newURL, to: oldURL)
                        self.replaceAssetURL(from: newURL, to: oldURL)
                        self.showToast("Restored \(oldURL.lastPathComponent)", icon: "arrow.uturn.backward")
                    } catch {
                        self.showToast("Couldn't undo rename", icon: "exclamationmark.triangle", isError: true)
                    }
                }
            } catch {
                showToast("Rename failed: \(error.localizedDescription)", icon: "exclamationmark.triangle", isError: true)
            }
        }
    }

    private func replaceAssetURL(from oldURL: URL, to newURL: URL) {
        let oldPath = oldURL.path
        let newPath = newURL.path
        if let idx = allAssets.firstIndex(where: { $0.url.path == oldPath }) {
            let old = allAssets[idx]
            // Invalidate any in-flight background scan for this root so it cannot revert the rename.
            scanGenerationByRoot[old.rootID, default: 0] += 1
            allAssets[idx] = AssetItem(
                url: newURL,
                rootID: old.rootID,
                filename: newURL.lastPathComponent,
                fileExtension: newURL.pathExtension.lowercased(),
                mediaType: old.mediaType,
                fileSize: old.fileSize,
                dateModified: old.dateModified,
                dateAdded: old.dateAdded,
                pixelWidth: old.pixelWidth,
                pixelHeight: old.pixelHeight,
                durationSeconds: old.durationSeconds,
                sourceURL: old.sourceURL,
                sourceTool: old.sourceTool,
                metadataProbed: old.metadataProbed
            )
            catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
        }
        if let virtualName = customNamesByPath.removeValue(forKey: oldPath) {
            customNamesByPath[newPath] = virtualName
            persistCustomNames()
        }
        if favoritePaths.remove(oldPath) != nil {
            favoritePaths.insert(newPath)
            catalog.saveFavorites(favoritePaths)
        }
        for (viewKey, list) in customOrderByView {
            if list.contains(oldPath) {
                customOrderByView[viewKey] = list.map { $0 == oldPath ? newPath : $0 }
            }
        }
        persistCustomOrder()
        var movedColumns = false
        for (key, memory) in columnMemory {
            if let column = memory[oldPath] {
                columnMemory[key]?[oldPath] = nil
                columnMemory[key]?[newPath] = column
                movedColumns = true
            }
        }
        if movedColumns { persistColumnMemory() }
        var movedRoles = false
        for (key, chosen) in mosaicRoles {
            if let role = chosen[oldPath] {
                mosaicRoles[key]?[oldPath] = nil
                mosaicRoles[key]?[newPath] = role
                movedRoles = true
            }
        }
        if movedRoles { persistMosaicRoles() }
        var movedLibraryFolders = false
        for idx in libraryFolders.indices {
            if libraryFolders[idx].assetPaths.contains(oldPath) {
                libraryFolders[idx].assetPaths = libraryFolders[idx].assetPaths.map { $0 == oldPath ? newPath : $0 }
                movedLibraryFolders = true
            }
        }
        if movedLibraryFolders { persistLibrarySidebar() }
        markBoardChangedAfterRename(newPath)
        if selectedAssetID == oldPath { selectedAssetID = newPath }
        if lightboxAssetID == oldPath { lightboxAssetID = newPath }
    }

    private func persistCustomOrder() {
        orderSaveTask?.cancel()
        let snapshot = customOrderByView
        orderSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.catalog.saveCustomOrder(snapshot)
        }
    }

    private func persistCustomNames() {
        catalog.saveCustomNames(customNamesByPath)
    }

    var filteredAssets: [AssetItem] {
        // Read every input so screens watching this list still update when one changes.
        _ = (allAssets, roots, favoritePaths, selection, searchQuery, sortOrder, customOrderByView, customNamesByPath, libraryFolders)
        if cachedListVersion == listVersion { return cachedList }
        let list = buildFilteredAssets()
        cachedList = list
        cachedListVersion = listVersion
        return list
    }

    private func buildFilteredAssets() -> [AssetItem] {
        filterAndSort(allAssets)
    }

    private func filterAndSort(_ source: [AssetItem], ignoreSearch: Bool = false) -> [AssetItem] {
        let base: [AssetItem]
        switch selection {
        case .allAssets:
            base = source
        case .recent:
            let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
            base = source.filter { $0.dateModified >= cutoff }
        case .favorites:
            base = source.filter { favoritePaths.contains($0.id) }
        case .downloads:
            base = []
        case .libraryFolder(let folderID):
            let paths = recursiveAssetPaths(forLibraryFolder: folderID)
            base = source.filter { paths.contains($0.id) }
        case .device(let deviceID):
            let rootIDs = Set(roots(forDevice: deviceID).map(\.id))
            base = source.filter { rootIDs.contains($0.rootID) }
        case .root(let rootID):
            base = source.filter { $0.rootID == rootID }
        case .folder(let folderURL, _):
            let prefix = folderURL.path.hasSuffix("/") ? folderURL.path : folderURL.path + "/"
            base = source.filter { $0.id.hasPrefix(prefix) }
        }

        let q = ignoreSearch ? "" : searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched: [AssetItem]
        if q.isEmpty {
            matched = base
        } else {
            matched = base.filter { item in
                displayName(for: item).lowercased().contains(q)
                || item.filename.lowercased().contains(q)
                || item.fileExtension.lowercased().contains(q)
                || (item.sourceURL?.lowercased().contains(q) ?? false)
                || (item.sourceTool?.lowercased().contains(q) ?? false)
            }
        }

        switch sortOrder {
        case .dateNewest:
            return matched.sorted { $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id }
        case .dateOldest:
            return matched.sorted { $0.dateAdded != $1.dateAdded ? $0.dateAdded < $1.dateAdded : $0.id < $1.id }
        case .nameAsc:
            // Pre-extract display names once so O(N log N) comparisons avoid repeated dictionary lookups.
            let keyed = matched.map { (item: $0, name: displayName(for: $0)) }
            return keyed.sorted {
                let cmp = $0.name.localizedStandardCompare($1.name)
                return cmp != .orderedSame ? cmp == .orderedAscending : $0.item.id < $1.item.id
            }.map(\.item)
        case .nameDesc:
            let keyed = matched.map { (item: $0, name: displayName(for: $0)) }
            return keyed.sorted {
                let cmp = $0.name.localizedStandardCompare($1.name)
                return cmp != .orderedSame ? cmp == .orderedDescending : $0.item.id < $1.item.id
            }.map(\.item)
        case .custom:
            guard let order = customOrderByView[currentViewKey], !order.isEmpty else {
                return matched.sorted { $0.dateModified != $1.dateModified ? $0.dateModified > $1.dateModified : $0.id < $1.id }
            }
            var rank: [String: Int] = [:]
            rank.reserveCapacity(order.count)
            for (i, id) in order.enumerated() {
                rank[id] = i
            }
            return matched.sorted { a, b in
                switch (rank[a.id], rank[b.id]) {
                case let (ra?, rb?): return ra < rb
                case (nil, _?): return true   // Newly added items appear at the top
                case (_?, nil): return false
                case (nil, nil): return a.dateModified != b.dateModified ? a.dateModified > b.dateModified : a.id < b.id
                }
            }
        }
    }

    func persistPaneWidths() {
        persistUIState()
    }

    var selectedAsset: AssetItem? {
        guard let id = selectedAssetID else { return nil }
        rebuildLookupsIfNeeded()
        return cachedByID[id]
    }

    var lightboxAsset: AssetItem? {
        guard let id = lightboxAssetID else { return nil }
        rebuildLookupsIfNeeded()
        return cachedByID[id]
    }

    var currentViewTitle: String {
        switch selection {
        case .allAssets: return builtInTitle(for: .allAssets)
        case .recent: return builtInTitle(for: .recent)
        case .favorites: return builtInTitle(for: .favorites)
        case .downloads: return "Download Center"
        case .libraryFolder(let folderID):
            return libraryFolder(withID: folderID)?.name ?? "Folder"
        case .device(let deviceID):
            return devices.first(where: { $0.id == deviceID })?.name ?? "Sources"
        case .root(let id):
            if let root = roots.first(where: { $0.id == id }) {
                return displayName(for: root)
            }
            return "Folder"
        case .folder(let url, _):
            return url.lastPathComponent
        }
    }

    var breadcrumbSegments: [BreadcrumbSegment] {
        switch selection {
        case .allAssets:
            return [BreadcrumbSegment(title: "Library", selection: nil), BreadcrumbSegment(title: builtInTitle(for: .allAssets), selection: nil)]
        case .recent:
            return [BreadcrumbSegment(title: "Library", selection: nil), BreadcrumbSegment(title: builtInTitle(for: .recent), selection: nil)]
        case .favorites:
            return [BreadcrumbSegment(title: "Library", selection: nil), BreadcrumbSegment(title: builtInTitle(for: .favorites), selection: nil)]
        case .downloads:
            return [BreadcrumbSegment(title: "Downloads", selection: nil), BreadcrumbSegment(title: "Download Center", selection: nil)]
        case .libraryFolder(let folderID):
            var chain: [LibraryFolder] = []
            var cursor: UUID? = folderID
            var visited = Set<UUID>()
            while let id = cursor, visited.insert(id).inserted, let folder = libraryFolder(withID: id) {
                chain.append(folder)
                cursor = folder.parentID
            }
            chain.reverse()
            guard !chain.isEmpty else {
                return [BreadcrumbSegment(title: "Library", selection: nil), BreadcrumbSegment(title: "Folder", selection: nil)]
            }
            var full: [BreadcrumbSegment] = [BreadcrumbSegment(title: "Library", selection: .allAssets)]
            for (idx, folder) in chain.enumerated() {
                let isLast = idx == chain.count - 1
                full.append(BreadcrumbSegment(title: folder.name, selection: isLast ? nil : .libraryFolder(folder.id)))
            }
            if full.count > 4 {
                return [
                    full[0],
                    BreadcrumbSegment(title: "…", selection: nil),
                    full[full.count - 2],
                    full[full.count - 1]
                ]
            }
            return full
        case .device(let deviceID):
            let name = devices.first(where: { $0.id == deviceID })?.name ?? "Sources"
            return [BreadcrumbSegment(title: "Sources", selection: nil), BreadcrumbSegment(title: name, selection: nil)]
        case .root(let id):
            guard let root = roots.first(where: { $0.id == id }) else {
                return [BreadcrumbSegment(title: "Sources", selection: nil), BreadcrumbSegment(title: "Folder", selection: nil)]
            }
            let devID = effectiveDeviceID(for: root)
            let devName = device(for: root)?.name ?? "Sources"
            return [
                BreadcrumbSegment(title: devName, selection: .device(devID)),
                BreadcrumbSegment(title: displayName(for: root), selection: nil)
            ]
        case .folder(let url, let rootID):
            guard let root = roots.first(where: { $0.id == rootID }) else {
                return [BreadcrumbSegment(title: "Sources", selection: nil), BreadcrumbSegment(title: url.lastPathComponent, selection: nil)]
            }
            let devID = effectiveDeviceID(for: root)
            let devName = device(for: root)?.name ?? "Sources"
            let rootPath = StorageDeviceResolver.normalizePath(root.path)
            let targetPath = StorageDeviceResolver.normalizePath(url.path)

            var full: [BreadcrumbSegment] = [
                BreadcrumbSegment(title: devName, selection: .device(devID)),
                BreadcrumbSegment(title: displayName(for: root), selection: .root(rootID))
            ]

            if targetPath.hasPrefix(rootPath + "/") {
                let relative = String(targetPath.dropFirst(rootPath.count + 1))
                let parts = relative.split(separator: "/").map(String.init)
                var runningURL = URL(fileURLWithPath: rootPath, isDirectory: true)
                for (index, part) in parts.enumerated() {
                    runningURL.appendPathComponent(part, isDirectory: true)
                    let isLast = index == parts.count - 1
                    full.append(BreadcrumbSegment(
                        title: part,
                        selection: isLast ? nil : .folder(runningURL, rootID: rootID)
                    ))
                }
            } else {
                full.append(BreadcrumbSegment(title: url.lastPathComponent, selection: nil))
            }

            if full.count > 4 {
                return [
                    full[0],
                    BreadcrumbSegment(title: "…", selection: nil),
                    full[full.count - 2],
                    full[full.count - 1]
                ]
            }
            return full
        }
    }

    var defaultDownloadFolder: URL? {
        switch selection {
        case .folder(let url, _):
            return url
        case .root(let id):
            return roots.first(where: { $0.id == id })?.url
        case .device(let deviceID):
            let deviceRoots = roots(forDevice: deviceID)
            return deviceRoots.first(where: { isRootAccessible($0) })?.url ?? deviceRoots.first?.url
        default:
            return roots.first(where: { isRootAccessible($0) })?.url
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        }
    }

    func assetCount(for rootID: UUID) -> Int {
        rebuildLookupsIfNeeded()
        return cachedCountByRoot[rootID] ?? 0
    }

    func toggleFavorite(_ item: AssetItem) {
        let path = item.id
        let favTitle = builtInTitle(for: .favorites)
        if favoritePaths.contains(path) {
            favoritePaths.remove(path)
            catalog.saveFavorites(favoritePaths)
            showToast("Removed from \(favTitle)", icon: "star", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                self.favoritePaths.insert(path)
                self.catalog.saveFavorites(self.favoritePaths)
                self.showToast("Restored to \(favTitle)", icon: "star.fill")
            }
        } else {
            favoritePaths.insert(path)
            catalog.saveFavorites(favoritePaths)
            showToast("Added to \(favTitle)", icon: "star.fill")
        }
    }

    func isFavorite(_ item: AssetItem) -> Bool {
        favoritePaths.contains(item.id)
    }

    func addStorageRootViaPanel() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.title = "Choose Local or ZimaOS SMB Folder"
            panel.message = "Select a local folder or a mounted ZimaOS SMB share under /Volumes."
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true

            let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    self?.addStorageRoot(url: url)
                }
            }

            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    func addStorageRoot(url: URL, customName: String? = nil) {
        let normalized = StorageDeviceResolver.normalizePath(url.standardizedFileURL.path)

        // 1. Exact duplicate -> jump to it.
        if let existing = roots.first(where: { StorageDeviceResolver.normalizePath($0.path) == normalized }) {
            let devID = effectiveDeviceID(for: existing)
            if collapsedDeviceIDs.remove(devID) != nil {
                persistSidebarExpansion()
            }
            selection = .root(existing.id)
            return
        }

        // 2. Subfolder of an existing root -> keep the parent as the sole owner and navigate straight to it.
        if let parentRoot = roots.first(where: { StorageDeviceResolver.isPath(normalized, inside: $0.path) }) {
            let devID = effectiveDeviceID(for: parentRoot)
            if collapsedDeviceIDs.remove(devID) != nil {
                persistSidebarExpansion()
            }
            expandedFolderPaths.insert(StorageDeviceResolver.normalizePath(parentRoot.path))
            persistSidebarExpansion()
            selection = .folder(URL(fileURLWithPath: normalized, isDirectory: true), rootID: parentRoot.id)
            showToast("Already inside \(displayName(for: parentRoot))", icon: "folder")
            return
        }

        // 3. Parent of one or more existing roots -> absorb child roots cleanly so no file has two owners.
        let childRoots = roots.filter { StorageDeviceResolver.isPath($0.path, inside: normalized) }
        let name = customName ?? url.lastPathComponent
        let root = StorageRoot(name: name, path: normalized)

        if !childRoots.isEmpty {
            let childIDs = Set(childRoots.map(\.id))
            roots.removeAll { childIDs.contains($0.id) }
            for cid in childIDs {
                subfoldersByRoot.removeValue(forKey: cid)
                scanGenerationByRoot[cid, default: 0] += 1
            }
            // Reassign cached assets from absorbed child roots to the new parent until rescan completes.
            allAssets = allAssets.map { item in
                guard childIDs.contains(item.rootID) else { return item }
                return AssetItem(
                    url: item.url,
                    rootID: root.id,
                    filename: item.filename,
                    fileExtension: item.fileExtension,
                    mediaType: item.mediaType,
                    fileSize: item.fileSize,
                    dateModified: item.dateModified,
                    dateAdded: item.dateAdded,
                    pixelWidth: item.pixelWidth,
                    pixelHeight: item.pixelHeight,
                    durationSeconds: item.durationSeconds,
                    sourceURL: item.sourceURL,
                    sourceTool: item.sourceTool,
                    metadataProbed: item.metadataProbed
                )
            }
            catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
        }

        roots.append(root)
        let devID = effectiveDeviceID(for: root)
        if collapsedDeviceIDs.remove(devID) != nil {
            persistSidebarExpansion()
        }
        persistRoots()
        if !childRoots.isEmpty {
            showToast("Combined into \(displayName(for: root))", icon: "folder.badge.plus")
        }
        // Counts as scanning straight away, so a brand-new empty view shows the loading screen, not "No assets".
        activeScans += 1
        selection = .root(root.id)
        Task {
            await refresh(roots: [root])
            activeScans -= 1
        }
    }

    func removeStorageRoot(_ root: StorageRoot) {
        let previousIndex = roots.firstIndex(where: { $0.id == root.id }) ?? roots.count
        let removedSubfolders = subfoldersByRoot[root.id]
        let removedAssets = allAssets.filter { $0.rootID == root.id }
        let removedDeviceID = effectiveDeviceID(for: root)
        let previousSelection = selection
        let remainingOnSameDevice = roots.filter { $0.id != root.id && effectiveDeviceID(for: $0) == removedDeviceID }
        let shouldResetSelection: Bool
        switch selection {
        case .root(let id) where id == root.id:
            shouldResetSelection = true
        case .folder(_, let rootID) where rootID == root.id:
            shouldResetSelection = true
        case .device(let devID) where devID == removedDeviceID && remainingOnSameDevice.isEmpty:
            shouldResetSelection = true
        default:
            shouldResetSelection = false
        }

        let removedIDs = Set(removedAssets.map(\.id))
        scanGenerationByRoot[root.id, default: 0] += 1
        roots.removeAll { $0.id == root.id }
        subfoldersByRoot.removeValue(forKey: root.id)
        allAssets.removeAll { $0.rootID == root.id }
        if let sel = selectedAssetID, removedIDs.contains(sel) {
            selectedAssetID = nil
        }
        if let lb = lightboxAssetID, removedIDs.contains(lb) {
            endHeroZoomNow()
            lightboxAssetID = nil
        }
        if shouldResetSelection {
            selection = .allAssets
        }
        persistRoots()
        catalog.saveAssets([], forRootIDs: [root.id], subfolders: subfoldersByRoot)
        if previewPrepTask != nil { prepareSmallCopies() }

        let rootLabel = displayName(for: root)
        showToast("Removed \(rootLabel)", icon: "folder.badge.minus", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            let norm = StorageDeviceResolver.normalizePath(root.path)
            let overlaps = self.roots.contains {
                let p = StorageDeviceResolver.normalizePath($0.path)
                return p == norm || StorageDeviceResolver.isPath(norm, inside: p) || StorageDeviceResolver.isPath(p, inside: norm)
            }
            guard !overlaps else { return }
            let insertAt = min(previousIndex, self.roots.count)
            self.roots.insert(root, at: insertAt)
            if let removedSubfolders {
                self.subfoldersByRoot[root.id] = removedSubfolders
            }
            let existingPaths = Set(self.allAssets.map(\.id))
            let dedupedRestored = removedAssets.filter { !existingPaths.contains($0.id) }
            self.allAssets = (self.allAssets + dedupedRestored).sorted { $0.dateModified > $1.dateModified }
            if shouldResetSelection {
                self.selection = previousSelection
            }
            self.persistRoots()
            self.catalog.saveAssets(dedupedRestored, forRootIDs: [root.id], subfolders: self.subfoldersByRoot)
            self.showToast("Restored \(rootLabel)", icon: "folder")
        }
    }

    func revealInFinder(_ item: AssetItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func copyPath(_ item: AssetItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.url.path, forType: .string)
        showToast("Copied path", icon: "doc.on.doc")
    }

    func trashItem(_ item: AssetItem) {
        do {
            var trashedURL: NSURL?
            try FileManager.default.trashItem(at: item.url, resultingItemURL: &trashedURL)
            // Bump scan generation so an in-flight scan cannot resurrect the trashed item.
            scanGenerationByRoot[item.rootID, default: 0] += 1
            allAssets.removeAll { $0.id == item.id }
            let wasFavorite = favoritePaths.remove(item.url.path) != nil
            if wasFavorite {
                catalog.saveFavorites(favoritePaths)
            }
            var removedFromFolderIDs: [UUID] = []
            for idx in libraryFolders.indices {
                if libraryFolders[idx].assetPaths.contains(item.url.path) {
                    removedFromFolderIDs.append(libraryFolders[idx].id)
                    libraryFolders[idx].assetPaths.removeAll { $0 == item.url.path }
                }
            }
            if !removedFromFolderIDs.isEmpty { persistLibrarySidebar() }
            catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
            if selectedAssetID == item.id { selectedAssetID = nil }
            if lightboxAssetID == item.id {
                endHeroZoomNow()
                lightboxAssetID = nil
            }

            let originalURL = item.url
            if let movedTo = trashedURL as URL? {
                showToast("Moved \(item.filename) to Trash", icon: "trash", undoLabel: "Undo") { [weak self] in
                    guard let self else { return }
                    do {
                        try FileManager.default.moveItem(at: movedTo, to: originalURL)
                        guard self.roots.contains(where: { $0.id == item.rootID }) else {
                            self.showToast("Restored \(item.filename) to disk", icon: "arrow.uturn.backward")
                            return
                        }
                        self.scanGenerationByRoot[item.rootID, default: 0] += 1
                        if !self.allAssets.contains(where: { $0.id == item.id }) {
                            self.allAssets.append(item)
                            self.allAssets.sort { $0.dateModified != $1.dateModified ? $0.dateModified > $1.dateModified : $0.id < $1.id }
                        }
                        if wasFavorite {
                            self.favoritePaths.insert(originalURL.path)
                            self.catalog.saveFavorites(self.favoritePaths)
                        }
                        if !removedFromFolderIDs.isEmpty {
                            for id in removedFromFolderIDs {
                                if let idx = self.libraryFolders.firstIndex(where: { $0.id == id }),
                                   !self.libraryFolders[idx].assetPaths.contains(originalURL.path) {
                                    self.libraryFolders[idx].assetPaths.append(originalURL.path)
                                }
                            }
                            self.persistLibrarySidebar()
                        }
                        self.catalog.replaceAllAssets(self.allAssets, subfolders: self.subfoldersByRoot)
                        self.selectedAssetID = item.id
                        self.showToast("Restored \(item.filename)", icon: "arrow.uturn.backward")
                    } catch {
                        self.showToast("Couldn't restore file", icon: "exclamationmark.triangle", isError: true)
                    }
                }
            } else {
                showToast("Moved \(item.filename) to Trash", icon: "trash")
            }
        } catch {
            showToast("Couldn't move to Trash", icon: "exclamationmark.triangle", isError: true)
        }
    }

    func stepGridSelection(_ direction: GridNavDirection) {
        let list = filteredAssets
        guard !list.isEmpty else { return }

        guard let currentID = selectedAssetID,
              let idx = list.firstIndex(where: { $0.id == currentID }) else {
            selectedAssetID = list[0].id
            keyboardNavTrigger += 1
            return
        }

        // Reuse cached grid frames when current width/layout matches so arrow-key navigation in big folders is instant.
        let frames: [CGRect]
        if let cached = drag.cachedLayout,
           cached.key.listVersion == listVersion,
           cached.key.mode == viewMode,
           cached.key.columns == renderedGridColumns,
           abs(cached.key.width - gridLayoutWidth) < 0.5,
           cached.key.columnMemoryVersion == (viewMode == .masonry ? columnMemoryVersion : 0),
           cached.key.mosaicRolesVersion == (viewMode == .mosaic ? mosaicRolesVersion : 0),
           cached.result.frames.count == list.count {
            frames = cached.result.frames
        } else {
            frames = AssetGalleryLayout.computeFrames(
                containerWidth: gridLayoutWidth,
                columns: renderedGridColumns,
                spacing: 14,
                mode: viewMode,
                aspectRatios: list.map(\.aspectRatio),
                pixelSizes: list.map(\.pixelSize),
                sizeSeeds: list.map(\.layoutSeed),
                sizeRoles: mosaicRoleOverrides(for: list),
                columnHints: columnHints(for: list, columns: renderedGridColumns),
                count: list.count
            ).frames
        }
        guard idx < frames.count else { return }

        let current = frames[idx]
        let indexed = Array(frames.enumerated())
        let target: Int

        // Justified and Mosaic tiles have no columns, so there are no clean columns to follow: left/right step
        // through the reading order, up/down go to the nearest tile under or over the card's centre.
        if viewMode.wholePictures {
            switch direction {
            case .right: target = min(idx + 1, list.count - 1)
            case .left: target = max(idx - 1, 0)
            case .down:
                target = indexed
                    .filter { $0.element.minY >= current.maxY - 1 && $0.element.minX <= current.midX && $0.element.maxX >= current.midX }
                    .min(by: { $0.element.minY < $1.element.minY })?
                    .offset ?? idx
            case .up:
                target = indexed
                    .filter { $0.element.maxY <= current.minY + 1 && $0.element.minX <= current.midX && $0.element.maxX >= current.midX }
                    .max(by: { $0.element.maxY < $1.element.maxY })?
                    .offset ?? idx
            }
            if target != idx {
                hoverFrozenAt = NSEvent.mouseLocation
                selectedAssetID = list[target].id
                keyboardNavTrigger += 1
            }
            return
        }

        switch direction {
        case .down:
            // Literally the next tile directly below in the exact same column
            target = indexed
                .filter { abs($0.element.minX - current.minX) < 1 && $0.element.minY > current.minY + 1 }
                .min(by: { $0.element.minY < $1.element.minY })?
                .offset ?? idx

        case .up:
            // Literally the previous tile directly above in the exact same column
            target = indexed
                .filter { abs($0.element.minX - current.minX) < 1 && $0.element.minY < current.minY - 1 }
                .max(by: { $0.element.minY < $1.element.minY })?
                .offset ?? idx

        case .right:
            let toRight = indexed.filter { $0.element.minX > current.minX + 1 }
            if let nearestColX = toRight.map(\.element.minX).min() {
                target = toRight
                    .filter { abs($0.element.minX - nearestColX) < 1 }
                    .min(by: { abs($0.element.midY - current.midY) < abs($1.element.midY - current.midY) })?
                    .offset ?? idx
            } else if let leftmostX = frames.map(\.minX).min() {
                // Wrap from rightmost column to the next tile down in the leftmost column
                target = indexed
                    .filter { abs($0.element.minX - leftmostX) < 1 && $0.element.midY > current.midY }
                    .min(by: { $0.element.midY < $1.element.midY })?
                    .offset ?? idx
            } else {
                target = idx
            }

        case .left:
            let toLeft = indexed.filter { $0.element.minX < current.minX - 1 }
            if let nearestColX = toLeft.map(\.element.minX).max() {
                target = toLeft
                    .filter { abs($0.element.minX - nearestColX) < 1 }
                    .min(by: { abs($0.element.midY - current.midY) < abs($1.element.midY - current.midY) })?
                    .offset ?? idx
            } else if let rightmostX = frames.map(\.minX).max() {
                // Wrap from leftmost column to the previous tile up in the rightmost column
                target = indexed
                    .filter { abs($0.element.minX - rightmostX) < 1 && $0.element.midY < current.midY }
                    .max(by: { $0.element.midY < $1.element.midY })?
                    .offset ?? idx
            } else {
                target = idx
            }
        }

        if target != idx {
            hoverFrozenAt = NSEvent.mouseLocation
            selectedAssetID = list[target].id
            keyboardNavTrigger += 1
        }
    }

    func stepLightbox(by offset: Int) {
        endHeroZoomNow()
        let list = filteredAssets
        guard let currentID = lightboxAssetID else { return }
        if let idx = list.firstIndex(where: { $0.id == currentID }) {
            let next = idx + offset
            guard list.indices.contains(next) else { return }
            lightboxAssetID = list[next].id
            selectedAssetID = list[next].id
        } else if let fallback = offset >= 0 ? list.first : list.last {
            // Viewed asset was filtered out (e.g., unfavorited inside Favorites): step cleanly to the next available item.
            lightboxAssetID = fallback.id
            selectedAssetID = fallback.id
        } else {
            lightboxAssetID = nil
        }
    }

    func refreshAll() async {
        await remapRemountedVolumesAsync()
        await refresh(roots: roots)
    }

    /// Re-checks the drive that holds `url` (after a download or a saved crop). Folders outside every
    /// added drive aren't in the library, so nothing is scanned.
    func refresh(containing url: URL) async {
        let path = StorageDeviceResolver.normalizePath(url.standardizedFileURL.path)
        guard let root = roots.first(where: {
            let rootPath = StorageDeviceResolver.normalizePath($0.path)
            return path == rootPath || StorageDeviceResolver.isPath(path, inside: rootPath)
        }) else { return }
        await refresh(roots: [root])
    }

    /// Scans only `targets`, keeping every other drive's pictures as they are, then makes small copies
    /// ahead of time for any new pictures. Per-root generation tokens prevent an older scan from ever
    /// replacing a newer scan's results, and the final merge happens *after* preview preparation so edits
    /// made during the wait are never wiped out.
    func refresh(roots targets: [StorageRoot]) async {
        guard !targets.isEmpty else { return }
        activeScans += 1
        defer { activeScans -= 1 }
        scanToken += 1
        let token = scanToken
        scanProgress = ScanProgress(phase: .finding, done: 0, total: 0)

        var expectedGenerations: [UUID: Int] = [:]
        for root in targets {
            let gen = (scanGenerationByRoot[root.id] ?? 0) + 1
            scanGenerationByRoot[root.id] = gen
            expectedGenerations[root.id] = gen
        }

        let targetIDs = Set(targets.map(\.id))
        let existingAssets = allAssets.filter { targetIDs.contains($0.rootID) }
        let existingSubfolders = subfoldersByRoot.filter { targetIDs.contains($0.key) }
        let wasEmpty = filteredAssets.isEmpty

        let reporter = ScanReporter { [weak self] progress in
            Task { @MainActor in
                guard let self, self.scanToken == token else { return }
                self.scanProgress = progress
            }
        }
        let scanned = await Task.detached(priority: .userInitiated) {
            await LibraryScanner.scanRoots(
                targets,
                existingAssets: existingAssets,
                existingSubfolders: existingSubfolders,
                reporter: reporter
            )
        }.value

        // If the user is waiting on the loading screen (empty view), prepare missing small previews
        // before revealing the grid (keeping the first 24 hot in RAM and saving the rest to SSD).
        if wasEmpty {
            let previewMerged = computeFreshMerge(
                scannedAssets: scanned.assets,
                expectedGenerations: expectedGenerations
            ).merged
            let ordered = filterAndSort(previewMerged)
            let firstScreenIDs = Set(ordered.prefix(24).map(\.id))
            let size = ThumbnailCache.smallTier
            let missing = await Task.detached(priority: .userInitiated) {
                let existingFiles = ThumbnailCache.shared.savedDiskFilenames()
                return ordered.filter { !ThumbnailCache.shared.hasSavedCopy(for: $0, size: size, in: existingFiles) }
            }.value

            if !missing.isEmpty {
                if scanToken == token {
                    scanProgress = ScanProgress(phase: .preparing, done: 0, total: missing.count)
                }
                var done = 0
                await withTaskGroup(of: Void.self) { group in
                    var next = 0
                    for _ in 0..<min(3, missing.count) {
                        let item = missing[next]; next += 1
                        let keepInRAM = firstScreenIDs.contains(item.id)
                        group.addTask {
                            if keepInRAM {
                                _ = await ThumbnailCache.shared.thumbnail(
                                    for: item,
                                    maxPixelSize: CGFloat(size),
                                    lane: .grid
                                )
                            } else {
                                await ThumbnailCache.shared.prepareSavedCopy(
                                    for: item,
                                    size: size,
                                    lane: .grid
                                )
                            }
                        }
                    }
                    while await group.next() != nil {
                        done += 1
                        if self.scanToken == token && (done % 3 == 0 || done == missing.count) {
                            self.scanProgress = ScanProgress(phase: .preparing, done: done, total: missing.count)
                        }
                        if next < missing.count {
                            let item = missing[next]; next += 1
                            let keepInRAM = firstScreenIDs.contains(item.id)
                            group.addTask {
                                if keepInRAM {
                                    _ = await ThumbnailCache.shared.thumbnail(
                                        for: item,
                                        maxPixelSize: CGFloat(size),
                                        lane: .grid
                                    )
                                } else {
                                    await ThumbnailCache.shared.prepareSavedCopy(
                                        for: item,
                                        size: size,
                                        lane: .grid
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // Compute the final merge *after* all awaits against current live state, accepting only roots
        // whose scan generation is still the newest.
        let result = computeFreshMerge(
            scannedAssets: scanned.assets,
            expectedGenerations: expectedGenerations
        )
        for (id, online) in scanned.reachability where result.acceptedRootIDs.contains(id) {
            if rootReachability[id] != online {
                rootReachability[id] = online
            }
        }
        let freshDevices = scanned.resolvedDevices.filter { result.acceptedRootIDs.contains($0.key) }
        applyResolvedDevices(freshDevices)

        var didAssetsChange = false
        if !result.acceptedRootIDs.isEmpty {
            let assetsChanged = allAssets != result.merged
            didAssetsChange = assetsChanged
            var subfoldersChanged = false
            for id in result.acceptedRootIDs {
                let nextFolders = scanned.subfolders[id] ?? []
                if subfoldersByRoot[id] != nextFolders {
                    subfoldersByRoot[id] = nextFolders
                    subfoldersChanged = true
                }
            }
            if assetsChanged {
                allAssets = result.merged
            }
            // Skip full UI rebuild and SQLite rewrite when a background refresh found zero changes.
            if assetsChanged || subfoldersChanged {
                catalog.saveAssets(result.freshAssets, forRootIDs: result.acceptedRootIDs, subfolders: subfoldersByRoot)
            }
        }
        if scanToken == token { scanProgress = nil }
        if wasEmpty, !filteredAssets.isEmpty { gridRevealToken += 1 }
        prepareSmallCopies()
        if didAssetsChange || microWarmTask == nil {
            warmMicroThumbnails()
        }
    }

    private func computeFreshMerge(
        scannedAssets: [AssetItem],
        expectedGenerations: [UUID: Int]
    ) -> (acceptedRootIDs: Set<UUID>, freshAssets: [AssetItem], merged: [AssetItem]) {
        let liveRootIDs = Set(roots.map(\.id))
        let acceptedRootIDs = Set(expectedGenerations.compactMap { id, gen -> UUID? in
            guard liveRootIDs.contains(id), scanGenerationByRoot[id] == gen else { return nil }
            return id
        })
        let kept = allAssets.filter { liveRootIDs.contains($0.rootID) && !acceptedRootIDs.contains($0.rootID) }
        var seen = Set(kept.map(\.id))
        let fresh = scannedAssets.filter { acceptedRootIDs.contains($0.rootID) && seen.insert($0.id).inserted }
        let merged = (kept + fresh).sorted { $0.dateModified > $1.dateModified }
        return (acceptedRootIDs, fresh, merged)
    }

    /// Makes the small copy of every picture that doesn't have one saved yet, in the background, so
    /// browsing is instant afterwards (what Photos and Lightroom do on import). Runs again after each scan;
    /// pictures that already have a copy are skipped, so each copy is only ever made once.
    /// Warms ~112px micro-thumbnails into RAM for the entire library (current view first), reading
    /// solely from local SSD caches so rapid scrollbar drags never hit a wall of placeholders.
    private func warmMicroThumbnails() {
        microWarmTask?.cancel()
        var seen = Set<String>()
        seen.reserveCapacity(allAssets.count)
        var ordered: [AssetItem] = []
        ordered.reserveCapacity(allAssets.count)
        for item in filteredAssets where seen.insert(item.id).inserted {
            ordered.append(item)
        }
        for item in allAssets where seen.insert(item.id).inserted {
            ordered.append(item)
        }
        let batch = ordered
        guard !batch.isEmpty else { return }
        microWarmTask = Task.detached(priority: .userInitiated) {
            await ThumbnailCache.shared.warmMicroThumbnails(for: batch)
        }
    }

    private func prepareSmallCopies() {
        previewPrepTask?.cancel()
        let reachable = Set(roots.filter { isRootAccessible($0) }.map(\.id))
        // Prioritize the currently visible folder's order first so browsing it finishes preparing fastest.
        let visibleOrdered = filteredAssets.filter { reachable.contains($0.rootID) }
        var seen = Set<String>()
        seen.reserveCapacity(allAssets.count)
        var items: [AssetItem] = []
        items.reserveCapacity(allAssets.count)
        for item in visibleOrdered where seen.insert(item.id).inserted {
            items.append(item)
        }
        for item in allAssets where reachable.contains(item.rootID) && seen.insert(item.id).inserted {
            items.append(item)
        }
        let prepItems = items
        let size = ThumbnailCache.smallTier
        previewPrepTask = Task { [weak self] in
            let missing = await Task.detached(priority: .utility) {
                let existingFiles = ThumbnailCache.shared.savedDiskFilenames()
                return prepItems.filter { !ThumbnailCache.shared.hasSavedCopy(for: $0, size: size, in: existingFiles) }
            }.value
            guard let self, !Task.isCancelled else { return }
            guard !missing.isEmpty else {
                self.previewPrep = nil
                return
            }
            self.previewPrep = PreviewPrepProgress(done: 0, total: missing.count)
            var done = 0
            await withTaskGroup(of: Void.self) { group in
                var next = 0
                for _ in 0..<min(4, missing.count) {
                    let item = missing[next]; next += 1
                    group.addTask { await ThumbnailCache.shared.prepareSavedCopy(for: item, size: size) }
                }
                while await group.next() != nil {
                    if Task.isCancelled { group.cancelAll(); break }
                    done += 1
                    if done % 5 == 0 || done == missing.count {
                        self.previewPrep = PreviewPrepProgress(done: done, total: missing.count)
                    }
                    if next < missing.count {
                        let item = missing[next]; next += 1
                        group.addTask { await ThumbnailCache.shared.prepareSavedCopy(for: item, size: size) }
                    }
                }
            }
            if !Task.isCancelled { self.previewPrep = nil }
        }
    }

    // MARK: - Persistence & Volume Monitoring

    private func loadPersistedState() {
        let snap = catalog.loadSnapshot()

        if !snap.roots.isEmpty {
            self.roots = snap.roots
        } else if let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
            self.roots = [StorageRoot(name: "Pictures", path: pictures.path, kind: .local)]
            persistRoots()
        }

        self.favoritePaths = snap.favorites
        self.customDeviceNames = snap.uiState.customDeviceNames
        self.collapsedDeviceIDs = Set(snap.uiState.collapsedDeviceIDs)
        self.expandedFolderPaths = Set(snap.uiState.expandedFolderPaths)
        self.expandedLibraryFolderIDs = Set(snap.uiState.expandedLibraryFolderIDs.compactMap(UUID.init(uuidString:)))

        if let savedSort = AssetSortOrder(rawValue: snap.uiState.sortOrder) {
            self.sortOrder = savedSort
        }
        if snap.uiState.sidebarWidth >= 190 && snap.uiState.sidebarWidth <= 400 {
            self.sidebarWidth = CGFloat(snap.uiState.sidebarWidth)
        }
        if snap.uiState.inspectorWidth >= 240 && snap.uiState.inspectorWidth <= 460 {
            self.inspectorWidth = CGFloat(snap.uiState.inspectorWidth)
        }

        self.customOrderByView = snap.customOrderByView
        self.columnMemory = snap.columnMemory
        self.mosaicRoles = snap.mosaicRoles
        self.viewSettings = snap.viewSettings
        self.boardStamps = snap.boardStamps
        // Restore logical clock from persisted stamps so a Mac whose wall clock runs behind another Mac
        // never produces older timestamps after a restart and gets its own edits reverted 4s later.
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
        var seenAssetPaths = Set<String>()
        self.allAssets = snap.assets.filter { validRootIDs.contains($0.rootID) && seenAssetPaths.insert($0.id).inserted }
        self.subfoldersByRoot = snap.subfolders.filter { validRootIDs.contains($0.key) }

        deduplicateOverlappingRoots()
    }

    /// Cleans up any legacy overlapping roots (parent + child both saved), keeping the outermost parent.
    private func deduplicateOverlappingRoots() {
        var kept: [StorageRoot] = []
        var absorbedChildIDs = Set<UUID>()
        var remapToParent: [UUID: UUID] = [:]

        // Sort shortest path first so parents are always visited before children.
        let sorted = roots.sorted { StorageDeviceResolver.normalizePath($0.path).count < StorageDeviceResolver.normalizePath($1.path).count }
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
        allAssets = allAssets.compactMap { item in
            guard seen.insert(item.id).inserted else { return nil }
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
                sourceURL: item.sourceURL,
                sourceTool: item.sourceTool,
                metadataProbed: item.metadataProbed
            )
        }
        persistRoots()
        catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
    }

    /// If macOS remounted a NAS share or external drive under a new `/Volumes/<Name>-1` path, match it
    /// by its stable `volumeUUID` off the main thread and rebase the root and all saved paths cleanly.
    private func remapRemountedVolumesAsync() async {
        let snapshotRoots = roots
        let probe = await Task.detached(priority: .userInitiated) { () -> (reachability: [UUID: Bool], remaps: [(rootID: UUID, oldRootPath: String, newRootPath: String)]) in
            var reachability: [UUID: Bool] = [:]
            var remaps: [(rootID: UUID, oldRootPath: String, newRootPath: String)] = []
            for root in snapshotRoots {
                let accessible = root.isAccessible
                reachability[root.id] = accessible
                guard !accessible,
                      let uuid = root.volumeUUID, !uuid.isEmpty,
                      let oldVol = StorageDeviceResolver.volumeComponent(from: root.path),
                      let liveMount = StorageDeviceResolver.mountURL(forVolumeUUID: uuid) else { continue }
                let oldVolPrefix = "/Volumes/\(oldVol)"
                let newVolPrefix = StorageDeviceResolver.normalizePath(liveMount.path)
                guard oldVolPrefix != newVolPrefix, root.path.hasPrefix(oldVolPrefix) else { continue }
                let candidatePath = newVolPrefix + String(root.path.dropFirst(oldVolPrefix.count))
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDir), isDir.boolValue else { continue }
                reachability[root.id] = true
                remaps.append((
                    rootID: root.id,
                    oldRootPath: StorageDeviceResolver.normalizePath(root.path),
                    newRootPath: StorageDeviceResolver.normalizePath(candidatePath)
                ))
            }
            return (reachability, remaps)
        }.value

        for (id, online) in probe.reachability {
            if rootReachability[id] != online {
                rootReachability[id] = online
            }
        }
        guard !probe.remaps.isEmpty else { return }

        var remaps: [(oldPrefix: String, newPrefix: String)] = []
        var changedRoots = false
        for r in probe.remaps {
            if let idx = roots.firstIndex(where: { $0.id == r.rootID }) {
                roots[idx].path = r.newRootPath
                scanGenerationByRoot[r.rootID, default: 0] += 1
                remaps.append((r.oldRootPath, r.newRootPath))
                changedRoots = true
            }
        }
        guard changedRoots, !remaps.isEmpty else { return }
        applyVolumeRemaps(remaps)
    }

    /// Rebases every path-keyed store safely after a volume remount (`/Volumes/Media` <-> `/Volumes/Media-1`),
    /// resolving duplicate keys without trapping and updating subfolders, view settings, layout memory, and selection.
    func applyVolumeRemaps(_ remaps: [(oldPrefix: String, newPrefix: String)]) {
        guard !remaps.isEmpty else { return }
        func rebase(_ path: String) -> String {
            for (oldP, newP) in remaps {
                if path == oldP { return newP }
                if path.hasPrefix(oldP + "/") {
                    return newP + String(path.dropFirst(oldP.count))
                }
            }
            return path
        }
        func rebaseViewKey(_ key: String) -> String {
            key.hasPrefix("folder:") ? "folder:" + rebase(String(key.dropFirst(7))) : key
        }
        func rebaseFolderNodes(_ nodes: [FolderNode]) -> [FolderNode] {
            nodes.map { node in
                FolderNode(
                    name: node.name,
                    url: URL(fileURLWithPath: rebase(node.url.path), isDirectory: true),
                    rootID: node.rootID,
                    itemCount: node.itemCount,
                    children: rebaseFolderNodes(node.children)
                )
            }
        }

        allAssets = allAssets.map { item in
            let newPath = rebase(item.url.path)
            guard newPath != item.url.path else { return item }
            return AssetItem(
                url: URL(fileURLWithPath: newPath),
                rootID: item.rootID,
                filename: item.filename,
                fileExtension: item.fileExtension,
                mediaType: item.mediaType,
                fileSize: item.fileSize,
                dateModified: item.dateModified,
                dateAdded: item.dateAdded,
                pixelWidth: item.pixelWidth,
                pixelHeight: item.pixelHeight,
                durationSeconds: item.durationSeconds,
                sourceURL: item.sourceURL,
                sourceTool: item.sourceTool,
                metadataProbed: item.metadataProbed
            )
        }
        subfoldersByRoot = subfoldersByRoot.mapValues(rebaseFolderNodes)
        favoritePaths = Set(favoritePaths.map(rebase))
        for idx in libraryFolders.indices {
            libraryFolders[idx].assetPaths = libraryFolders[idx].assetPaths.map(rebase)
        }
        customOrderByView = Dictionary(
            customOrderByView.map { (rebaseViewKey($0.key), $0.value.map(rebase)) },
            uniquingKeysWith: { existing, incoming in existing.count >= incoming.count ? existing : incoming }
        )
        customNamesByPath = Dictionary(
            customNamesByPath.map { (rebase($0.key), $0.value) },
            uniquingKeysWith: { existing, _ in existing }
        )
        columnMemory = Dictionary(
            columnMemory.map { k, map in
                let nk: String
                if let sep = k.lastIndex(of: "|") {
                    nk = rebaseViewKey(String(k[..<sep])) + String(k[sep...])
                } else {
                    nk = rebaseViewKey(k)
                }
                let nmap = Dictionary(map.map { (rebase($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
                return (nk, nmap)
            },
            uniquingKeysWith: { a, b in a.merging(b) { cur, _ in cur } }
        )
        mosaicRoles = Dictionary(
            mosaicRoles.map { k, map in
                let nmap = Dictionary(map.map { (rebase($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
                return (rebaseViewKey(k), nmap)
            },
            uniquingKeysWith: { a, b in a.merging(b) { cur, _ in cur } }
        )
        viewSettings = Dictionary(
            viewSettings.map { (rebaseViewKey($0.key), $0.value) },
            uniquingKeysWith: { a, _ in a }
        )
        boardStamps = Dictionary(
            boardStamps.map { (rebaseViewKey($0.key), $0.value) },
            uniquingKeysWith: { a, b in a.merging(b) { $0.at >= $1.at ? $0 : $1 } }
        )
        expandedFolderPaths = Set(expandedFolderPaths.map(rebase))
        if case .folder(let url, let rootID) = selection {
            let np = rebase(url.path)
            if np != url.path {
                selection = .folder(URL(fileURLWithPath: np, isDirectory: true), rootID: rootID)
            }
        }
        if let sel = selectedAssetID { selectedAssetID = rebase(sel) }
        if let lb = lightboxAssetID { lightboxAssetID = rebase(lb) }

        persistRoots()
        catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
        catalog.saveFavorites(favoritePaths)
        persistLibrarySidebar()
        persistCustomOrder()
        persistCustomNames()
        persistColumnMemory()
        persistMosaicRoles()
        persistViewSettings()
        persistBoardStamps()
        persistUIState()
    }

    /// Flushes debounced saves and waits for pending SQLite transactions before app termination.
    func flushPendingWrites() {
        orderSaveTask?.cancel()
        orderSaveTask = nil
        catalog.saveCustomOrder(customOrderByView)
        catalog.flush()
    }

    private func persistRoots() {
        catalog.saveRoots(roots)
    }

    private func setupVolumeMonitoring() {
        let nc = NSWorkspace.shared.notificationCenter
        let mountObs = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll() }
        }
        let unmountObs = nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll() }
        }
        volumeObservers = [mountObs, unmountObs]
    }
}
