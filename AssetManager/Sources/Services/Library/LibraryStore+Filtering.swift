import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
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

    func persistMosaicRoles() {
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

    func persistColumnMemory() {
        catalog.saveColumnMemory(columnMemory)
    }

    /// True when renaming this asset is stored virtually in AssetManager rather than renaming on disk.
    /// Only SMB/NAS roots use virtual renames; local folders and external drives rename directly on disk.
    func usesVirtualRename(for item: AssetItem) -> Bool {
        let rootKind = roots.first(where: { $0.id == item.rootID })?.kind
        return rootKind == .smb || (rootKind == nil && item.url.path.hasPrefix("/Volumes/"))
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

        if usesVirtualRename(for: item) {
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

    func replaceAssetURL(from oldURL: URL, to newURL: URL) {
        let oldPath = oldURL.path
        let newPath = newURL.path
        if let idx = allAssets.firstIndex(where: { $0.id == oldPath }) {
            let old = allAssets[idx]
            // Invalidate any in-flight background scan for this root so it cannot revert the rename.
            scanGenerationByRoot[old.rootID, default: 0] += 1
            let updated = AssetItem(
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
                pageCount: old.pageCount,
                frameCount: old.frameCount,
                sourceURL: old.sourceURL,
                sourceTool: old.sourceTool,
                metadataProbed: old.metadataProbed,
                cachedPath: newPath
            )
            allAssets[idx] = updated
            catalog.renameAsset(oldPath: oldPath, newItem: updated)
        }
        if let virtualName = customNamesByPath.removeValue(forKey: oldPath) {
            customNamesByPath[newPath] = virtualName
            persistCustomNames()
        }
        if favoritePaths.remove(oldPath) != nil {
            favoritePaths.insert(newPath)
            catalog.removeFavorites([oldPath])
            catalog.addFavorites([newPath])
            markBoardFavoritesChanged(forPaths: [oldPath, newPath])
        }
        if let ck = colorKeyByPath.removeValue(forKey: oldPath) {
            colorKeyByPath[newPath] = ck
            catalog.renameAssetColor(oldPath: oldPath, newPath: newPath)
        }
        var movedCustomOrder = false
        for (viewKey, list) in customOrderByView {
            if list.contains(oldPath) {
                customOrderByView[viewKey] = list.map { $0 == oldPath ? newPath : $0 }
                movedCustomOrder = true
            }
        }
        if movedCustomOrder { persistCustomOrder() }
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

    func persistCustomOrder() {
        orderSaveTask?.cancel()
        let snapshot = customOrderByView
        orderSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.catalog.saveCustomOrder(snapshot)
        }
    }

    func persistCustomNames() {
        catalog.saveCustomNames(customNamesByPath)
    }

    /// Invalidates every per-view filtered list cache when underlying asset/root data mutates.
    func invalidateFilteredData() {
        dataVersion &+= 1
        filteredCacheLRU.removeAll(keepingCapacity: true)
        listVersion = nextListVersionID
        nextListVersionID &+= 1
        cachedListVersion = -1
    }

    /// Scoped invalidation when `favoritePaths` changes: preserves all non-Favorites folder caches
    /// and avoids re-sorting or re-laying out the active grid when viewing another folder.
    func invalidateFilteredFavorites() {
        filteredCacheLRU.removeAll { $0.key.viewKey == "favorites" }
        if selection == .favorites {
            listVersion = nextListVersionID
            nextListVersionID &+= 1
            cachedListVersion = -1
        }
    }

    /// Scoped invalidation when `libraryFolders` changes: preserves disk/device/All Assets caches.
    func invalidateFilteredLibraryFolders() {
        filteredCacheLRU.removeAll { $0.key.viewKey.hasPrefix(Self.libraryFolderViewPrefix) }
        if case .libraryFolder = selection {
            listVersion = nextListVersionID
            nextListVersionID &+= 1
            cachedListVersion = -1
        }
    }

    /// Scoped invalidation when `customOrderByView` changes: only affects `.custom` sorted views.
    func invalidateFilteredCustomOrder() {
        filteredCacheLRU.removeAll { $0.key.sortOrder == .custom }
        if sortOrder == .custom {
            listVersion = nextListVersionID
            nextListVersionID &+= 1
            cachedListVersion = -1
        }
    }

    /// Scoped invalidation when `customNamesByPath` changes: only affects Name sorts or active searches.
    func invalidateFilteredCustomNames() {
        filteredCacheLRU.removeAll {
            $0.key.sortOrder == .nameAsc || $0.key.sortOrder == .nameDesc || !$0.key.searchQuery.isEmpty
        }
        if sortOrder == .nameAsc || sortOrder == .nameDesc || !searchQuery.isEmpty {
            listVersion = nextListVersionID
            nextListVersionID &+= 1
            cachedListVersion = -1
        }
    }

    /// Restores a cached `listVersion` + sorted list in O(1) when returning to a recently visited
    /// folder/sort (so `GridDragController`'s layout LRU also hits in O(1)), or allocates a fresh one.
    /// Non-empty search queries bypass the LRU so typing never evicts cached folders.
    func resolveFilteredListVersion() {
        if selection != .recent && searchQuery.isEmpty {
            let key = FilteredCacheKey(
                dataVersion: dataVersion,
                viewKey: currentViewKey,
                sortOrder: sortOrder,
                searchQuery: ""
            )
            if let hitIdx = filteredCacheLRU.firstIndex(where: { $0.key == key }) {
                let hit = filteredCacheLRU[hitIdx]
                if hitIdx > 0 {
                    filteredCacheLRU.remove(at: hitIdx)
                    filteredCacheLRU.insert(hit, at: 0)
                }
                listVersion = hit.listVersion
                cachedList = hit.items
                cachedListVersion = hit.listVersion
                return
            }
        }
        listVersion = nextListVersionID
        nextListVersionID &+= 1
        cachedListVersion = -1
    }

    static let filteredCacheMaxEntries = 16
    static let filteredCacheMaxTotalItems = 120_000

    func trimFilteredCacheLRU() {
        while filteredCacheLRU.count > Self.filteredCacheMaxEntries {
            filteredCacheLRU.removeLast()
        }
        var totalItems = filteredCacheLRU.reduce(0) { $0 + $1.items.count }
        while filteredCacheLRU.count > 1 && totalItems > Self.filteredCacheMaxTotalItems {
            totalItems -= filteredCacheLRU.removeLast().items.count
        }
    }

    var filteredAssets: [AssetItem] {
        // Subscribe only to inputs that can actually affect the active view/sort, so starring a photo
        // or editing a virtual folder while viewing another folder triggers zero grid rebuilds.
        _ = (allAssets, roots, selection, searchQuery, sortOrder, trashedPaths)
        if selection == .favorites { _ = favoritePaths }
        if case .libraryFolder = selection { _ = libraryFolders }
        if sortOrder == .custom { _ = customOrderByView }
        if sortOrder == .nameAsc || sortOrder == .nameDesc || !searchQuery.isEmpty { _ = customNamesByPath }
        if cachedListVersion == listVersion { return cachedList }
        let list = buildFilteredAssets()
        cachedList = list
        cachedListVersion = listVersion
        if selection != .recent && searchQuery.isEmpty {
            let key = FilteredCacheKey(
                dataVersion: dataVersion,
                viewKey: currentViewKey,
                sortOrder: sortOrder,
                searchQuery: ""
            )
            filteredCacheLRU.removeAll { $0.key == key }
            filteredCacheLRU.insert(FilteredCacheEntry(key: key, listVersion: listVersion, items: list), at: 0)
            trimFilteredCacheLRU()
        }
        return list
    }

    func buildFilteredAssets() -> [AssetItem] {
        filterAndSort(allAssets)
    }

    func filterAndSort(_ source: [AssetItem], ignoreSearch: Bool = false) -> [AssetItem] {
        let base: [AssetItem]
        let hasTrash = !trashedPaths.isEmpty
        // Use O(1)/O(k) cached indexes when filtering `allAssets` directly; fall back to scanning
        // `source` for temporary caller-provided arrays (e.g. `previewMerged` during an initial scan).
        let useIndexedLookups = source.count == allAssets.count && source.withUnsafeBufferPointer { sBuf in
            allAssets.withUnsafeBufferPointer { aBuf in
                sBuf.baseAddress == aBuf.baseAddress
            }
        }
        switch selection {
        case .allAssets:
            base = hasTrash ? source.filter { !trashedPaths.contains($0.id) } : source
        case .recent:
            let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
            base = source.filter { $0.dateModified >= cutoff && (!hasTrash || !trashedPaths.contains($0.id)) }
        case .favorites:
            if useIndexedLookups {
                rebuildLookupsIfNeeded()
                var items: [AssetItem] = []
                items.reserveCapacity(favoritePaths.count)
                for path in favoritePaths {
                    if hasTrash && trashedPaths.contains(path) { continue }
                    if let item = cachedByID[path] {
                        items.append(item)
                    }
                }
                base = items
            } else {
                base = source.filter { favoritePaths.contains($0.id) && (!hasTrash || !trashedPaths.contains($0.id)) }
            }
        case .trash:
            if !hasTrash {
                base = []
            } else if useIndexedLookups {
                rebuildLookupsIfNeeded()
                var items: [AssetItem] = []
                items.reserveCapacity(trashedPaths.count)
                for path in trashedPaths {
                    if let item = cachedByID[path] {
                        items.append(item)
                    }
                }
                base = items
            } else {
                base = source.filter { trashedPaths.contains($0.id) }
            }
        case .downloads, .settings:
            base = []
        case .libraryFolder(let folderID):
            let paths = recursiveAssetPaths(forLibraryFolder: folderID)
            if useIndexedLookups {
                rebuildLookupsIfNeeded()
                var items: [AssetItem] = []
                items.reserveCapacity(paths.count)
                for path in paths {
                    if hasTrash && trashedPaths.contains(path) { continue }
                    if let item = cachedByID[path] {
                        items.append(item)
                    }
                }
                base = items
            } else {
                base = source.filter { paths.contains($0.id) && (!hasTrash || !trashedPaths.contains($0.id)) }
            }
        case .device(let deviceID):
            let deviceRoots = roots(forDevice: deviceID)
            if useIndexedLookups {
                rebuildLookupsIfNeeded()
                var items: [AssetItem] = []
                for root in deviceRoots {
                    guard let rootItems = cachedAssetsByRoot[root.id] else { continue }
                    if hasTrash {
                        for item in rootItems where !trashedPaths.contains(item.id) {
                            items.append(item)
                        }
                    } else {
                        items.append(contentsOf: rootItems)
                    }
                }
                base = items
            } else {
                let rootIDs = Set(deviceRoots.map(\.id))
                base = source.filter { rootIDs.contains($0.rootID) && (!hasTrash || !trashedPaths.contains($0.id)) }
            }
        case .root(let rootID):
            if useIndexedLookups {
                rebuildLookupsIfNeeded()
                let rootItems = cachedAssetsByRoot[rootID] ?? []
                base = hasTrash ? rootItems.filter { !trashedPaths.contains($0.id) } : rootItems
            } else {
                base = source.filter { $0.rootID == rootID && (!hasTrash || !trashedPaths.contains($0.id)) }
            }
        case .folder(let folderURL, let rootID):
            let prefix = folderURL.path.hasSuffix("/") ? folderURL.path : folderURL.path + "/"
            if useIndexedLookups {
                rebuildLookupsIfNeeded()
                let owningRootID: UUID? = {
                    if roots.contains(where: { $0.id == rootID }) { return rootID }
                    let norm = StorageDeviceResolver.normalizePath(folderURL.path)
                    return roots.first(where: { StorageDeviceResolver.isPath(norm, inside: $0.path) })?.id
                }()
                let pool: [AssetItem]
                if let ownerID = owningRootID {
                    pool = cachedAssetsByRoot[ownerID] ?? []
                } else {
                    pool = source
                }
                base = pool.filter { $0.id.hasPrefix(prefix) && (!hasTrash || !trashedPaths.contains($0.id)) }
            } else {
                base = source.filter { $0.id.hasPrefix(prefix) && (!hasTrash || !trashedPaths.contains($0.id)) }
            }
        }

        let q = ignoreSearch ? "" : searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched: [AssetItem]
        if q.isEmpty {
            matched = base
        } else {
            let hasCustomNames = !customNamesByPath.isEmpty
            matched = base.filter { item in
                if item.filename.localizedCaseInsensitiveContains(q) { return true }
                if hasCustomNames, let custom = customNamesByPath[item.id],
                   custom.localizedCaseInsensitiveContains(q) { return true }
                if item.fileExtension.localizedCaseInsensitiveContains(q) { return true }
                if let src = item.sourceURL, src.localizedCaseInsensitiveContains(q) { return true }
                if let tool = item.sourceTool, tool.localizedCaseInsensitiveContains(q) { return true }
                return false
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
        case .colorAsc, .colorDesc:
            let ascending = (sortOrder == .colorAsc)
            let keyed = matched.map { (item: $0, color: colorKeyByPath[$0.id]) }
            return keyed.sorted { a, b in
                switch (a.color, b.color) {
                case let (ca?, cb?):
                    if ca != cb { return ascending ? (ca < cb) : (ca > cb) }
                    return a.item.dateAdded != b.item.dateAdded ? a.item.dateAdded > b.item.dateAdded : a.item.id < b.item.id
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return a.item.dateAdded != b.item.dateAdded ? a.item.dateAdded > b.item.dateAdded : a.item.id < b.item.id
                }
            }.map(\.item)
        case .sizeLargest:
            return matched.sorted {
                if $0.fileSize != $1.fileSize { return $0.fileSize > $1.fileSize }
                return $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id
            }
        case .sizeSmallest:
            return matched.sorted {
                if $0.fileSize != $1.fileSize { return $0.fileSize < $1.fileSize }
                return $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id
            }
        case .custom:
            guard let order = customOrderByView[currentViewKey], !order.isEmpty else {
                return matched.sorted { $0.dateModified != $1.dateModified ? $0.dateModified > $1.dateModified : $0.id < $1.id }
            }
            var rank: [String: Int] = [:]
            rank.reserveCapacity(order.count)
            for (i, id) in order.enumerated() {
                rank[id] = i
            }
            // Pre-key ranks once so O(N log N) comparisons avoid 2*N*log(N) String dictionary probes.
            let keyed = matched.map { (item: $0, rank: rank[$0.id]) }
            return keyed.sorted { a, b in
                switch (a.rank, b.rank) {
                case let (ra?, rb?): return ra < rb
                case (nil, _?): return true   // Newly added items appear at the top
                case (_?, nil): return false
                case (nil, nil): return a.item.dateModified != b.item.dateModified ? a.item.dateModified > b.item.dateModified : a.item.id < b.item.id
                }
            }.map(\.item)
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
        case .trash: return "Trash"
        case .downloads: return "Download Center"
        case .settings: return "Settings"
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
        case .trash:
            return [BreadcrumbSegment(title: "Trash", selection: nil)]
        case .downloads:
            return [BreadcrumbSegment(title: "Downloads", selection: nil), BreadcrumbSegment(title: "Download Center", selection: nil)]
        case .settings:
            return [BreadcrumbSegment(title: "Settings", selection: nil)]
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
}
