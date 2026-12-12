import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
    // MARK: - Persistence & Volume Monitoring

    func loadPersistedState() {
        let snap = catalog.loadSnapshot()

        if !snap.roots.isEmpty {
            self.roots = snap.roots
        } else if let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
            self.roots = [StorageRoot(name: "Pictures", path: pictures.path, kind: .local)]
            persistRoots()
        }

        self.favoritePaths = snap.favorites
        self.colorKeyByPath = snap.assetColors
        self.customDeviceNames = snap.uiState.customDeviceNames
        self.collapsedDeviceIDs = Set(snap.uiState.collapsedDeviceIDs)
        self.expandedFolderPaths = Set(snap.uiState.expandedFolderPaths)
        self.expandedLibraryFolderIDs = Set(snap.uiState.expandedLibraryFolderIDs.compactMap(UUID.init(uuidString:)))
        self.isSidebarLibraryExpanded = snap.uiState.isSidebarLibraryExpanded ?? true
        self.isSidebarSourcesExpanded = snap.uiState.isSidebarSourcesExpanded ?? true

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
    func deduplicateOverlappingRoots() {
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
    func remapRemountedVolumesAsync() async {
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
        colorKeyByPath = Dictionary(
            colorKeyByPath.map { (rebase($0.key), $0.value) },
            uniquingKeysWith: { existing, _ in existing }
        )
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
        let prevSelectedID = selectedAssetID
        let prevSelectedIDs = selectedAssetIDs
        let prevAnchorID = selectionAnchorID
        if case .folder(let url, let rootID) = selection {
            let np = rebase(url.path)
            if np != url.path {
                selection = .folder(URL(fileURLWithPath: np, isDirectory: true), rootID: rootID)
            }
        }
        isUpdatingSelectionSet = true
        selectedAssetID = prevSelectedID.map(rebase)
        selectedAssetIDs = Set(prevSelectedIDs.map(rebase))
        selectionAnchorID = prevAnchorID.map(rebase)
        isUpdatingSelectionSet = false
        if let lb = lightboxAssetID { lightboxAssetID = rebase(lb) }

        persistRoots()
        catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
        catalog.saveFavorites(favoritePaths)
        catalog.replaceAssetColors(colorKeyByPath)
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
        if orderSaveTask != nil {
            orderSaveTask?.cancel()
            orderSaveTask = nil
            catalog.saveCustomOrder(customOrderByView)
        }
        catalog.flush()
    }

    func persistRoots() {
        catalog.saveRoots(roots)
    }

    func setupVolumeMonitoring() {
        let nc = NSWorkspace.shared.notificationCenter
        let scheduleDebouncedRefresh: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.volumeRefreshTask?.cancel()
                self.volumeRefreshTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled, let self else { return }
                    await self.refreshAll()
                }
            }
        }
        let mountObs = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in
            scheduleDebouncedRefresh()
        }
        let unmountObs = nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { _ in
            scheduleDebouncedRefresh()
        }
        volumeObservers = [mountObs, unmountObs]
    }
}
