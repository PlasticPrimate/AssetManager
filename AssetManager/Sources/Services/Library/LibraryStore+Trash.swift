import AppKit
import Foundation

extension LibraryStore {
    struct TrashBreakdown: Equatable, Sendable {
        let local: [AssetItem]
        let nas: [AssetItem]

        var totalCount: Int { local.count + nas.count }
    }

    struct EmptyTrashResult: Equatable, Sendable {
        let localRemoved: Int
        let nasRemoved: Int
        let nasSkippedReadOnly: Int
        let failed: Int
    }

    /// Live trashed assets currently present in the catalog.
    var trashedAssets: [AssetItem] {
        guard !trashedPaths.isEmpty else { return [] }
        return allAssets.filter { trashedPaths.contains($0.id) }
    }

    /// Live count of trashed assets currently present in the catalog.
    var trashedCount: Int {
        guard !trashedPaths.isEmpty else { return 0 }
        rebuildLookupsIfNeeded()
        var count = 0
        for path in trashedPaths where cachedByID[path] != nil {
            count += 1
        }
        return count
    }

    /// Live count of non-trashed assets for the sidebar `All Assets` row.
    var activeAssetsCount: Int {
        max(0, allAssets.count - trashedCount)
    }

    func isTrashed(_ item: AssetItem) -> Bool {
        trashedPaths.contains(item.id)
    }

    func isOnNAS(_ item: AssetItem) -> Bool {
        usesVirtualRename(for: item)
    }

    func trashBreakdown(for items: [AssetItem]) -> TrashBreakdown {
        var local: [AssetItem] = []
        var nas: [AssetItem] = []
        for item in items {
            if isOnNAS(item) {
                nas.append(item)
            } else {
                local.append(item)
            }
        }
        return TrashBreakdown(local: local, nas: nas)
    }

    func persistTrashedPaths() {
        catalog.saveTrashedPaths(trashedPaths)
    }

    /// Moves one or more assets into AssetManager's in-app Soft Trash without touching disk.
    /// Shows an Undo toast so accidental deletes are reversed in one click.
    func moveToTrash(_ items: [AssetItem]) {
        let fresh = items.filter { !trashedPaths.contains($0.id) }
        guard !fresh.isEmpty else { return }
        let addedIDs = Set(fresh.map(\.id))
        trashedPaths.formUnion(addedIDs)
        persistTrashedPaths()

        // Clear trashed items from active selection / Lightbox.
        let remaining = selectedAssetIDs.subtracting(addedIDs)
        if remaining.isEmpty {
            clearSelection()
        } else {
            selectedAssetIDs = remaining
            if let primary = selectedAssetID, addedIDs.contains(primary) {
                selectedAssetID = remaining.first
            }
        }
        if let activeLB = lightboxAssetID, addedIDs.contains(activeLB) {
            closeLightbox()
        }

        let label = fresh.count == 1 ? "Moved to Trash" : "Moved \(fresh.count) items to Trash"
        showToast(label, icon: "trash", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            self.trashedPaths.subtract(addedIDs)
            self.persistTrashedPaths()
            self.showToast(
                fresh.count == 1 ? "Restored from Trash" : "Restored \(fresh.count) items",
                icon: "arrow.uturn.backward"
            )
        }
    }

    func moveToTrash(assetIDs: [String]) {
        rebuildLookupsIfNeeded()
        let items = assetIDs.compactMap { cachedByID[$0] }
        moveToTrash(items)
    }

    /// Restores specific items from Trash back to their original views.
    func restoreFromTrash(_ items: [AssetItem]) {
        let ids = Set(items.map(\.id)).intersection(trashedPaths)
        guard !ids.isEmpty else { return }
        trashedPaths.subtract(ids)
        persistTrashedPaths()
        let remaining = selectedAssetIDs.subtracting(ids)
        if remaining.isEmpty { clearSelection() } else { selectedAssetIDs = remaining }
        if let activeLB = lightboxAssetID, ids.contains(activeLB) {
            closeLightbox()
        }
        showToast(
            ids.count == 1 ? "Restored from Trash" : "Restored \(ids.count) items",
            icon: "arrow.uturn.backward"
        )
    }

    func restoreAllTrash() {
        let items = trashedAssets
        guard !items.isEmpty else {
            if !trashedPaths.isEmpty {
                trashedPaths.removeAll()
                persistTrashedPaths()
            }
            return
        }
        restoreFromTrash(items)
    }

    /// Permanently empties Trash (or a specific subset of trashed items):
    /// - Local Mac / external SSD files move safely to the macOS system Trash (`FileManager.trashItem`).
    /// - NAS (`kind == .smb`) files are NEVER touched when `nasReadOnly == true`; when `nasReadOnly == false`,
    ///   they are removed only after explicit user confirmation.
    /// - Directories are strictly refused so a bug or stale path can never delete a folder.
    @discardableResult
    func emptyTrash(items targetItems: [AssetItem]? = nil) async -> EmptyTrashResult {
        let candidates = (targetItems ?? trashedAssets).filter { trashedPaths.contains($0.id) }
        guard !candidates.isEmpty else {
            return EmptyTrashResult(localRemoved: 0, nasRemoved: 0, nasSkippedReadOnly: 0, failed: 0)
        }

        let breakdown = trashBreakdown(for: candidates)
        let allowNASDelete = !nasReadOnly
        let localTargets = breakdown.local
        let nasTargets = allowNASDelete ? breakdown.nas : []
        let skippedNASCount = allowNASDelete ? 0 : breakdown.nas.count

        let outcome = await Task.detached(priority: .userInitiated) { () -> (removedIDs: Set<String>, localRemoved: Int, nasRemoved: Int, failed: Int) in
            let fm = FileManager.default
            var removedIDs = Set<String>()
            var localRemoved = 0
            var nasRemoved = 0
            var failed = 0

            for item in localTargets {
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: item.url.path, isDirectory: &isDir) {
                    // Already gone on disk — clean up the catalog entry.
                    removedIDs.insert(item.id)
                    localRemoved += 1
                    continue
                }
                guard !isDir.boolValue else {
                    failed += 1
                    continue
                }
                do {
                    try fm.trashItem(at: item.url, resultingItemURL: nil)
                    removedIDs.insert(item.id)
                    localRemoved += 1
                } catch {
                    failed += 1
                }
            }

            for item in nasTargets {
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: item.url.path, isDirectory: &isDir) {
                    removedIDs.insert(item.id)
                    nasRemoved += 1
                    continue
                }
                guard !isDir.boolValue else {
                    failed += 1
                    continue
                }
                do {
                    try fm.removeItem(at: item.url)
                    removedIDs.insert(item.id)
                    nasRemoved += 1
                } catch {
                    failed += 1
                }
            }

            return (removedIDs, localRemoved, nasRemoved, failed)
        }.value

        if !outcome.removedIDs.isEmpty {
            trashedPaths.subtract(outcome.removedIDs)
            persistTrashedPaths()

            let prevFavCount = favoritePaths.count
            favoritePaths.subtract(outcome.removedIDs)
            if favoritePaths.count != prevFavCount {
                catalog.saveFavorites(favoritePaths)
            }

            allAssets.removeAll { outcome.removedIDs.contains($0.id) }
            catalog.replaceAllAssets(allAssets, subfolders: subfoldersByRoot)

            let remainingSel = selectedAssetIDs.subtracting(outcome.removedIDs)
            if remainingSel.isEmpty { clearSelection() } else { selectedAssetIDs = remainingSel }
            if let activeLB = lightboxAssetID, outcome.removedIDs.contains(activeLB) {
                closeLightbox()
            }
        }

        let totalRemoved = outcome.localRemoved + outcome.nasRemoved
        if outcome.failed > 0 {
            showToast(
                "Removed \(totalRemoved) · \(outcome.failed) couldn't be removed",
                icon: "exclamationmark.triangle",
                isError: true
            )
        } else if totalRemoved > 0 && skippedNASCount > 0 {
            showToast(
                "Moved \(outcome.localRemoved) local \(outcome.localRemoved == 1 ? "file" : "files") to macOS Trash · \(skippedNASCount) NAS kept (read-only)",
                icon: "trash"
            )
        } else if totalRemoved > 0 {
            showToast(
                totalRemoved == 1 ? "Emptied 1 item from Trash" : "Emptied \(totalRemoved) items from Trash",
                icon: "trash"
            )
        } else if skippedNASCount > 0 {
            showToast(
                "NAS read-only is on — \(skippedNASCount) NAS \(skippedNASCount == 1 ? "file" : "files") untouched",
                icon: "lock.shield"
            )
        }

        return EmptyTrashResult(
            localRemoved: outcome.localRemoved,
            nasRemoved: outcome.nasRemoved,
            nasSkippedReadOnly: skippedNASCount,
            failed: outcome.failed
        )
    }
}
