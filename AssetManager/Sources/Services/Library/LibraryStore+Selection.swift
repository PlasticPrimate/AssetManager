import AppKit
import Foundation
import SwiftUI

enum MarqueeSelectionMode {
    case replace
    case add
    case toggle
}

extension LibraryStore {
    // MARK: - Multi-Selection

    var hasMultipleSelection: Bool { selectedAssetIDs.count > 1 }

    /// Selected items in the current view's display order (O(1) for single select, O(N) for multi).
    var selectedAssets: [AssetItem] {
        guard !selectedAssetIDs.isEmpty else { return [] }
        if selectedAssetIDs.count == 1, let only = selectedAsset {
            return [only]
        }
        let ids = selectedAssetIDs
        return filteredAssets.filter { ids.contains($0.id) }
    }

    func clearSelection() {
        guard selectedAssetID != nil || !selectedAssetIDs.isEmpty || selectionAnchorID != nil else { return }
        isUpdatingSelectionSet = true
        selectedAssetIDs = []
        selectedAssetID = nil
        selectionAnchorID = nil
        isUpdatingSelectionSet = false
    }

    func selectSingleAsset(_ id: String) {
        isUpdatingSelectionSet = true
        if selectedAssetIDs.count != 1 || !selectedAssetIDs.contains(id) {
            selectedAssetIDs = [id]
        }
        selectedAssetID = id
        selectionAnchorID = id
        isUpdatingSelectionSet = false
    }

    /// ⌘-click: toggles `id` in or out of the current selection.
    func toggleAssetSelection(_ id: String) {
        var next = selectedAssetIDs
        if next.contains(id) {
            next.remove(id)
            isUpdatingSelectionSet = true
            selectedAssetIDs = next
            if selectedAssetID == id {
                selectedAssetID = next.first
            }
            if selectionAnchorID == id {
                selectionAnchorID = selectedAssetID
            }
            isUpdatingSelectionSet = false
        } else {
            next.insert(id)
            isUpdatingSelectionSet = true
            selectedAssetIDs = next
            selectedAssetID = id
            selectionAnchorID = id
            isUpdatingSelectionSet = false
        }
    }

    /// Shift-click / Shift+Arrow: selects the contiguous range in `filteredAssets` from
    /// `selectionAnchorID` (falling back to `selectedAssetID`) through `targetID`, keeping the
    /// original anchor intact so repeated Shift-clicks pivot cleanly around it (Finder / Photos style).
    func selectAssetRange(to targetID: String) {
        let items = filteredAssets
        guard !items.isEmpty else { return }
        let anchorID = selectionAnchorID ?? selectedAssetID ?? targetID
        let indexLookup: (String) -> Int? = { id in
            if let cached = self.drag.cachedLayout,
               cached.key.listVersion == self.listVersion,
               let fast = cached.indexByID[id],
               items.indices.contains(fast),
               items[fast].id == id {
                return fast
            }
            return items.firstIndex(where: { $0.id == id })
        }
        guard let targetIdx = indexLookup(targetID) else { return }
        let anchorIdx = indexLookup(anchorID) ?? targetIdx
        let lo = min(anchorIdx, targetIdx)
        let hi = max(anchorIdx, targetIdx)
        var next = Set<String>()
        next.reserveCapacity(hi - lo + 1)
        for i in lo...hi {
            next.insert(items[i].id)
        }
        isUpdatingSelectionSet = true
        selectedAssetIDs = next
        selectedAssetID = targetID
        if selectionAnchorID == nil {
            selectionAnchorID = items[anchorIdx].id
        }
        isUpdatingSelectionSet = false
    }

    /// ⌘A: selects all items in the current view.
    func selectAllFilteredAssets() {
        let items = filteredAssets
        guard !items.isEmpty else { return }
        let allIDs = Set(items.map(\.id))
        isUpdatingSelectionSet = true
        selectedAssetIDs = allIDs
        if let cur = selectedAssetID, allIDs.contains(cur) {
            // keep current primary focus
        } else {
            selectedAssetID = items[0].id
        }
        if selectionAnchorID == nil {
            selectionAnchorID = items[0].id
        }
        isUpdatingSelectionSet = false
    }

    /// Updates selection live while dragging a marquee box on the grid canvas.
    func applyMarqueeSelection(
        intersectedIDs: Set<String>,
        baseIDs: Set<String>,
        mode: MarqueeSelectionMode,
        leadID: String?
    ) {
        let next: Set<String>
        switch mode {
        case .replace:
            next = intersectedIDs
        case .add:
            next = baseIDs.union(intersectedIDs)
        case .toggle:
            next = baseIDs.symmetricDifference(intersectedIDs)
        }
        guard next != selectedAssetIDs else { return }
        isUpdatingSelectionSet = true
        selectedAssetIDs = next
        if let leadID, next.contains(leadID) {
            selectedAssetID = leadID
        } else if let cur = selectedAssetID, next.contains(cur) {
            // keep current primary focus
        } else {
            selectedAssetID = next.first
        }
        if selectionAnchorID == nil || !next.contains(selectionAnchorID!) {
            selectionAnchorID = selectedAssetID
        }
        isUpdatingSelectionSet = false
    }

    // MARK: - Batch Actions

    func toggleFavorites(_ items: [AssetItem]) {
        guard !items.isEmpty else { return }
        if items.count == 1 {
            toggleFavorite(items[0])
            return
        }
        let favTitle = builtInTitle(for: .favorites)
        let allFav = items.allSatisfy { favoritePaths.contains($0.id) }
        if allFav {
            let removed = items.map(\.id)
            for p in removed { favoritePaths.remove(p) }
            catalog.saveFavorites(favoritePaths)
            markBoardFavoritesChanged(forPaths: removed)
            showToast("Removed \(removed.count) items from \(favTitle)", icon: "star", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                for p in removed { self.favoritePaths.insert(p) }
                self.catalog.saveFavorites(self.favoritePaths)
                self.markBoardFavoritesChanged(forPaths: removed)
                self.showToast("Restored \(removed.count) items to \(favTitle)", icon: "star.fill")
            }
        } else {
            let added = items.map(\.id).filter { !favoritePaths.contains($0) }
            guard !added.isEmpty else { return }
            for p in added { favoritePaths.insert(p) }
            catalog.saveFavorites(favoritePaths)
            markBoardFavoritesChanged(forPaths: added)
            showToast("Added \(added.count) items to \(favTitle)", icon: "star.fill", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                for p in added { self.favoritePaths.remove(p) }
                self.catalog.saveFavorites(self.favoritePaths)
                self.markBoardFavoritesChanged(forPaths: added)
                self.showToast("Removed \(added.count) items from \(favTitle)", icon: "star")
            }
        }
    }

    func addFavoritesByPaths(_ paths: [String]) {
        let favTitle = builtInTitle(for: .favorites)
        let added = paths.filter { !favoritePaths.contains($0) }
        guard !added.isEmpty else {
            showToast("Already in \(favTitle)", icon: "star.fill")
            return
        }
        if added.count == 1 {
            addFavoriteByPath(added[0])
            return
        }
        for p in added { favoritePaths.insert(p) }
        catalog.saveFavorites(favoritePaths)
        markBoardFavoritesChanged(forPaths: added)
        showToast("Added \(added.count) items to \(favTitle)", icon: "star.fill", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            for p in added { self.favoritePaths.remove(p) }
            self.catalog.saveFavorites(self.favoritePaths)
            self.markBoardFavoritesChanged(forPaths: added)
            self.showToast("Removed \(added.count) items from \(favTitle)", icon: "star")
        }
    }

    func addAssets(_ paths: [String], toLibraryFolder folderID: UUID) {
        guard let idx = libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
        let existing = Set(libraryFolders[idx].assetPaths)
        let added = paths.filter { !existing.contains($0) }
        let folderName = libraryFolders[idx].name
        guard !added.isEmpty else {
            showToast("Already in \(folderName)", icon: "folder")
            return
        }
        if added.count == 1 {
            addAsset(added[0], toLibraryFolder: folderID)
            return
        }
        libraryFolders[idx].assetPaths.append(contentsOf: added)
        persistLibrarySidebar()
        showToast("Added \(added.count) items to \(folderName)", icon: "folder.badge.plus", undoLabel: "Undo") { [weak self] in
            guard let self, let i = self.libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
            let removeSet = Set(added)
            self.libraryFolders[i].assetPaths.removeAll { removeSet.contains($0) }
            self.persistLibrarySidebar()
            self.showToast("Removed \(added.count) items from \(folderName)", icon: "folder")
        }
    }

    func removeAssets(_ paths: [String], fromLibraryFolder folderID: UUID) {
        guard let idx = libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
        let removeSet = Set(paths)
        let removed = libraryFolders[idx].assetPaths.filter { removeSet.contains($0) }
        guard !removed.isEmpty else { return }
        if removed.count == 1 {
            removeAsset(removed[0], fromLibraryFolder: folderID)
            return
        }
        let folderName = libraryFolders[idx].name
        libraryFolders[idx].assetPaths.removeAll { removeSet.contains($0) }
        persistLibrarySidebar()
        showToast("Removed \(removed.count) items from \(folderName)", icon: "folder.badge.minus", undoLabel: "Undo") { [weak self] in
            guard let self, let i = self.libraryFolders.firstIndex(where: { $0.id == folderID }) else { return }
            let cur = Set(self.libraryFolders[i].assetPaths)
            self.libraryFolders[i].assetPaths.append(contentsOf: removed.filter { !cur.contains($0) })
            self.persistLibrarySidebar()
            self.showToast("Restored \(removed.count) items to \(folderName)", icon: "arrow.uturn.backward")
        }
    }

    func revealInFinder(_ items: [AssetItem]) {
        let urls = items.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func copyPaths(_ items: [AssetItem]) {
        guard !items.isEmpty else { return }
        if items.count == 1 {
            copyPath(items[0])
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(items.map(\.url.path).joined(separator: "\n"), forType: .string)
        showToast("Copied \(items.count) paths", icon: "doc.on.doc")
    }

    func trashItems(_ items: [AssetItem]) {
        guard !items.isEmpty else { return }
        if items.count == 1 {
            trashItem(items[0])
            return
        }
        let alert = NSAlert()
        alert.messageText = "Move \(items.count) items to Trash?"
        alert.informativeText = "These files will be moved to the Trash on their storage volume."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var trashedEntries: [(item: AssetItem, movedTo: URL?, wasFav: Bool, folderIDs: [UUID])] = []
        var removedIDs = Set<String>()
        var favChanged = false
        var foldersChanged = false

        for item in items {
            do {
                var trashedURL: NSURL?
                try FileManager.default.trashItem(at: item.url, resultingItemURL: &trashedURL)
                scanGenerationByRoot[item.rootID, default: 0] += 1
                removedIDs.insert(item.id)
                let wasFav = favoritePaths.remove(item.url.path) != nil
                if wasFav { favChanged = true }
                var folderIDs: [UUID] = []
                for idx in libraryFolders.indices {
                    if libraryFolders[idx].assetPaths.contains(item.url.path) {
                        folderIDs.append(libraryFolders[idx].id)
                        libraryFolders[idx].assetPaths.removeAll { $0 == item.url.path }
                        foldersChanged = true
                    }
                }
                trashedEntries.append((item, trashedURL as URL?, wasFav, folderIDs))
            } catch {
                // Continue trashing remaining items; report count accurately below.
            }
        }
        guard !trashedEntries.isEmpty else {
            showToast("Couldn't move items to Trash", icon: "exclamationmark.triangle", isError: true)
            return
        }

        allAssets.removeAll { removedIDs.contains($0.id) }
        if favChanged {
            catalog.saveFavorites(favoritePaths)
            markBoardFavoritesChanged(forPaths: trashedEntries.filter(\.wasFav).map(\.item.url.path))
        }
        if foldersChanged { persistLibrarySidebar() }
        catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)
        if !selectedAssetIDs.isDisjoint(with: removedIDs) {
            clearSelection()
        }
        if let lb = lightboxAssetID, removedIDs.contains(lb) {
            endHeroZoomNow()
            lightboxAssetID = nil
        }

        let restorable = trashedEntries.filter { $0.movedTo != nil }
        if !restorable.isEmpty {
            showToast("Moved \(trashedEntries.count) items to Trash", icon: "trash", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                var restoredCount = 0
                var didFav = false
                var didFolders = false
                for entry in restorable {
                    guard let movedTo = entry.movedTo else { continue }
                    do {
                        try FileManager.default.moveItem(at: movedTo, to: entry.item.url)
                        restoredCount += 1
                        guard self.roots.contains(where: { $0.id == entry.item.rootID }) else { continue }
                        self.scanGenerationByRoot[entry.item.rootID, default: 0] += 1
                        if !self.allAssets.contains(where: { $0.id == entry.item.id }) {
                            self.allAssets.append(entry.item)
                        }
                        if entry.wasFav {
                            self.favoritePaths.insert(entry.item.url.path)
                            didFav = true
                        }
                        for fid in entry.folderIDs {
                            if let i = self.libraryFolders.firstIndex(where: { $0.id == fid }),
                               !self.libraryFolders[i].assetPaths.contains(entry.item.url.path) {
                                self.libraryFolders[i].assetPaths.append(entry.item.url.path)
                                didFolders = true
                            }
                        }
                    } catch {}
                }
                if restoredCount > 0 {
                    self.allAssets.sort { $0.dateModified != $1.dateModified ? $0.dateModified > $1.dateModified : $0.id < $1.id }
                    if didFav {
                        self.catalog.saveFavorites(self.favoritePaths)
                        self.markBoardFavoritesChanged(forPaths: restorable.filter(\.wasFav).map(\.item.url.path))
                    }
                    if didFolders { self.persistLibrarySidebar() }
                    self.catalog.replaceAllAssets(self.allAssets, subfolders: self.subfoldersByRoot)
                    self.showToast("Restored \(restoredCount) items", icon: "arrow.uturn.backward")
                } else {
                    self.showToast("Couldn't restore files", icon: "exclamationmark.triangle", isError: true)
                }
            }
        } else {
            showToast("Moved \(trashedEntries.count) items to Trash", icon: "trash")
        }
    }
}
