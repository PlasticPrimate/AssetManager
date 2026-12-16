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
        // `assets.path` is PRIMARY KEY in SQLite so loaded rows are already unique; avoid allocating a
        // 50k `Set<String>` and copying the full array on the fast path when every root is valid.
        if snap.assets.allSatisfy({ validRootIDs.contains($0.rootID) }) {
            self.allAssets = snap.assets
        } else {
            self.allAssets = snap.assets.filter { validRootIDs.contains($0.rootID) }
        }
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

    /// Checks all source roots off the main thread:
    /// 1. Backfills macOS folder bookmarks for accessible local/external roots that don't have one yet.
    /// 2. If macOS remounted a NAS share or external drive under a new `/Volumes/<Name>-1` path, matches
    ///    it by its stable `volumeUUID`.
    /// 3. If a local/external Source folder was moved or renamed in Finder, resolves its macOS folder
    ///    bookmark so all saved paths, Favorites, Library folders, and custom order follow automatically.
    func remapRemountedVolumesAsync() async {
        let snapshotRoots = roots
        let probe = await Task.detached(priority: .userInitiated) { () -> (
            reachability: [UUID: Bool],
            remaps: [(rootID: UUID, oldRootPath: String, newRootPath: String, refreshedBookmark: Data?, fromBookmark: Bool)],
            backfilledBookmarks: [UUID: Data]
        ) in
            var reachability: [UUID: Bool] = [:]
            var remaps: [(rootID: UUID, oldRootPath: String, newRootPath: String, refreshedBookmark: Data?, fromBookmark: Bool)] = []
            var backfilledBookmarks: [UUID: Data] = [:]
            let existingPaths = Set(snapshotRoots.map { StorageDeviceResolver.normalizePath($0.path) })

            for root in snapshotRoots {
                let accessible = root.isAccessible
                reachability[root.id] = accessible
                if accessible {
                    if root.kind != .smb, root.bookmarkData == nil,
                       let data = StorageRoot.makeBookmark(for: root.path) {
                        backfilledBookmarks[root.id] = data
                    }
                    continue
                }

                let normalizedOld = StorageDeviceResolver.normalizePath(root.path)

                // A. Volume remount (`/Volumes/Media` <-> `/Volumes/Media-1`) matched by stable volumeUUID.
                if let uuid = root.volumeUUID, !uuid.isEmpty,
                   let oldVol = StorageDeviceResolver.volumeComponent(from: root.path),
                   let liveMount = StorageDeviceResolver.mountURL(forVolumeUUID: uuid) {
                    let oldVolPrefix = "/Volumes/\(oldVol)"
                    let newVolPrefix = StorageDeviceResolver.normalizePath(liveMount.path)
                    if oldVolPrefix != newVolPrefix, root.path.hasPrefix(oldVolPrefix) {
                        let candidatePath = StorageDeviceResolver.normalizePath(
                            newVolPrefix + String(root.path.dropFirst(oldVolPrefix.count))
                        )
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDir), isDir.boolValue {
                            reachability[root.id] = true
                            let refreshed = root.kind != .smb ? StorageRoot.makeBookmark(for: candidatePath) : nil
                            remaps.append((root.id, normalizedOld, candidatePath, refreshed, false))
                            continue
                        }
                    }
                }

                // B. Local/external Source folder moved or renamed in Finder (tracked via macOS bookmark).
                if root.kind != .smb, let data = root.bookmarkData,
                   let resolved = StorageRoot.resolveBookmark(data),
                   resolved.path != normalizedOld,
                   !existingPaths.contains(resolved.path) {
                    reachability[root.id] = true
                    let freshBookmark = resolved.refreshedBookmark ?? StorageRoot.makeBookmark(for: resolved.path)
                    remaps.append((root.id, normalizedOld, resolved.path, freshBookmark, true))
                }
            }
            return (reachability, remaps, backfilledBookmarks)
        }.value

        for (id, online) in probe.reachability {
            if rootReachability[id] != online {
                rootReachability[id] = online
            }
        }

        var didBackfillBookmark = false
        for (id, data) in probe.backfilledBookmarks {
            if let idx = roots.firstIndex(where: { $0.id == id }), roots[idx].bookmarkData == nil {
                roots[idx].bookmarkData = data
                didBackfillBookmark = true
            }
        }
        if didBackfillBookmark && probe.remaps.isEmpty {
            persistRoots()
        }

        guard !probe.remaps.isEmpty else { return }

        var remaps: [(oldPrefix: String, newPrefix: String)] = []
        var changedRoots = false
        var movedNames: [String] = []
        for r in probe.remaps {
            if let idx = roots.firstIndex(where: { $0.id == r.rootID }) {
                let oldLastComponent = URL(fileURLWithPath: r.oldRootPath).lastPathComponent
                let newLastComponent = URL(fileURLWithPath: r.newRootPath).lastPathComponent
                if roots[idx].name == oldLastComponent && !newLastComponent.isEmpty {
                    roots[idx].name = newLastComponent
                }
                roots[idx].path = r.newRootPath
                if let refreshed = r.refreshedBookmark {
                    roots[idx].bookmarkData = refreshed
                }
                scanGenerationByRoot[r.rootID, default: 0] += 1
                remaps.append((r.oldRootPath, r.newRootPath))
                changedRoots = true
                if r.fromBookmark {
                    movedNames.append(roots[idx].name)
                }
            }
        }
        guard changedRoots, !remaps.isEmpty else { return }
        applyVolumeRemaps(remaps)
        if !movedNames.isEmpty {
            let label = movedNames.count == 1 ? "“\(movedNames[0])”" : "\(movedNames.count) folders"
            showToast("Followed moved folder \(label)", icon: "folder.badge.gearshape")
        }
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
        trashedPaths = Set(trashedPaths.map(rebase))
        trashedSnapshotsByPath = Dictionary(
            trashedSnapshotsByPath.map { (rebase($0.key), $0.value) },
            uniquingKeysWith: { existing, _ in existing }
        )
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
        catalog.saveTrashedPaths(trashedPaths, snapshots: trashedSnapshotsByPath)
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

    // MARK: - Subfolder & file move matching (preserves Favorites, Library Folders, and custom order)

    struct FileMoveMatch: Hashable {
        let oldPath: String
        let newPath: String
    }

    struct FolderMoveMatch: Hashable {
        let oldDir: String
        let newDir: String
    }

    /// Matches vanished files against newly appeared files inside a scan using strict 1-to-1 signatures
    /// (filename + size + modDate first, then size + modDate + extension + dimensions for renames),
    /// and detects whole renamed/moved subfolders. Zero false positives on duplicate files.
    static func detectMovedAssets(
        removed: [AssetItem],
        added: [AssetItem],
        liveAssets: [AssetItem]
    ) -> (fileMoves: [FileMoveMatch], folderMoves: [FolderMoveMatch]) {
        guard !removed.isEmpty, !added.isEmpty else { return ([], []) }

        struct ExactKey: Hashable {
            let name: String
            let size: Int64
            let modSec: Int64
        }
        struct RenameKey: Hashable {
            let ext: String
            let size: Int64
            let modSec: Int64
            let width: Int
            let height: Int
        }

        var remByExact: [ExactKey: [AssetItem]] = [:]
        for item in removed {
            let k = ExactKey(
                name: item.filename.lowercased(),
                size: item.fileSize,
                modSec: Int64(item.dateModified.timeIntervalSince1970.rounded())
            )
            remByExact[k, default: []].append(item)
        }
        var addByExact: [ExactKey: [AssetItem]] = [:]
        for item in added {
            let k = ExactKey(
                name: item.filename.lowercased(),
                size: item.fileSize,
                modSec: Int64(item.dateModified.timeIntervalSince1970.rounded())
            )
            addByExact[k, default: []].append(item)
        }

        var fileMoves: [FileMoveMatch] = []
        var matchedOld = Set<String>()
        var matchedNew = Set<String>()

        // Pass 1: Moved file (same filename + byte size + modification timestamp, strictly unique 1-to-1).
        for (key, remList) in remByExact where remList.count == 1 {
            guard let addList = addByExact[key], addList.count == 1 else { continue }
            let oldItem = remList[0]
            let newItem = addList[0]
            guard oldItem.id != newItem.id else { continue }
            fileMoves.append(FileMoveMatch(oldPath: oldItem.id, newPath: newItem.id))
            matchedOld.insert(oldItem.id)
            matchedNew.insert(newItem.id)
        }

        // Pass 2: Renamed (or moved+renamed) file (same extension + size >= 512B + modSec + pixel dims, strictly unique 1-to-1).
        let unmatchedRem = removed.filter { !matchedOld.contains($0.id) && $0.fileSize >= 512 }
        let unmatchedAdd = added.filter { !matchedNew.contains($0.id) && $0.fileSize >= 512 }
        if !unmatchedRem.isEmpty && !unmatchedAdd.isEmpty {
            var remByRen: [RenameKey: [AssetItem]] = [:]
            for item in unmatchedRem {
                let k = RenameKey(
                    ext: item.fileExtension.lowercased(),
                    size: item.fileSize,
                    modSec: Int64(item.dateModified.timeIntervalSince1970.rounded()),
                    width: item.pixelWidth ?? 0,
                    height: item.pixelHeight ?? 0
                )
                remByRen[k, default: []].append(item)
            }
            var addByRen: [RenameKey: [AssetItem]] = [:]
            for item in unmatchedAdd {
                let k = RenameKey(
                    ext: item.fileExtension.lowercased(),
                    size: item.fileSize,
                    modSec: Int64(item.dateModified.timeIntervalSince1970.rounded()),
                    width: item.pixelWidth ?? 0,
                    height: item.pixelHeight ?? 0
                )
                addByRen[k, default: []].append(item)
            }
            for (key, remList) in remByRen where remList.count == 1 {
                guard let addList = addByRen[key], addList.count == 1 else { continue }
                let oldItem = remList[0]
                let newItem = addList[0]
                guard oldItem.id != newItem.id else { continue }
                fileMoves.append(FileMoveMatch(oldPath: oldItem.id, newPath: newItem.id))
                matchedOld.insert(oldItem.id)
                matchedNew.insert(newItem.id)
            }
        }

        guard !fileMoves.isEmpty else { return ([], []) }

        // Detect moved/renamed subfolders: every removed asset from `oldDir` moved into `newDir`
        // and no live assets remain directly inside `oldDir`.
        func parentDir(_ path: String) -> String {
            StorageDeviceResolver.normalizePath(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        }
        var liveDirs = Set<String>()
        for item in liveAssets {
            liveDirs.insert(parentDir(item.id))
        }
        var removedCountByDir: [String: Int] = [:]
        for item in removed {
            removedCountByDir[parentDir(item.id), default: 0] += 1
        }
        var targetDirsByOldDir: [String: Set<String>] = [:]
        var matchedCountByDir: [String: Int] = [:]
        for move in fileMoves {
            let oldDir = parentDir(move.oldPath)
            let newDir = parentDir(move.newPath)
            guard oldDir != newDir else { continue }
            targetDirsByOldDir[oldDir, default: []].insert(newDir)
            matchedCountByDir[oldDir, default: 0] += 1
        }
        var folderMoves: [FolderMoveMatch] = []
        for (oldDir, targets) in targetDirsByOldDir {
            guard targets.count == 1,
                  let newDir = targets.first,
                  !liveDirs.contains(oldDir),
                  matchedCountByDir[oldDir] == removedCountByDir[oldDir] else { continue }
            folderMoves.append(FolderMoveMatch(oldDir: oldDir, newDir: newDir))
        }
        return (fileMoves, folderMoves)
    }

    func reconcileMovedAssets(removed: [AssetItem], added: [AssetItem], liveAssets: [AssetItem]) {
        let detected = Self.detectMovedAssets(removed: removed, added: added, liveAssets: liveAssets)
        guard !detected.fileMoves.isEmpty || !detected.folderMoves.isEmpty else { return }

        let fileMap = Dictionary(detected.fileMoves.map { ($0.oldPath, $0.newPath) }, uniquingKeysWith: { a, _ in a })
        let folderMap = Dictionary(detected.folderMoves.map { ($0.oldDir, $0.newDir) }, uniquingKeysWith: { a, _ in a })

        func mapFile(_ path: String) -> String { fileMap[path] ?? path }
        func mapFolder(_ path: String) -> String { folderMap[path] ?? path }
        func mapViewKey(_ key: String) -> String {
            guard key.hasPrefix("folder:") else { return key }
            let dir = String(key.dropFirst(7))
            let mapped = mapFolder(dir)
            return mapped == dir ? key : "folder:\(mapped)"
        }

        // 1. Favorites
        var favChanged = false
        var touchedFavPaths: [String] = []
        var nextFavorites = favoritePaths
        for move in detected.fileMoves {
            if nextFavorites.remove(move.oldPath) != nil {
                nextFavorites.insert(move.newPath)
                touchedFavPaths.append(move.oldPath)
                touchedFavPaths.append(move.newPath)
                favChanged = true
            }
        }
        if favChanged {
            favoritePaths = nextFavorites
            catalog.saveFavorites(favoritePaths)
        }

        // 2. Virtual Library Folders
        var libFoldersChanged = false
        for idx in libraryFolders.indices {
            var seen = Set<String>()
            var updated: [String] = []
            var changed = false
            for p in libraryFolders[idx].assetPaths {
                let np = mapFile(p)
                if np != p { changed = true }
                if seen.insert(np).inserted {
                    updated.append(np)
                }
            }
            if changed {
                libraryFolders[idx].assetPaths = updated
                libFoldersChanged = true
            }
        }
        if libFoldersChanged { persistLibrarySidebar() }

        // 3. Color keys (avoid redundant re-extraction)
        var colorChanged = false
        for move in detected.fileMoves {
            if let key = colorKeyByPath.removeValue(forKey: move.oldPath) {
                colorKeyByPath[move.newPath] = key
                colorChanged = true
            }
        }
        if colorChanged { catalog.replaceAssetColors(colorKeyByPath) }

        // 4. Custom display names
        var namesChanged = false
        for move in detected.fileMoves {
            if let name = customNamesByPath.removeValue(forKey: move.oldPath) {
                customNamesByPath[move.newPath] = name
                namesChanged = true
            }
        }
        if namesChanged { persistCustomNames() }

        // 5. Custom order, Masonry column memory, Mosaic roles, per-folder view settings & board stamps
        var orderChanged = false
        var nextOrder: [String: [String]] = [:]
        for (k, list) in customOrderByView {
            let nk = mapViewKey(k)
            var seen = Set<String>()
            let mappedList = list.compactMap { p -> String? in
                let np = mapFile(p)
                if np != p { orderChanged = true }
                return seen.insert(np).inserted ? np : nil
            }
            if nk != k { orderChanged = true }
            if let existing = nextOrder[nk] {
                nextOrder[nk] = existing.count >= mappedList.count ? existing : mappedList
            } else {
                nextOrder[nk] = mappedList
            }
        }
        if orderChanged {
            customOrderByView = nextOrder
            persistCustomOrder()
        }

        var colChanged = false
        var nextCols: [String: [String: Int]] = [:]
        for (k, map) in columnMemory {
            let nk: String
            if let sep = k.lastIndex(of: "|") {
                nk = mapViewKey(String(k[..<sep])) + String(k[sep...])
            } else {
                nk = mapViewKey(k)
            }
            if nk != k { colChanged = true }
            var nmap: [String: Int] = [:]
            for (p, col) in map {
                let np = mapFile(p)
                if np != p { colChanged = true }
                nmap[np] = col
            }
            nextCols[nk, default: [:]].merge(nmap) { cur, _ in cur }
        }
        if colChanged {
            columnMemory = nextCols
            persistColumnMemory()
        }

        var mosaicChanged = false
        var nextMosaic: [String: [String: Int]] = [:]
        for (k, map) in mosaicRoles {
            let nk = mapViewKey(k)
            if nk != k { mosaicChanged = true }
            var nmap: [String: Int] = [:]
            for (p, role) in map {
                let np = mapFile(p)
                if np != p { mosaicChanged = true }
                nmap[np] = role
            }
            nextMosaic[nk, default: [:]].merge(nmap) { cur, _ in cur }
        }
        if mosaicChanged {
            mosaicRoles = nextMosaic
            persistMosaicRoles()
        }

        if !folderMap.isEmpty {
            var settingsChanged = false
            var nextSettings: [String: StoredViewSettings] = [:]
            for (k, v) in viewSettings {
                let nk = mapViewKey(k)
                if nk != k { settingsChanged = true }
                if nextSettings[nk] == nil { nextSettings[nk] = v }
            }
            if settingsChanged {
                viewSettings = nextSettings
                persistViewSettings()
            }

            var stampsChanged = false
            var nextStamps: [String: [String: BoardStamp]] = [:]
            for (k, v) in boardStamps {
                let nk = mapViewKey(k)
                if nk != k { stampsChanged = true }
                nextStamps[nk, default: [:]].merge(v) { $0.at >= $1.at ? $0 : $1 }
            }
            if stampsChanged {
                boardStamps = nextStamps
                persistBoardStamps()
            }

            let nextExpanded = Set(expandedFolderPaths.map(mapFolder))
            if nextExpanded != expandedFolderPaths {
                expandedFolderPaths = nextExpanded
                persistSidebarExpansion()
            }

            if case .folder(let url, let rootID) = selection {
                let oldDir = StorageDeviceResolver.normalizePath(url.path)
                if let newDir = folderMap[oldDir] {
                    selection = .folder(URL(fileURLWithPath: newDir, isDirectory: true), rootID: rootID)
                }
            }
        }

        // 6. Active selection & lightbox
        let prevSelectedID = selectedAssetID
        let prevSelectedIDs = selectedAssetIDs
        let prevAnchorID = selectionAnchorID
        isUpdatingSelectionSet = true
        selectedAssetID = prevSelectedID.map(mapFile)
        selectedAssetIDs = Set(prevSelectedIDs.map(mapFile))
        selectionAnchorID = prevAnchorID.map(mapFile)
        isUpdatingSelectionSet = false
        if let lb = lightboxAssetID { lightboxAssetID = mapFile(lb) }

        if favChanged {
            markBoardFavoritesChanged(forPaths: touchedFavPaths)
        }
    }

    func setupLocalFolderWatcher() {
        guard isMonitoringEnabled else { return }
        if localFolderWatcher == nil {
            localFolderWatcher = LocalFolderWatcher { [weak self] changedRootIDs, rootMoved in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if rootMoved {
                        await self.remapRemountedVolumesAsync()
                    }
                    let targets = self.roots.filter { changedRootIDs.contains($0.id) && $0.kind == .local }
                    guard !targets.isEmpty else { return }
                    await self.refresh(roots: targets)
                }
            }
        }
        syncLocalFolderWatcher()
    }

    func syncLocalFolderWatcher() {
        guard isMonitoringEnabled, let watcher = localFolderWatcher else { return }
        let localTargets = roots
            .filter { $0.kind == .local }
            .map { LocalFolderWatcher.WatchedRoot(id: $0.id, path: $0.path) }
        watcher.update(roots: localTargets)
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
