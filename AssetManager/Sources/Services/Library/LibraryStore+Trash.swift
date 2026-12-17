import AppKit
import CryptoKit
import Darwin
import Foundation

extension TrashFileSnapshot {
    // Pin metadata immediately. The change time also catches edits with a restored mtime
    // while a large batch waits for background hashing.
    nonisolated static func identity(at url: URL) -> stat? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return st
    }

    private nonisolated static func unchanged(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
            && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec
            && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    nonisolated static func capture(at url: URL, initial: stat? = nil) -> TrashFileSnapshot? {
        let path = url.path
        guard let st = initial ?? identity(at: url) else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var fst = stat()
        guard fstat(fd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFREG,
              unchanged(fst, st) else { return nil }

        let size = Int64(fst.st_size)
        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: min(Int(size), 1024 * 1024))
        var offset: off_t = 0
        while offset < size {
            guard !Task.isCancelled else { return nil }
            let count = min(buf.count, Int(size - offset))
            let n = buf.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress, count, offset) }
            guard n > 0 else { return nil }
            buf.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            offset += off_t(n)
        }
        var end = stat()
        guard fstat(fd, &end) == 0, unchanged(fst, end),
              let named = identity(at: url), unchanged(end, named) else { return nil }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return TrashFileSnapshot(
            fileSize: size,
            mtimeSec: Int64(fst.st_mtimespec.tv_sec),
            mtimeNsec: Int64(fst.st_mtimespec.tv_nsec),
            deviceID: Int64(fst.st_dev),
            inode: UInt64(fst.st_ino),
            contentHash: "full-sha256:" + hex
        )
    }
}

extension LibraryStore {
    struct TrashPreflightSummary: Equatable, Sendable {
        let localItems: [AssetItem]
        let nasItems: [AssetItem]
        let nasSkippedReadOnlyItems: [AssetItem]
        let refusedCount: Int
        let missingCount: Int
        fileprivate let verifiedSnapshots: [String: TrashFileSnapshot]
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
        rebuildLookupsIfNeeded()
        var items: [AssetItem] = []
        items.reserveCapacity(trashedPaths.count)
        for path in trashedPaths {
            if let item = cachedByID[path] {
                items.append(item)
            }
        }
        items.sort { $0.dateModified != $1.dateModified ? $0.dateModified > $1.dateModified : $0.id < $1.id }
        return items
    }

    /// Live count of trashed assets currently present in the catalog.
    var trashedCount: Int {
        guard !trashedPaths.isEmpty else { return 0 }
        rebuildLookupsIfNeeded()
        return cachedTrashedCount
    }

    /// Live count of non-trashed assets for the sidebar `All Assets` row.
    var activeAssetsCount: Int {
        max(0, allAssets.count - trashedCount)
    }

    func isTrashed(_ item: AssetItem) -> Bool {
        trashedPaths.contains(item.id)
    }

    func persistTrashedPaths() {
        catalog.saveTrashedPaths(trashedPaths, snapshots: trashedSnapshotsByPath)
    }

    /// Hide immediately, then stream the full files off the main thread. A pending entry
    /// cannot authorize removal, including after a quit, restore, or second trip to Trash.
    /// When `nasReadOnly` is enabled, network files skip full-file hashing (avoiding multi-GB
    /// SMB reads) and remain fail-closed until restored and re-trashed with read-only off.
    func moveToTrash(_ items: [AssetItem]) {
        let fresh = items.filter { !trashedPaths.contains($0.id) }
        guard !fresh.isEmpty else { return }
        let addedIDs = Set(fresh.map(\.id))
        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let skipNetworkReadOnly = nasReadOnly
        let pending = "pending:" + UUID().uuidString
        let inputs = fresh.compactMap { item -> (String, URL, stat)? in
            trashedSnapshotsByPath.removeValue(forKey: item.id)
            if skipNetworkReadOnly && rootsByID[item.rootID]?.kind == .smb {
                return nil
            }
            guard let st = TrashFileSnapshot.identity(at: item.url) else { return nil }
            trashedSnapshotsByPath[item.id] = TrashFileSnapshot(
                fileSize: st.st_size, mtimeSec: Int64(st.st_mtimespec.tv_sec),
                mtimeNsec: Int64(st.st_mtimespec.tv_nsec), deviceID: Int64(st.st_dev),
                inode: st.st_ino, contentHash: pending)
            return (item.id, item.url, st)
        }
        trashedPaths.formUnion(addedIDs)
        catalog.upsertTrashedRecords(
            addedIDs.map { TrashedAssetRecord(path: $0, snapshot: trashedSnapshotsByPath[$0]) }
        )
        if !inputs.isEmpty {
            let previous = trashFingerprintTask
            let sharedCore = core
            trashFingerprintTask = Task { @MainActor [weak sharedCore] in
                await previous?.value
                for (id, url, st) in inputs {
                    guard !Task.isCancelled else { break }
                    guard sharedCore?.trashedSnapshotsByPath[id]?.contentHash == pending else { continue }
                    let snapshot = await Task.detached(priority: .utility) { () -> TrashFileSnapshot? in
                        if skipNetworkReadOnly,
                           (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false {
                            return nil
                        }
                        return TrashFileSnapshot.capture(at: url, initial: st)
                    }.value
                    guard !Task.isCancelled else { break }
                    guard sharedCore?.trashedSnapshotsByPath[id]?.contentHash == pending else { continue }
                    sharedCore?.trashedSnapshotsByPath[id] = snapshot
                    sharedCore?.catalog.upsertTrashedPath(id, snapshot: snapshot)
                    sharedCore?.onTrashSnapshotPersisted?(id)
                }
            }
        }

        // Clear trashed items from active selection / Lightbox across every open window.
        core.forEachSession { session in
            let remaining = session.selectedAssetIDs.subtracting(addedIDs)
            if remaining.isEmpty {
                session.clearSelection()
            } else if remaining != session.selectedAssetIDs {
                session.isUpdatingSelectionSet = true
                session.selectedAssetIDs = remaining
                if let primary = session.selectedAssetID, addedIDs.contains(primary) {
                    session.selectedAssetID = remaining.first
                }
                if let anchor = session.selectionAnchorID, addedIDs.contains(anchor) {
                    session.selectionAnchorID = session.selectedAssetID
                }
                session.isUpdatingSelectionSet = false
            }
            if let activeLB = session.lightboxAssetID, addedIDs.contains(activeLB) {
                session.closeLightbox()
            }
        }

        let label = fresh.count == 1 ? "Moved to Trash" : "Moved \(fresh.count) items to Trash"
        showToast(label, icon: "trash", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            self.trashedPaths.subtract(addedIDs)
            for id in addedIDs { self.trashedSnapshotsByPath.removeValue(forKey: id) }
            self.catalog.removeTrashedPaths(Array(addedIDs))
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
        guard !core.isEmptyingTrash else {
            showToast("Empty Trash is in progress", icon: "trash")
            return
        }
        let ids = Set(items.map(\.id)).intersection(trashedPaths)
        guard !ids.isEmpty else { return }
        trashedPaths.subtract(ids)
        for id in ids { trashedSnapshotsByPath.removeValue(forKey: id) }
        catalog.removeTrashedPaths(Array(ids))
        core.forEachSession { session in
            let remaining = session.selectedAssetIDs.subtracting(ids)
            if remaining.isEmpty {
                session.clearSelection()
            } else if remaining != session.selectedAssetIDs {
                session.isUpdatingSelectionSet = true
                session.selectedAssetIDs = remaining
                if let primary = session.selectedAssetID, ids.contains(primary) {
                    session.selectedAssetID = remaining.first
                }
                if let anchor = session.selectionAnchorID, ids.contains(anchor) {
                    session.selectionAnchorID = session.selectedAssetID
                }
                session.isUpdatingSelectionSet = false
            }
            if let activeLB = session.lightboxAssetID, ids.contains(activeLB) {
                session.closeLightbox()
            }
        }
        showToast(
            ids.count == 1 ? "Restored from Trash" : "Restored \(ids.count) items",
            icon: "arrow.uturn.backward"
        )
    }

    func restoreAllTrash() {
        guard !core.isEmptyingTrash else {
            showToast("Empty Trash is in progress", icon: "trash")
            return
        }
        let items = trashedAssets
        guard !items.isEmpty else {
            if !trashedPaths.isEmpty {
                let staleIDs = Array(trashedPaths)
                trashedPaths.removeAll()
                trashedSnapshotsByPath.removeAll()
                catalog.removeTrashedPaths(staleIDs)
            }
            return
        }
        restoreFromTrash(items)
    }

    /// Plays the gentle lift-and-fade animation in Trash before restoring all items, so the
    /// grid lifts and dissolves cleanly into the "Trash is empty" view instead of snapping.
    func restoreAllTrashAnimated() {
        guard !isRestoringAllTrash, !core.isEmptyingTrash else { return }
        guard !trashedAssets.isEmpty else {
            restoreAllTrash()
            return
        }
        isRestoringAllTrash = true
        let sharedCore = core
        Task { @MainActor [weak sharedCore] in
            try? await Task.sleep(for: .milliseconds(230))
            guard let sharedCore else { return }
            defer { sharedCore.isRestoringAllTrash = false }
            if let driver = sharedCore.preferredToastSession ?? sharedCore.activeSessions.first {
                driver.restoreAllTrash()
            } else if !sharedCore.trashedPaths.isEmpty {
                let ids = Array(sharedCore.trashedPaths)
                sharedCore.trashedPaths.removeAll()
                sharedCore.trashedSnapshotsByPath.removeAll()
                sharedCore.catalog.removeTrashedPaths(ids)
            }
        }
    }

    /// Forgets a Soft Trash entry only when its storage root is confirmed online in a completed
    /// scan and the file is definitely absent from both the scan results and disk (`ENOENT`).
    /// Offline or unmounted drives never lose their Trash records.
    func pruneMissingTrashedPaths(
        onlineRootIDs: Set<UUID>,
        presentPaths: Set<String>
    ) {
        guard !trashedPaths.isEmpty, !onlineRootIDs.isEmpty else { return }
        let onlineRootPaths = roots
            .filter { onlineRootIDs.contains($0.id) }
            .map { StorageDeviceResolver.normalizePath($0.path) }
        guard !onlineRootPaths.isEmpty else { return }

        var stale: [String] = []
        for path in trashedPaths {
            guard !presentPaths.contains(path) else { continue }
            let normPath = StorageDeviceResolver.normalizePath(path)
            guard onlineRootPaths.contains(where: { StorageDeviceResolver.isPath(normPath, inside: $0) }) else {
                continue
            }
            var st = stat()
            if lstat(normPath, &st) != 0 && errno == ENOENT {
                stale.append(path)
            }
        }
        guard !stale.isEmpty else { return }
        trashedPaths.subtract(stale)
        for path in stale {
            trashedSnapshotsByPath.removeValue(forKey: path)
        }
        catalog.removeTrashedPaths(stale)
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
    ///    `(fileSize, mtimeSec, mtimeNsec, deviceID, inode, contentHash)` against the live file on disk —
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

        // 3. Independent live OS volume locality check on the canonical path (fail-closed if nil).
        //    Checked BEFORE full-file SHA-256 hashing so NAS read-only (and unconfirmed permanent
        //    NAS deletes) never read gigabytes over SMB just to skip or refuse the file.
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
        } else if canonicalFile.hasPrefix("/Volumes/") && root.kind == .local {
            // Suspicious mismatch: path under /Volumes/ claiming to be a local root.
            return .refuse(reason: "ambiguous /Volumes/ root classification")
        }

        // 4. Frozen trash-time file identity verification (fail-closed if snapshot is missing or mismatched).
        guard let expectedSnapshot, expectedSnapshot.contentHash.hasPrefix("full-sha256:") else {
            return .refuse(reason: "missing trash identity snapshot")
        }
        guard let liveSnapshot = TrashFileSnapshot.capture(at: URL(fileURLWithPath: canonicalFile)) else {
            return .refuse(reason: "unreadable live file snapshot")
        }
        guard liveSnapshot.matchesPersistedIdentity(expectedSnapshot) else {
            return .refuse(reason: "file identity changed on disk")
        }

        return isNetworkTarget ? .allowNASDelete : .allowLocalTrash
    }

    /// Runs the exact same live fail-closed deletion guard off the main thread BEFORE showing the
    /// Empty Trash confirmation dialog, so the dialog's local vs. permanent-NAS counts always match
    /// the actual mounted drive and verified files.
    func preflightEmptyTrash(
        items targetItems: [AssetItem]? = nil,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) async -> TrashPreflightSummary {
        await trashFingerprintTask?.value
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
                missingCount: missingCount,
                verifiedSnapshots: snapshotsByPath
            )
        }.value
    }

    // Full reads of large videos can take time. Recheck the user's current decisions after hashing.
    private func stillApproved(_ item: AssetItem, plan: TrashPreflightSummary, network: Bool) -> Bool {
        (!network || !nasReadOnly) && trashedPaths.contains(item.id)
            && trashedSnapshotsByPath[item.id] == plan.verifiedSnapshots[item.id]
    }

    /// Only act on the exact files, frozen identities and removal methods shown in this dialog.
    /// An unavailable file stays in Trash and needs a fresh confirmation when it returns.
    @discardableResult
    func emptyTrash(
        confirmed plan: TrashPreflightSummary,
        liveVolumeIsLocalOverride: Bool?? = nil
    ) async -> EmptyTrashResult {
        guard !core.isEmptyingTrash else {
            return EmptyTrashResult(localRemoved: 0, nasRemoved: 0, nasSkippedReadOnly: plan.nasSkippedReadOnlyItems.count, refusedForSafety: plan.refusedCount, failed: 0)
        }
        core.isEmptyingTrash = true
        defer { core.isEmptyingTrash = false }

        let approvedNAS = Set(plan.nasItems.map(\.id))
        let candidates = (plan.localItems + plan.nasItems).filter {
            trashedPaths.contains($0.id) && plan.verifiedSnapshots[$0.id] == trashedSnapshotsByPath[$0.id]
        }
        guard !candidates.isEmpty else {
            return EmptyTrashResult(localRemoved: 0, nasRemoved: 0, nasSkippedReadOnly: plan.nasSkippedReadOnlyItems.count, refusedForSafety: plan.refusedCount, failed: 0)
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
            var nasSkippedReadOnly = plan.nasSkippedReadOnlyItems.count
            var refusedForSafety = plan.refusedCount
            var failed = 0

            for item in candidates {
                let verdict = Self.evaluateTrashDeletionGuard(
                    item: item,
                    root: rootsByID[item.rootID],
                    expectedSnapshot: snapshotsByPath[item.id],
                    nasReadOnly: readOnly,
                    confirmedAllowPermanentNASDelete: approvedNAS.contains(item.id),
                    liveVolumeIsLocalOverride: liveVolumeIsLocalOverride
                )
                switch verdict {
                case .skipMissing:
                    refusedForSafety += 1
                case .skipNASReadOnly:
                    nasSkippedReadOnly += 1
                case .refuse:
                    refusedForSafety += 1
                case .allowLocalTrash:
                    guard !approvedNAS.contains(item.id),
                          await self.stillApproved(item, plan: plan, network: false) else {
                        refusedForSafety += 1
                        continue
                    }
                    do {
                        try fm.trashItem(at: item.url, resultingItemURL: nil)
                        removedIDs.insert(item.id)
                        localRemoved += 1
                    } catch {
                        failed += 1
                    }
                case .allowNASDelete:
                    guard await self.stillApproved(item, plan: plan, network: true) else {
                        refusedForSafety += 1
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
            }

            return (removedIDs, localRemoved, nasRemoved, nasSkippedReadOnly, refusedForSafety, failed)
        }.value

        if !outcome.removedIDs.isEmpty {
            let removedList = Array(outcome.removedIDs)
            trashedPaths.subtract(outcome.removedIDs)
            for id in outcome.removedIDs { trashedSnapshotsByPath.removeValue(forKey: id) }
            catalog.removeTrashedPaths(removedList)

            let prevFavCount = favoritePaths.count
            favoritePaths.subtract(outcome.removedIDs)
            if favoritePaths.count != prevFavCount {
                catalog.removeFavorites(removedList)
            }

            for id in outcome.removedIDs {
                colorKeyByPath.removeValue(forKey: id)
            }
            catalog.deleteAssetColors(paths: removedList)

            allAssets.removeAll { outcome.removedIDs.contains($0.id) }
            catalog.deleteAssets(paths: removedList)

            core.forEachSession { session in
                let remainingSel = session.selectedAssetIDs.subtracting(outcome.removedIDs)
                if remainingSel.isEmpty {
                    session.clearSelection()
                } else if remainingSel != session.selectedAssetIDs {
                    session.isUpdatingSelectionSet = true
                    session.selectedAssetIDs = remainingSel
                    if let primary = session.selectedAssetID, outcome.removedIDs.contains(primary) {
                        session.selectedAssetID = remainingSel.first
                    }
                    if let anchor = session.selectionAnchorID, outcome.removedIDs.contains(anchor) {
                        session.selectionAnchorID = session.selectedAssetID
                    }
                    session.isUpdatingSelectionSet = false
                }
                if let activeLB = session.lightboxAssetID, outcome.removedIDs.contains(activeLB) {
                    session.closeLightbox()
                }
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
