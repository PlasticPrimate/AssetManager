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
        let refusedForSafety: Int
        let failed: Int
    }

    /// Fail-closed pre-deletion verdict verified against live disk metadata and mounted volume state.
    enum TrashDeletionGuardVerdict: Equatable, Sendable {
        case allowLocalTrash
        case allowNASDelete
        case skipMissing
        case skipNASReadOnly
        case refuse(reason: String)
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

    /// Independent, fail-closed safety check run immediately before any deletion on disk:
    /// 1. Verifies the file belongs to a known root and sits strictly inside that root's path.
    /// 2. Refuses directories, symlinks, and non-regular files.
    /// 3. Verifies live file size and modification date match the trashed `AssetItem` so a replacement
    ///    file written at the same filename can never be deleted by mistake.
    /// 4. Independently verifies live OS volume locality (`volumeIsLocal`) — never trusting saved root
    ///    metadata alone. Refuses deletion whenever volume verification is unavailable or ambiguous,
    ///    even if `nasReadOnly` is disabled.
    nonisolated static func evaluateTrashDeletionGuard(
        item: AssetItem,
        root: StorageRoot?,
        nasReadOnly: Bool,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) -> TrashDeletionGuardVerdict {
        // 1. Root membership & strict containment check.
        guard let root else {
            return .refuse(reason: "unverified root")
        }
        let normRoot = StorageDeviceResolver.normalizePath(root.path)
        let normFile = StorageDeviceResolver.normalizePath(item.url.path)
        guard StorageDeviceResolver.isPath(normFile, inside: normRoot) else {
            return .refuse(reason: "path outside storage root")
        }

        // 2. Existence & file-type check (never delete folders or symlinks).
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: item.url.path, isDirectory: &isDir) {
            return .skipMissing
        }
        if isDir.boolValue {
            return .refuse(reason: "directory")
        }
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .volumeIsLocalKey
        ]
        guard let vals = try? item.url.resourceValues(forKeys: keys) else {
            return .refuse(reason: "unreadable file metadata")
        }
        if vals.isSymbolicLink == true {
            return .refuse(reason: "symbolic link")
        }
        guard vals.isDirectory != true, vals.isRegularFile == true else {
            return .refuse(reason: "not a regular file")
        }

        // 3. File identity check (size + mtime) prevents deleting a replacement file at the same path.
        guard let liveSize = vals.fileSize, Int64(liveSize) == item.fileSize else {
            return .refuse(reason: "file size changed on disk")
        }
        guard let liveMod = vals.contentModificationDate,
              abs(liveMod.timeIntervalSince(item.dateModified)) <= 2.0 else {
            return .refuse(reason: "file modified date changed on disk")
        }

        // 4. Independent live OS volume check (fail-closed if macOS cannot verify volume locality).
        let liveVolumeIsLocal: Bool? = liveVolumeIsLocalOverride ?? vals.volumeIsLocal
        guard let isLocalVolume = liveVolumeIsLocal else {
            return .refuse(reason: "unverified mounted volume")
        }

        let isNetworkTarget = (root.kind == .smb) || !isLocalVolume
        if isNetworkTarget {
            return nasReadOnly ? .skipNASReadOnly : .allowNASDelete
        }

        // Suspicious mismatch: path under /Volumes/ claiming to be a local root.
        if normFile.hasPrefix("/Volumes/") && root.kind == .local {
            return .refuse(reason: "ambiguous /Volumes/ root classification")
        }

        return .allowLocalTrash
    }

    /// Permanently empties Trash (or a specific subset of trashed items) through `evaluateTrashDeletionGuard`:
    /// - Local Mac / external SSD files move safely to the macOS system Trash (`FileManager.trashItem`).
    /// - NAS / network files are strictly blocked when `nasReadOnly == true`; when `nasReadOnly == false`,
    ///   they are removed only after explicit user confirmation and passing every safety guard.
    @discardableResult
    func emptyTrash(
        items targetItems: [AssetItem]? = nil,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) async -> EmptyTrashResult {
        let candidates = (targetItems ?? trashedAssets).filter { trashedPaths.contains($0.id) }
        guard !candidates.isEmpty else {
            return EmptyTrashResult(localRemoved: 0, nasRemoved: 0, nasSkippedReadOnly: 0, refusedForSafety: 0, failed: 0)
        }

        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let readOnly = nasReadOnly

        let outcome = await Task.detached(priority: .userInitiated) { () -> (
            removedIDs: Set<String>,
            localRemoved: Int,
            nasRemoved: Int,
            nasSkippedReadOnly: Int,
            refusedForSafety: Int,
            failed: Int
        ) in
            let fm = FileManager.default
            var removedIDs = Set<String>()
            var localRemoved = 0
            var nasRemoved = 0
            var nasSkippedReadOnly = 0
            var refusedForSafety = 0
            var failed = 0

            for item in candidates {
                let verdict = Self.evaluateTrashDeletionGuard(
                    item: item,
                    root: rootsByID[item.rootID],
                    nasReadOnly: readOnly,
                    liveVolumeIsLocalOverride: liveVolumeIsLocalOverride
                )
                switch verdict {
                case .skipMissing:
                    removedIDs.insert(item.id)
                    if rootsByID[item.rootID]?.kind == .smb {
                        nasRemoved += 1
                    } else {
                        localRemoved += 1
                    }
                case .skipNASReadOnly:
                    nasSkippedReadOnly += 1
                case .refuse:
                    refusedForSafety += 1
                case .allowLocalTrash:
                    do {
                        try fm.trashItem(at: item.url, resultingItemURL: nil)
                        removedIDs.insert(item.id)
                        localRemoved += 1
                    } catch {
                        failed += 1
                    }
                case .allowNASDelete:
                    do {
                        try fm.removeItem(at: item.url)
                        removedIDs.insert(item.id)
                        nasRemoved += 1
                    } catch {
                        failed += 1
                    }
                }
            }

            return (removedIDs, localRemoved, nasRemoved, nasSkippedReadOnly, refusedForSafety, failed)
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
        if outcome.refusedForSafety > 0 {
            showToast(
                "Skipped \(outcome.refusedForSafety) \(outcome.refusedForSafety == 1 ? "file" : "files") that changed or couldn't be verified",
                icon: "lock.shield",
                isError: true
            )
        } else if outcome.failed > 0 {
            showToast(
                "Removed \(totalRemoved) · \(outcome.failed) couldn't be removed",
                icon: "exclamationmark.triangle",
                isError: true
            )
        } else if totalRemoved > 0 && outcome.nasSkippedReadOnly > 0 {
            showToast(
                "Moved \(outcome.localRemoved) local \(outcome.localRemoved == 1 ? "file" : "files") to macOS Trash · \(outcome.nasSkippedReadOnly) NAS kept (read-only)",
                icon: "trash"
            )
        } else if totalRemoved > 0 {
            showToast(
                totalRemoved == 1 ? "Emptied 1 item from Trash" : "Emptied \(totalRemoved) items from Trash",
                icon: "trash"
            )
        } else if outcome.nasSkippedReadOnly > 0 {
            showToast(
                "NAS read-only is on — \(outcome.nasSkippedReadOnly) NAS \(outcome.nasSkippedReadOnly == 1 ? "file" : "files") untouched",
                icon: "lock.shield"
            )
        }

        return EmptyTrashResult(
            localRemoved: outcome.localRemoved,
            nasRemoved: outcome.nasRemoved,
            nasSkippedReadOnly: outcome.nasSkippedReadOnly,
            refusedForSafety: outcome.refusedForSafety,
            failed: outcome.failed
        )
    }
}
