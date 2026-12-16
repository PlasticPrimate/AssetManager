import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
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

    private func libraryFolderHierarchy() -> (byID: [UUID: LibraryFolder], childrenByParent: [UUID?: [LibraryFolder]]) {
        var byID: [UUID: LibraryFolder] = [:]
        byID.reserveCapacity(libraryFolders.count)
        var childrenByParent: [UUID?: [LibraryFolder]] = [:]
        for folder in libraryFolders {
            byID[folder.id] = folder
            childrenByParent[folder.parentID, default: []].append(folder)
        }
        return (byID, childrenByParent)
    }

    func flattenedLibraryFolders() -> [(folder: LibraryFolder, depth: Int)] {
        let (byID, childrenByParent) = libraryFolderHierarchy()
        var result: [(folder: LibraryFolder, depth: Int)] = []
        result.reserveCapacity(libraryFolders.count)
        var visited = Set<UUID>()

        func appendBranch(_ folder: LibraryFolder, depth: Int) {
            guard visited.insert(folder.id).inserted else { return }
            result.append((folder, depth))
            for child in childrenByParent[folder.id] ?? [] {
                appendBranch(child, depth: depth + 1)
            }
        }

        for item in topLevelLibraryItems {
            if case .folder(let id) = item, let folder = byID[id] {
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
        let (byID, childrenByParent) = libraryFolderHierarchy()
        var paths = Set<String>()
        var visited = Set<UUID>()

        func collect(_ id: UUID) {
            guard visited.insert(id).inserted, let folder = byID[id] else { return }
            for path in folder.assetPaths {
                paths.insert(path)
            }
            for child in childrenByParent[id] ?? [] {
                collect(child.id)
            }
        }

        collect(folderID)
        return paths
    }

    func assetCount(forLibraryFolder folderID: UUID) -> Int {
        _ = libraryFolders
        rebuildLookupsIfNeeded()
        let key = (assetsVersion, libraryFoldersCountVersion)
        if cachedLibraryFolderCountsKey != key {
            cachedLibraryFolderCounts.removeAll(keepingCapacity: true)
            cachedLibraryFolderCountsKey = key
        }
        if let cached = cachedLibraryFolderCounts[folderID] {
            return cached
        }
        let paths = recursiveAssetPaths(forLibraryFolder: folderID)
        var count = 0
        for path in paths where cachedByID[path] != nil && !trashedPaths.contains(path) {
            count += 1
        }
        cachedLibraryFolderCounts[folderID] = count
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
        let (byID, childrenByParent) = libraryFolderHierarchy()
        guard let target = byID[folderID] else { return }

        var toDelete = Set<UUID>()
        func collect(_ id: UUID) {
            guard toDelete.insert(id).inserted else { return }
            for child in childrenByParent[id] ?? [] {
                collect(child.id)
            }
        }
        collect(folderID)

        let deletedKeys = Set(toDelete.map { LibrarySidebarItemID.folder($0).persistenceKey })
        let removedFolders = libraryFolders.filter { toDelete.contains($0.id) }
        let removedOrderPositions: [(key: String, index: Int)] = libraryTopLevelOrder.enumerated().compactMap { idx, key in
            deletedKeys.contains(key) ? (key, idx) : nil
        }
        let previousSelection = selection
        let wasSelected: Bool
        if case .libraryFolder(let activeID) = selection, toDelete.contains(activeID) {
            wasSelected = true
        } else {
            wasSelected = false
        }

        libraryFolders.removeAll { toDelete.contains($0.id) }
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

        var indexByID: [UUID: Int] = [:]
        indexByID.reserveCapacity(libraryFolders.count)
        var childrenByParent: [UUID?: [UUID]] = [:]
        for (idx, folder) in libraryFolders.enumerated() {
            indexByID[folder.id] = idx
            childrenByParent[folder.parentID, default: []].append(folder.id)
        }

        var affectedIDs: [UUID] = []
        var visited = Set<UUID>()
        func collect(_ id: UUID) {
            guard visited.insert(id).inserted else { return }
            if let idx = indexByID[id],
               libraryFolders[idx].assetPaths.contains(assetPath) {
                affectedIDs.append(id)
                libraryFolders[idx].assetPaths.removeAll { $0 == assetPath }
            }
            for childID in childrenByParent[id] ?? [] {
                collect(childID)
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
        catalog.addFavorites([assetPath])
        markBoardFavoritesChanged(forPaths: [assetPath])
        showToast("Added to \(favTitle)", icon: "star.fill", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            self.favoritePaths.remove(assetPath)
            self.catalog.removeFavorites([assetPath])
            self.markBoardFavoritesChanged(forPaths: [assetPath])
            self.showToast("Removed from \(favTitle)", icon: "star")
        }
    }

    /// Live count of favorited assets that currently exist in the library (never drifts after deletions).
    var liveFavoriteCount: Int {
        _ = favoritePaths
        rebuildLookupsIfNeeded()
        let key = (assetsVersion, favoriteCountVersion)
        if cachedFavoriteCountKey == key {
            return cachedFavoriteCount
        }
        var count = 0
        for path in favoritePaths where cachedByID[path] != nil && !trashedPaths.contains(path) {
            count += 1
        }
        cachedFavoriteCount = count
        cachedFavoriteCountKey = key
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

    func persistLibrarySidebar() {
        let snapshot = PersistedLibrarySidebar(
            folders: libraryFolders,
            topLevelOrder: libraryTopLevelOrder,
            builtInCustomNames: builtInCustomNames,
            hiddenBuiltIns: Array(hiddenBuiltIns)
        )
        catalog.saveLibrarySidebar(snapshot)
    }

    func persistExpandedLibraryFolders() {
        persistUIState()
    }
}
