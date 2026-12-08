import AppKit
import AVFoundation
import Foundation
import ImageIO
import Observation

enum GridNavDirection {
    case left, right, up, down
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
    var roots: [StorageRoot] = []
    var subfoldersByRoot: [UUID: [FolderNode]] = [:]
    var allAssets: [AssetItem] = []
    var favoritePaths: Set<String> = []
    var selection: SidebarSelection = .allAssets
    var viewMode: GridViewMode = .masonry
    var sortOrder: AssetSortOrder = .dateNewest {
        didSet {
            UserDefaults.standard.set(sortOrder.rawValue, forKey: sortOrderDefaultsKey)
        }
    }
    var sidebarWidth: CGFloat = 240
    var inspectorWidth: CGFloat = 296
    var searchQuery: String = ""
    var selectedAssetID: String?
    var lightboxAssetID: String?
    var isSidebarVisible: Bool = true
    var isInspectorVisible: Bool = false
    var isScanning: Bool = false
    var focusSearchTrigger: Int = 0
    var pendingSearchFocus: Bool = false
    var keyboardNavTrigger: Int = 0
    var gridLayoutWidth: CGFloat = 1000
    var renderedGridColumns: Int = 4
    /// Shared so the lifted tile can be drawn at window level (above sidebar/inspector), not clipped by the grid.
    let drag = GridDragController()
    var lastSelectionPreservingTap: TimeInterval = 0
    var renamingAsset: AssetItem?
    var customOrderByView: [String: [String]] = [:]
    /// Masonry columns that stay put in Custom order: "viewKey|columnCount" -> asset ID -> column.
    var masonryColumnsByKey: [String: [String: Int]] = [:]
    var customNamesByPath: [String: String] = [:]
    var activeToast: ToastNotice?
    private var orderSaveTask: Task<Void, Never>?
    private var toastUndoAction: (@MainActor () -> Void)?
    private var toastDismissTask: Task<Void, Never>?
    /// Discrete thumbnail size step (1 = 8 columns smallest ... 7 = 2 columns largest).
    var gridSizeStep: Double = 5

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

    private let rootsDefaultsKey = "AssetManager.StorageRoots.v1"
    private let favoritesDefaultsKey = "AssetManager.Favorites.v1"
    private let sortOrderDefaultsKey = "AssetManager.SortOrder.v1"
    private let sidebarWidthDefaultsKey = "AssetManager.SidebarWidth.v1"
    private let inspectorWidthDefaultsKey = "AssetManager.InspectorWidth.v1"
    private var volumeObservers: [NSObjectProtocol] = []
    private let indexFileURL: URL
    private let customOrderFileURL: URL
    private let customNamesFileURL: URL
    private let masonryColumnsFileURL: URL
    private var masonrySaveTask: Task<Void, Never>?

    private struct PersistedIndex: Codable, Sendable {
        let assets: [AssetItem]
        let subfolders: [UUID: [FolderNode]]
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AssetManager", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.indexFileURL = dir.appendingPathComponent("library_index.json")
        self.customOrderFileURL = dir.appendingPathComponent("custom_order.json")
        self.customNamesFileURL = dir.appendingPathComponent("custom_names.json")
        self.masonryColumnsFileURL = dir.appendingPathComponent("masonry_columns.json")

        loadPersistedState()
        loadCachedIndex()
        setupVolumeMonitoring()
        Task { await refreshAll() }
    }

    var currentViewKey: String {
        switch selection {
        case .allAssets: return "all"
        case .recent: return "recent"
        case .favorites: return "favorites"
        case .downloads: return "downloads"
        case .root(let id): return "root:\(id.uuidString)"
        case .folder(let url, _): return "folder:\(url.path)"
        }
    }

    func displayName(for item: AssetItem) -> String {
        customNamesByPath[item.url.path] ?? item.filename
    }

    func isVirtualName(for item: AssetItem) -> Bool {
        customNamesByPath[item.url.path] != nil
    }

    /// Switches to Custom order if needed and returns the full saved order with every visible tile in it.
    private func prepareCustomOrder(visibleIDs: [String]) -> [String] {
        let key = currentViewKey
        if sortOrder != .custom {
            customOrderByView[key] = visibleIDs
            sortOrder = .custom
        }
        var order = customOrderByView[key] ?? visibleIDs
        let existingSet = Set(order)
        let missing = visibleIDs.filter { !existingSet.contains($0) }
        if !missing.isEmpty {
            order = missing + order
        }
        return order
    }

    private func masonryColumnKey(columns: Int) -> String {
        "\(currentViewKey)|\(columns)"
    }

    /// The remembered Masonry column of each item (-1 = shortest column), or nil when columns aren't pinned:
    /// only in Masonry + Custom order, after the first drag in this view at this column count.
    func masonryAssignment(for items: [AssetItem], columns: Int) -> [Int]? {
        guard viewMode == .masonry, sortOrder == .custom,
              let map = masonryColumnsByKey[masonryColumnKey(columns: columns)], !map.isEmpty else { return nil }
        return items.map { map[$0.id] ?? -1 }
    }

    /// Masonry drop: the tile goes into `column`, just above `beforeID` (or at the bottom of that column).
    /// Every other tile keeps its column, so only the two affected columns shift.
    func moveAssetInMasonry(
        id draggedID: String,
        toColumn column: Int,
        beforeID: String?,
        columns: Int,
        visibleIDs: [String],
        visibleColumns: [Int]
    ) {
        guard visibleIDs.contains(draggedID), visibleIDs.count == visibleColumns.count else { return }
        var order = prepareCustomOrder(visibleIDs: visibleIDs)
        guard let fromIdx = order.firstIndex(of: draggedID) else { return }
        order.remove(at: fromIdx)

        let insertAt: Int
        if let beforeID, let b = order.firstIndex(of: beforeID) {
            insertAt = b
        } else if let last = Array(zip(visibleIDs, visibleColumns)).last(where: { $0.1 == column && $0.0 != draggedID })?.0,
                  let l = order.firstIndex(of: last) {
            insertAt = l + 1
        } else {
            insertAt = order.count
        }
        order.insert(draggedID, at: insertAt)
        customOrderByView[currentViewKey] = order

        let key = masonryColumnKey(columns: columns)
        var map = masonryColumnsByKey[key] ?? [:]
        for (id, col) in zip(visibleIDs, visibleColumns) { map[id] = col }
        map[draggedID] = column
        masonryColumnsByKey[key] = map

        persistCustomOrder()
        persistMasonryColumns()
    }

    func moveAsset(id draggedID: String, toIndex targetIndex: Int, visibleIDs: [String]? = nil) {
        let currentVisibleIDs = visibleIDs ?? filteredAssets.map(\.id)
        guard currentVisibleIDs.contains(draggedID), !currentVisibleIDs.isEmpty else { return }

        var order = prepareCustomOrder(visibleIDs: currentVisibleIDs)

        let clampedVisibleIdx = min(max(0, targetIndex), currentVisibleIDs.count - 1)
        let targetVisibleID = currentVisibleIDs[clampedVisibleIdx]
        guard draggedID != targetVisibleID,
              let fromIdx = order.firstIndex(of: draggedID),
              let toIdx = order.firstIndex(of: targetVisibleID) else { return }

        order.remove(at: fromIdx)
        order.insert(draggedID, at: toIdx)
        customOrderByView[currentViewKey] = order
        persistCustomOrder()
    }

    func renameAsset(_ item: AssetItem, to rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let ext = item.url.pathExtension
        let finalName: String
        if !ext.isEmpty && !trimmed.lowercased().hasSuffix(".\(ext.lowercased())") {
            finalName = "\(trimmed).\(ext)"
        } else {
            finalName = trimmed
        }

        let oldDisplay = displayName(for: item)
        guard finalName != oldDisplay else { return }

        let isSMB = item.url.path.hasPrefix("/Volumes/")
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
            if FileManager.default.fileExists(atPath: newURL.path) {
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
                sourceTool: old.sourceTool
            )
        }
        if favoritePaths.remove(oldPath) != nil {
            favoritePaths.insert(newPath)
            UserDefaults.standard.set(Array(favoritePaths), forKey: favoritesDefaultsKey)
        }
        for (viewKey, list) in customOrderByView {
            if list.contains(oldPath) {
                customOrderByView[viewKey] = list.map { $0 == oldPath ? newPath : $0 }
            }
        }
        persistCustomOrder()
        var remappedColumns = false
        for (key, map) in masonryColumnsByKey {
            if let col = map[oldPath] {
                var m = map
                m[oldPath] = nil
                m[newPath] = col
                masonryColumnsByKey[key] = m
                remappedColumns = true
            }
        }
        if remappedColumns { persistMasonryColumns() }
        if selectedAssetID == oldPath { selectedAssetID = newPath }
        if lightboxAssetID == oldPath { lightboxAssetID = newPath }
    }

    private func persistCustomOrder() {
        orderSaveTask?.cancel()
        let snapshot = customOrderByView
        let target = customOrderFileURL
        orderSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: target, options: .atomic)
                }
            }.value
        }
    }

    private func persistMasonryColumns() {
        masonrySaveTask?.cancel()
        let snapshot = masonryColumnsByKey
        let target = masonryColumnsFileURL
        masonrySaveTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: target, options: .atomic)
                }
            }.value
        }
    }

    private func persistCustomNames() {
        let snapshot = customNamesByPath
        let target = customNamesFileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: target, options: .atomic)
            }
        }
    }

    var filteredAssets: [AssetItem] {
        let base: [AssetItem]
        switch selection {
        case .allAssets:
            base = allAssets
        case .recent:
            let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
            base = allAssets.filter { $0.dateModified >= cutoff }
        case .favorites:
            base = allAssets.filter { favoritePaths.contains($0.url.path) }
        case .downloads:
            base = []
        case .root(let rootID):
            base = allAssets.filter { $0.rootID == rootID }
        case .folder(let folderURL, _):
            let prefix = folderURL.path.hasSuffix("/") ? folderURL.path : folderURL.path + "/"
            base = allAssets.filter { $0.url.path.hasPrefix(prefix) }
        }

        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
            return matched.sorted { $0.dateModified > $1.dateModified }
        case .dateOldest:
            return matched.sorted { $0.dateModified < $1.dateModified }
        case .nameAsc:
            return matched.sorted {
                displayName(for: $0).localizedStandardCompare(displayName(for: $1)) == .orderedAscending
            }
        case .nameDesc:
            return matched.sorted {
                displayName(for: $0).localizedStandardCompare(displayName(for: $1)) == .orderedDescending
            }
        case .custom:
            guard let order = customOrderByView[currentViewKey], !order.isEmpty else {
                return matched.sorted { $0.dateModified > $1.dateModified }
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
                case (nil, nil): return a.dateModified > b.dateModified
                }
            }
        }
    }

    func persistPaneWidths() {
        UserDefaults.standard.set(Double(sidebarWidth), forKey: sidebarWidthDefaultsKey)
        UserDefaults.standard.set(Double(inspectorWidth), forKey: inspectorWidthDefaultsKey)
    }

    var selectedAsset: AssetItem? {
        guard let id = selectedAssetID else { return nil }
        return allAssets.first { $0.id == id }
    }

    var lightboxAsset: AssetItem? {
        guard let id = lightboxAssetID else { return nil }
        return filteredAssets.first { $0.id == id } ?? allAssets.first { $0.id == id }
    }

    var breadcrumbTitle: (parent: String, current: String) {
        switch selection {
        case .allAssets: return ("Library", "All Assets")
        case .recent: return ("Library", "Recent")
        case .favorites: return ("Library", "Favorites")
        case .downloads: return ("Downloads", "Download Center")
        case .root(let id):
            let name = roots.first(where: { $0.id == id })?.name ?? "Sources"
            return ("Sources", name)
        case .folder(let url, let rootID):
            let rootName = roots.first(where: { $0.id == rootID })?.name ?? "Sources"
            return (rootName, url.lastPathComponent)
        }
    }

    var defaultDownloadFolder: URL? {
        switch selection {
        case .folder(let url, _):
            return url
        case .root(let id):
            return roots.first(where: { $0.id == id })?.url
        default:
            return roots.first(where: { $0.isAccessible })?.url
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        }
    }

    func assetCount(for rootID: UUID) -> Int {
        allAssets.filter { $0.rootID == rootID }.count
    }

    func toggleFavorite(_ item: AssetItem) {
        let path = item.url.path
        if favoritePaths.contains(path) {
            favoritePaths.remove(path)
            UserDefaults.standard.set(Array(favoritePaths), forKey: favoritesDefaultsKey)
            showToast("Removed from Favorites", icon: "star", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                self.favoritePaths.insert(path)
                UserDefaults.standard.set(Array(self.favoritePaths), forKey: self.favoritesDefaultsKey)
                self.showToast("Restored to Favorites", icon: "star.fill")
            }
        } else {
            favoritePaths.insert(path)
            UserDefaults.standard.set(Array(favoritePaths), forKey: favoritesDefaultsKey)
            showToast("Added to Favorites", icon: "star.fill")
        }
    }

    func isFavorite(_ item: AssetItem) -> Bool {
        favoritePaths.contains(item.url.path)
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
        let normalized = url.standardizedFileURL.path
        if let existing = roots.first(where: { $0.path == normalized }) {
            selection = .root(existing.id)
            return
        }
        let name = customName ?? url.lastPathComponent
        let root = StorageRoot(name: name, path: normalized)
        roots.append(root)
        persistRoots()
        selection = .root(root.id)
        showToast("Added \(name)", icon: "folder.badge.plus")
        Task { await refreshAll() }
    }

    func removeStorageRoot(_ root: StorageRoot) {
        let previousIndex = roots.firstIndex(where: { $0.id == root.id }) ?? roots.count
        let removedSubfolders = subfoldersByRoot[root.id]
        let removedAssets = allAssets.filter { $0.rootID == root.id }
        let wasSelected: Bool
        if case .root(let id) = selection, id == root.id {
            wasSelected = true
        } else {
            wasSelected = false
        }

        roots.removeAll { $0.id == root.id }
        subfoldersByRoot.removeValue(forKey: root.id)
        allAssets.removeAll { $0.rootID == root.id }
        if wasSelected {
            selection = .allAssets
        }
        persistRoots()

        showToast("Removed \(root.name)", icon: "folder.badge.minus", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            let insertAt = min(previousIndex, self.roots.count)
            self.roots.insert(root, at: insertAt)
            if let removedSubfolders {
                self.subfoldersByRoot[root.id] = removedSubfolders
            }
            self.allAssets = (self.allAssets + removedAssets).sorted { $0.dateModified > $1.dateModified }
            if wasSelected {
                self.selection = .root(root.id)
            }
            self.persistRoots()
            self.showToast("Restored \(root.name)", icon: "folder")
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
            allAssets.removeAll { $0.id == item.id }
            if selectedAssetID == item.id { selectedAssetID = nil }
            if lightboxAssetID == item.id { lightboxAssetID = nil }

            let originalURL = item.url
            if let movedTo = trashedURL as URL? {
                showToast("Moved \(item.filename) to Trash", icon: "trash", undoLabel: "Undo") { [weak self] in
                    guard let self else { return }
                    do {
                        try FileManager.default.moveItem(at: movedTo, to: originalURL)
                        self.allAssets.append(item)
                        self.allAssets.sort { $0.dateModified > $1.dateModified }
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

        // Compute pixel-exact tile frames using the exact same layout engine as AssetGalleryLayout
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: gridLayoutWidth,
            columns: renderedGridColumns,
            spacing: 14,
            isUniform: viewMode == .uniform,
            aspectRatios: list.map(\.aspectRatio),
            count: list.count,
            assignedColumns: masonryAssignment(for: list, columns: renderedGridColumns)
        ).frames
        guard idx < frames.count else { return }

        let current = frames[idx]
        let indexed = Array(frames.enumerated())
        let target: Int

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
            selectedAssetID = list[target].id
            keyboardNavTrigger += 1
        }
    }

    func stepLightbox(by offset: Int) {
        let list = filteredAssets
        guard let currentID = lightboxAssetID,
              let idx = list.firstIndex(where: { $0.id == currentID }) else { return }
        let next = idx + offset
        guard list.indices.contains(next) else { return }
        lightboxAssetID = list[next].id
        selectedAssetID = list[next].id
    }

    func refreshAll() async {
        isScanning = true
        defer { isScanning = false }

        let currentRoots = roots
        let existingAssets = allAssets
        let existingSubfolders = subfoldersByRoot

        let scanned = await Task.detached(priority: .userInitiated) {
            Self.scanRoots(
                currentRoots,
                existingAssets: existingAssets,
                existingSubfolders: existingSubfolders
            )
        }.value

        let sortedAssets = scanned.assets.sorted { $0.dateModified > $1.dateModified }
        self.allAssets = sortedAssets
        self.subfoldersByRoot = scanned.subfolders

        let snapshot = PersistedIndex(assets: sortedAssets, subfolders: scanned.subfolders)
        let targetURL = indexFileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: targetURL, options: .atomic)
            }
        }
    }

    private func loadCachedIndex() {
        guard let data = try? Data(contentsOf: indexFileURL),
              let cached = try? JSONDecoder().decode(PersistedIndex.self, from: data) else {
            return
        }
        let validRootIDs = Set(roots.map(\.id))
        self.allAssets = cached.assets.filter { validRootIDs.contains($0.rootID) }
        self.subfoldersByRoot = cached.subfolders.filter { validRootIDs.contains($0.key) }
    }

    // MARK: - Persistence & Volume Monitoring

    private func loadPersistedState() {
        if let data = UserDefaults.standard.data(forKey: rootsDefaultsKey),
           let decoded = try? JSONDecoder().decode([StorageRoot].self, from: data),
           !decoded.isEmpty {
            self.roots = decoded
        } else {
            // Seed with user's Pictures folder if available so first launch feels alive immediately
            if let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
                self.roots = [StorageRoot(name: "Pictures (Local)", path: pictures.path, kind: .local)]
            }
        }

        if let favs = UserDefaults.standard.array(forKey: favoritesDefaultsKey) as? [String] {
            self.favoritePaths = Set(favs)
        }
        if let rawSort = UserDefaults.standard.string(forKey: sortOrderDefaultsKey),
           let savedSort = AssetSortOrder(rawValue: rawSort) {
            self.sortOrder = savedSort
        }
        let savedSidebar = UserDefaults.standard.double(forKey: sidebarWidthDefaultsKey)
        if savedSidebar >= 190 && savedSidebar <= 400 {
            self.sidebarWidth = CGFloat(savedSidebar)
        }
        let savedInspector = UserDefaults.standard.double(forKey: inspectorWidthDefaultsKey)
        if savedInspector >= 240 && savedInspector <= 460 {
            self.inspectorWidth = CGFloat(savedInspector)
        }
        if let orderData = try? Data(contentsOf: customOrderFileURL),
           let decodedOrder = try? JSONDecoder().decode([String: [String]].self, from: orderData) {
            self.customOrderByView = decodedOrder
        }
        if let columnsData = try? Data(contentsOf: masonryColumnsFileURL),
           let decodedColumns = try? JSONDecoder().decode([String: [String: Int]].self, from: columnsData) {
            self.masonryColumnsByKey = decodedColumns
        }
        if let namesData = try? Data(contentsOf: customNamesFileURL),
           let decodedNames = try? JSONDecoder().decode([String: String].self, from: namesData) {
            self.customNamesByPath = decodedNames
        }
    }

    private func persistRoots() {
        if let data = try? JSONEncoder().encode(roots) {
            UserDefaults.standard.set(data, forKey: rootsDefaultsKey)
        }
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

    // MARK: - Background Scanner

    private nonisolated static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "avif",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "raw",
        "mp4", "mov", "m4v", "mkv", "webm",
        "psd", "psb", "ai", "svg", "pdf", "fig", "sketch", "blend", "usdz"
    ]

    private nonisolated static func scanRoots(
        _ roots: [StorageRoot],
        existingAssets: [AssetItem],
        existingSubfolders: [UUID: [FolderNode]]
    ) -> (assets: [AssetItem], subfolders: [UUID: [FolderNode]]) {
        let fm = FileManager.default
        let existingByPath = Dictionary(uniqueKeysWithValues: existingAssets.map { ($0.url.path, $0) })
        var collectedAssets: [AssetItem] = []
        var foldersMap: [UUID: [FolderNode]] = [:]

        for root in roots {
            // Preserve cached assets if an SMB share is temporarily unmounted/offline
            guard root.isAccessible else {
                foldersMap[root.id] = existingSubfolders[root.id] ?? []
                collectedAssets.append(contentsOf: existingAssets.filter { $0.rootID == root.id })
                continue
            }

            // First-level subfolders for clean sidebar navigation
            var topFolders: [FolderNode] = []
            if let children = try? fm.contentsOfDirectory(
                at: root.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) {
                for child in children {
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
                    if values?.isDirectory == true {
                        topFolders.append(FolderNode(name: child.lastPathComponent, url: child, rootID: root.id, itemCount: 0))
                    }
                }
            }
            topFolders.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            // Enumerate files in a single pass; track any .json sidecar paths so we never probe missing ones over SMB
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey]
            guard let enumerator = fm.enumerator(
                at: root.url,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                foldersMap[root.id] = topFolders
                continue
            }

            var candidateFiles: [(url: URL, ext: String, size: Int64, modDate: Date, addDate: Date)] = []
            var existingJSONPaths = Set<String>()

            while let fileURL = enumerator.nextObject() as? URL {
                let ext = fileURL.pathExtension.lowercased()
                if ext == "json" {
                    existingJSONPaths.insert(fileURL.path)
                    continue
                }
                if candidateFiles.count >= 3000 { continue }
                guard supportedExtensions.contains(ext) else { continue }
                guard let rv = try? fileURL.resourceValues(forKeys: Set(keys)),
                      rv.isRegularFile == true else { continue }

                let size = Int64(rv.fileSize ?? 0)
                let modDate = rv.contentModificationDate ?? .distantPast
                let addDate = rv.addedToDirectoryDate ?? modDate
                candidateFiles.append((fileURL, ext, size, modDate, addDate))
            }

            var rootAssets: [AssetItem] = []
            rootAssets.reserveCapacity(candidateFiles.count)

            for entry in candidateFiles {
                // Fast incremental reuse: skip CGImageSource & sidecar reads if unchanged
                if let cached = existingByPath[entry.url.path],
                   cached.fileSize == entry.size,
                   abs(cached.dateModified.timeIntervalSince(entry.modDate)) < 1.0 {
                    rootAssets.append(cached)
                    continue
                }

                let mediaType = AssetMediaType.detect(from: entry.url)
                var w: Int?
                var h: Int?
                if mediaType == .image, let dims = readImageDimensions(url: entry.url) {
                    w = dims.width
                    h = dims.height
                }

                // Only read sidecar .info.json / .json if it actually appeared in the directory listing
                let sidecar = readSourceSidecar(for: entry.url, knownJSONPaths: existingJSONPaths)

                let item = AssetItem(
                    url: entry.url,
                    rootID: root.id,
                    filename: entry.url.lastPathComponent,
                    fileExtension: entry.ext,
                    mediaType: mediaType,
                    fileSize: entry.size,
                    dateModified: entry.modDate,
                    dateAdded: entry.addDate,
                    pixelWidth: w,
                    pixelHeight: h,
                    durationSeconds: nil,
                    sourceURL: sidecar?.url,
                    sourceTool: sidecar?.tool
                )
                rootAssets.append(item)
            }

            // Populate subfolder counts
            for idx in topFolders.indices {
                let prefix = topFolders[idx].url.path + "/"
                topFolders[idx].itemCount = rootAssets.filter { $0.url.path.hasPrefix(prefix) }.count
            }

            foldersMap[root.id] = topFolders
            collectedAssets.append(contentsOf: rootAssets)
        }

        return (collectedAssets, foldersMap)
    }

    private nonisolated static func readImageDimensions(url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        if orientation >= 5 && orientation <= 8 {
            return (ph, pw)
        }
        return (pw, ph)
    }

    private nonisolated static func readSourceSidecar(for fileURL: URL, knownJSONPaths: Set<String>) -> (url: String, tool: String)? {
        let ytInfoPath = fileURL.deletingPathExtension().appendingPathExtension("info.json").path
        if knownJSONPaths.contains(ytInfoPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: ytInfoPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let webURL = (json["webpage_url"] as? String) ?? (json["original_url"] as? String) {
            return (webURL, "yt-dlp")
        }
        let gdlInfoPath = fileURL.path + ".json"
        if knownJSONPaths.contains(gdlInfoPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: gdlInfoPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let webURL = (json["url"] as? String) ?? (json["post_url"] as? String) {
            return (webURL, "gallery-dl")
        }
        return nil
    }
}
