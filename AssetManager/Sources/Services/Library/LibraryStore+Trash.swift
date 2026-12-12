import AppKit
import CryptoKit
import Darwin
import Foundation

extension TrashFileSnapshot {
    /// Captures the file's real disk identity via `lstat` + `O_NOFOLLOW` head/tail SHA-256 read.
    /// Returns `nil` for missing files, directories, symlinks, or unreadable files.
    nonisolated static func capture(at url: URL) -> TrashFileSnapshot? {
        let path = url.path
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var fst = stat()
        guard fstat(fd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFREG,
              fst.st_dev == st.st_dev,
              fst.st_ino == st.st_ino else {
            return nil
        }

        let size = Int64(fst.st_size)
        var hasher = SHA256()
        var sizeLE = size.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        let chunkSize = 4096
        var buf = [UInt8](repeating: 0, count: chunkSize)
        if size > 0 {
            let headLen = Int(min(Int64(chunkSize), size))
            let headRead = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.pread(fd, base, headLen, 0)
            }
            guard headRead == headLen else { return nil }
            hasher.update(data: buf[0..<headRead])

            if size > Int64(chunkSize) {
                let tailOffset = off_t(size - Int64(chunkSize))
                let tailRead = buf.withUnsafeMutableBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return Darwin.pread(fd, base, chunkSize, tailOffset)
                }
                guard tailRead == chunkSize else { return nil }
                hasher.update(data: buf[0..<tailRead])
            }
        }

        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return TrashFileSnapshot(
            fileSize: size,
            mtimeSec: Int64(fst.st_mtimespec.tv_sec),
            mtimeNsec: Int64(fst.st_mtimespec.tv_nsec),
            deviceID: Int64(fst.st_dev),
            inode: UInt64(fst.st_ino),
            contentHash: hex
        )
    }
}

extension LibraryStore {
    struct TrashBreakdown: Equatable, Sendable {
        let local: [AssetItem]
        let nas: [AssetItem]

        var totalCount: Int { local.count + nas.count }
    }

    struct TrashPreflightSummary: Equatable, Sendable {
        let localItems: [AssetItem]
        let nasItems: [AssetItem]
        let nasSkippedReadOnlyItems: [AssetItem]
        let refusedCount: Int
        let missingCount: Int
    }

    struct EmptyTrashResult: Equatable, Sendable {
        let localRemoved: Int
        let nasRemoved: Int
        let nasSkippedReadOnly: Int
        let refusedForSafety: Int
        let failed: Int
    }

    /// Fail-closed pre-deletion verdict verified against live disk metadata, canonical path containment,
    /// frozen trash-time identity snapshot, and live OS mounted volume locality.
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
        catalog.saveTrashedPaths(trashedPaths, snapshots: trashedSnapshotsByPath)
    }

    /// Moves one or more assets into AssetManager's in-app Soft Trash without touching disk.
    /// Freezes each file's disk identity snapshot (`TrashFileSnapshot`) at the moment it enters Trash
    /// so later refreshes or replacement files at the same path can never pass Empty Trash verification.
    func moveToTrash(_ items: [AssetItem]) {
        let fresh = items.filter { !trashedPaths.contains($0.id) }
        guard !fresh.isEmpty else { return }
        let addedIDs = Set(fresh.map(\.id))
        var capturedSnapshots: [String: TrashFileSnapshot] = [:]
        for item in fresh {
            if let snap = TrashFileSnapshot.capture(at: item.url) {
                capturedSnapshots[item.id] = snap
            }
        }
        for (path, snap) in capturedSnapshots {
            trashedSnapshotsByPath[path] = snap
        }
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
            for id in addedIDs { self.trashedSnapshotsByPath.removeValue(forKey: id) }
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
        for id in ids { trashedSnapshotsByPath.removeValue(forKey: id) }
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
                trashedSnapshotsByPath.removeAll()
                persistTrashedPaths()
            }
            return
        }
        restoreFromTrash(items)
    }

    /// Resolves a filesystem path via POSIX `realpath`, returning `nil` if any component cannot be resolved.
    private nonisolated static func realPathString(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(resolved) }
        return StorageDeviceResolver.normalizePath(String(cString: resolved))
    }

    /// Independent, fail-closed safety check run immediately before any deletion on disk:
    /// 1. Verifies the file belongs to a known root, walks every intermediate parent directory strictly
    ///    below the root via `lstat` to block linked parent folders, and verifies the canonical `realpath`
    ///    of the file sits strictly inside the canonical `realpath` of the root.
    /// 2. Refuses directories, symlinks, and non-regular files.
    /// 3. Requires a frozen `TrashFileSnapshot` captured when the item entered Trash and verifies exact
    ///    `(fileSize, mtimeSec, mtimeNsec, inode, contentHash)` against the live file on disk —
    ///    blocking same-size replacements AND replacements followed by a library refresh.
    /// 4. Independently verifies live OS volume locality (`volumeIsLocal`) — refusing deletion if
    ///    unverifiable even when `nasReadOnly == false`, and refusing permanent NAS deletion unless
    ///    `confirmedAllowPermanentNASDelete == true`.
    nonisolated static func evaluateTrashDeletionGuard(
        item: AssetItem,
        root: StorageRoot?,
        expectedSnapshot: TrashFileSnapshot?,
        nasReadOnly: Bool,
        confirmedAllowPermanentNASDelete: Bool = true,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) -> TrashDeletionGuardVerdict {
        // 1. Root membership, lexical containment, intermediate symlink-parent walk, and realpath containment.
        guard let root else {
            return .refuse(reason: "unverified root")
        }
        let normRoot = StorageDeviceResolver.normalizePath(root.path)
        let normFile = StorageDeviceResolver.normalizePath(item.url.path)
        guard StorageDeviceResolver.isPath(normFile, inside: normRoot) else {
            return .refuse(reason: "path outside storage root")
        }

        // Walk every intermediate directory strictly below `normRoot` via `lstat` so a linked parent
        // folder inside the library can never redirect deletion outside (or elsewhere inside) the root.
        let relPath = String(normFile.dropFirst(normRoot.count + 1))
        let components = relPath.split(separator: "/").map(String.init)
        guard !components.isEmpty else {
            return .refuse(reason: "invalid relative path")
        }
        if components.count > 1 {
            var cursor = normRoot
            for dirPart in components.dropLast() {
                if dirPart == "." || dirPart == ".." || dirPart.isEmpty {
                    return .refuse(reason: "invalid path component")
                }
                cursor += "/" + dirPart
                var dirStat = stat()
                if lstat(cursor, &dirStat) != 0 {
                    return errno == ENOENT ? .skipMissing : .refuse(reason: "unreadable parent directory")
                }
                if (dirStat.st_mode & S_IFMT) == S_IFLNK {
                    return .refuse(reason: "linked parent folder")
                }
                guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                    return .refuse(reason: "non-directory parent")
                }
            }
        }

        // 2. Existence & file-type check via `lstat` (never follows a symlink at the final path).
        var fileStat = stat()
        if lstat(normFile, &fileStat) != 0 {
            return errno == ENOENT ? .skipMissing : .refuse(reason: "unreadable file stat")
        }
        let fileType = fileStat.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return .refuse(reason: "symbolic link")
        }
        if fileType == S_IFDIR {
            return .refuse(reason: "directory")
        }
        guard fileType == S_IFREG else {
            return .refuse(reason: "not a regular file")
        }

        // Canonical `realpath` containment check on BOTH the root and the file's parent directory.
        guard let canonicalRoot = realPathString(normRoot),
              let canonicalParent = realPathString((normFile as NSString).deletingLastPathComponent) else {
            return .refuse(reason: "unresolvable canonical path")
        }
        let canonicalFile = StorageDeviceResolver.normalizePath(canonicalParent + "/" + components.last!)
        guard StorageDeviceResolver.isPath(canonicalFile, inside: canonicalRoot) else {
            return .refuse(reason: "canonical path escapes storage root")
        }

        // 3. Frozen trash-time file identity verification (fail-closed if snapshot is missing or mismatched).
        guard let expectedSnapshot else {
            return .refuse(reason: "missing trash identity snapshot")
        }
        guard let liveSnapshot = TrashFileSnapshot.capture(at: URL(fileURLWithPath: canonicalFile)) else {
            return .refuse(reason: "unreadable live file snapshot")
        }
        guard liveSnapshot.fileSize == expectedSnapshot.fileSize
                && liveSnapshot.mtimeSec == expectedSnapshot.mtimeSec
                && liveSnapshot.mtimeNsec == expectedSnapshot.mtimeNsec
                && liveSnapshot.inode == expectedSnapshot.inode
                && liveSnapshot.contentHash == expectedSnapshot.contentHash else {
            return .refuse(reason: "file identity changed on disk")
        }

        // 4. Independent live OS volume locality check on the canonical path (fail-closed if nil).
        let liveVolumeIsLocal: Bool? = liveVolumeIsLocalOverride ?? (
            try? URL(fileURLWithPath: canonicalFile).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
        )
        guard let isLocalVolume = liveVolumeIsLocal else {
            return .refuse(reason: "unverified mounted volume")
        }

        let isNetworkTarget = (root.kind == .smb) || !isLocalVolume
        if isNetworkTarget {
            if nasReadOnly {
                return .skipNASReadOnly
            }
            guard confirmedAllowPermanentNASDelete else {
                return .refuse(reason: "permanent NAS deletion not confirmed")
            }
            return .allowNASDelete
        }

        // Suspicious mismatch: path under /Volumes/ claiming to be a local root.
        if canonicalFile.hasPrefix("/Volumes/") && root.kind == .local {
            return .refuse(reason: "ambiguous /Volumes/ root classification")
        }

        return .allowLocalTrash
    }

    /// Runs the exact same live fail-closed deletion guard off the main thread BEFORE showing the
    /// Empty Trash confirmation dialog, so the dialog's local vs. permanent-NAS counts always match
    /// the actual mounted drive and verified files.
    func preflightEmptyTrash(
        items targetItems: [AssetItem]? = nil,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) async -> TrashPreflightSummary {
        let candidates = (targetItems ?? trashedAssets).filter { trashedPaths.contains($0.id) }
        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let snapshotsByPath = trashedSnapshotsByPath
        let readOnly = nasReadOnly

        return await Task.detached(priority: .userInitiated) {
            var localItems: [AssetItem] = []
            var nasItems: [AssetItem] = []
            var nasSkippedReadOnlyItems: [AssetItem] = []
            var refusedCount = 0
            var missingCount = 0

            for item in candidates {
                let verdict = Self.evaluateTrashDeletionGuard(
                    item: item,
                    root: rootsByID[item.rootID],
                    expectedSnapshot: snapshotsByPath[item.id],
                    nasReadOnly: readOnly,
                    confirmedAllowPermanentNASDelete: !readOnly,
                    liveVolumeIsLocalOverride: liveVolumeIsLocalOverride
                )
                switch verdict {
                case .allowLocalTrash:
                    localItems.append(item)
                case .allowNASDelete:
                    nasItems.append(item)
                case .skipNASReadOnly:
                    nasSkippedReadOnlyItems.append(item)
                case .skipMissing:
                    missingCount += 1
                case .refuse:
                    refusedCount += 1
                }
            }

            return TrashPreflightSummary(
                localItems: localItems,
                nasItems: nasItems,
                nasSkippedReadOnlyItems: nasSkippedReadOnlyItems,
                refusedCount: refusedCount,
                missingCount: missingCount
            )
        }.value
    }

    /// Permanently empties Trash (or a specific subset of trashed items) through `evaluateTrashDeletionGuard`:
    /// - Local Mac / external SSD files move safely to the macOS system Trash (`FileManager.trashItem`).
    /// - NAS / network files are strictly blocked when `nasReadOnly == true` OR when
    ///   `confirmedAllowPermanentNASDelete == false` (so a confirmation dialog promising macOS Trash
    ///   can never escalate into permanent deletion on a misclassified network drive).
    @discardableResult
    func emptyTrash(
        items targetItems: [AssetItem]? = nil,
        confirmedAllowPermanentNASDelete: Bool = false,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) async -> EmptyTrashResult {
        let candidates = (targetItems ?? trashedAssets).filter { trashedPaths.contains($0.id) }
        guard !candidates.isEmpty else {
            return EmptyTrashResult(localRemoved: 0, nasRemoved: 0, nasSkippedReadOnly: 0, refusedForSafety: 0, failed: 0)
        }

        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let snapshotsByPath = trashedSnapshotsByPath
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
                    expectedSnapshot: snapshotsByPath[item.id],
                    nasReadOnly: readOnly,
                    confirmedAllowPermanentNASDelete: confirmedAllowPermanentNASDelete,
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
            for id in outcome.removedIDs { trashedSnapshotsByPath.removeValue(forKey: id) }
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
