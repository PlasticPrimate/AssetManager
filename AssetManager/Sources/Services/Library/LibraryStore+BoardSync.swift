import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
    // MARK: Saving each folder's arrangement in the folder (BoardSync.swift)


    /// Exact match for `columnMemory` keys (`"\(viewKey)|\(columns)"`) so folders containing `|` in their
    /// name (e.g., `Ref|v2`) never collide with sibling folder `Ref`.
    static func columnMemoryColumnCount(memKey: String, viewKey: String) -> String? {
        guard memKey.hasPrefix(viewKey + "|") else { return nil }
        let suffix = String(memKey.dropFirst(viewKey.count + 1))
        guard !suffix.isEmpty, Int(suffix) != nil else { return nil }
        return suffix
    }


    /// The folder a view's arrangement is saved in: only real folders have one.
    func boardFolder(for key: String) -> URL? {
        if key.hasPrefix("folder:") { return URL(fileURLWithPath: String(key.dropFirst(7)), isDirectory: true) }
        if key.hasPrefix("root:"), let id = UUID(uuidString: String(key.dropFirst(5))),
           let root = roots.first(where: { $0.id == id }) {
            return URL(fileURLWithPath: root.path, isDirectory: true)
        }
        return nil
    }

    func nextBoardStamp() -> BoardStamp {
        boardClock = max(Date().timeIntervalSince1970, boardClock + 0.001)
        return BoardStamp(at: boardClock, by: boardFileName)
    }

    func persistBoardStamps() {
        catalog.saveBoardStamps(boardStamps)
    }

    func markBoardChanged(_ kinds: [BoardKind], key: String? = nil) {
        let key = key ?? currentViewKey
        guard boardFolder(for: key) != nil else { return }
        let stamp = nextBoardStamp()
        for kind in kinds { boardStamps[key, default: [:]][kind.rawValue] = stamp }
        persistBoardStamps()
        scheduleBoardWrite(key)
    }

    /// Only network/external folders can be edited concurrently by another Mac; local SSD folders
    /// skip the 4-second periodic poll (they still sync on open/focus and write on edits).
    nonisolated static func shouldPollBoardPeriodically(for rootKind: StorageKind?) -> Bool {
        rootKind != .local
    }

    private static func parentDirectoryPath(of normalizedPath: String) -> String {
        guard let slash = normalizedPath.lastIndex(of: "/") else { return "" }
        if slash == normalizedPath.startIndex { return "/" }
        return StorageDeviceResolver.normalizePath(String(normalizedPath[..<slash]))
    }

    /// Marks `.favorites` changed in `.board/` for every real folder (owning root + direct parent folder)
    /// containing any of `paths` so favorites travel with moved folders and sync across Macs.
    func markBoardFavoritesChanged(forPaths paths: [String]) {
        guard !paths.isEmpty, !roots.isEmpty else { return }
        let normalizedRoots: [(idString: String, path: String, prefix: String)] = roots.map { root in
            let rp = StorageDeviceResolver.normalizePath(root.path)
            let prefix = rp == "/" ? "/" : rp + "/"
            return (root.id.uuidString, rp, prefix)
        }
        var keys = Set<String>()
        for rawPath in paths {
            let normalized = StorageDeviceResolver.normalizePath(rawPath)
            let parentDir = Self.parentDirectoryPath(of: normalized)
            if let root = normalizedRoots.first(where: {
                normalized == $0.path || normalized.hasPrefix($0.prefix)
            }) {
                keys.insert("root:\(root.idString)")
                if parentDir != root.path && parentDir.hasPrefix(root.prefix) {
                    keys.insert("folder:\(parentDir)")
                }
            }
        }
        var touchedKeys: [String] = []
        touchedKeys.reserveCapacity(keys.count)
        for key in keys where boardFolder(for: key) != nil {
            let stamp = nextBoardStamp()
            boardStamps[key, default: [:]][BoardKind.favorites.rawValue] = stamp
            touchedKeys.append(key)
        }
        guard !touchedKeys.isEmpty else { return }
        persistBoardStamps()
        for key in touchedKeys {
            scheduleBoardWrite(key)
        }
    }

    func markBoardChangedAfterRename(_ newPath: String) {
        for key in Set(customOrderByView.keys).union(mosaicRoles.keys) where boardFolder(for: key) != nil {
            let inOrder = customOrderByView[key]?.contains(newPath) ?? false
            let inMosaic = mosaicRoles[key]?[newPath] != nil
            let inColumns = columnMemory.contains { Self.columnMemoryColumnCount(memKey: $0.key, viewKey: key) != nil && $0.value[newPath] != nil }
            var kinds: [BoardKind] = []
            if inOrder { kinds.append(.order) }
            if inColumns { kinds.append(.columns) }
            if inMosaic { kinds.append(.mosaic) }
            if !kinds.isEmpty { markBoardChanged(kinds, key: key) }
        }
    }

    /// Writes a second after the last change, so a burst of changes is one write to the NAS.
    func scheduleBoardWrite(_ key: String) {
        boardWriteTasks[key]?.cancel()
        boardWriteTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let folder = self.boardFolder(for: key) else { return }
            let file = self.boardFile(for: key, folder: folder)
            let name = self.boardFileName
            let ok = await Task.detached(priority: .utility) { BoardIO.write(file, named: name, folder: folder) }.value
            if ok {
                self.dirtyBoardKeys.remove(key)
            } else {
                self.dirtyBoardKeys.insert(key)
            }
        }
    }

    /// This Mac's arrangement of a view, with paths made relative to the folder.
    func boardFile(for key: String, folder: URL) -> BoardFile {
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        func rel(_ path: String) -> String? { path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil }
        let stamps = boardStamps[key] ?? [:]
        var file = BoardFile()
        if let st = stamps[BoardKind.settings.rawValue], let v = viewSettings[key] {
            file.settings = Stamped(stamp: st, value: BoardSettings(mode: v.mode, sort: v.sort))
        }
        if let st = stamps[BoardKind.order.rawValue] {
            file.order = Stamped(stamp: st, value: (customOrderByView[key] ?? []).compactMap(rel))
        }
        if let st = stamps[BoardKind.columns.rawValue] {
            var cols: [String: [String: Int]] = [:]
            for (memKey, memory) in columnMemory {
                guard let count = Self.columnMemoryColumnCount(memKey: memKey, viewKey: key) else { continue }
                cols[count] = Dictionary(memory.compactMap { k, v in rel(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
            }
            file.columns = Stamped(stamp: st, value: cols)
        }
        if let st = stamps[BoardKind.mosaic.rawValue] {
            let chosen = mosaicRoles[key] ?? [:]
            file.mosaic = Stamped(stamp: st, value: Dictionary(chosen.compactMap { k, v in rel(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a }))
        }
        if let st = stamps[BoardKind.favorites.rawValue] {
            file.favorites = Stamped(stamp: st, value: favoritePaths.compactMap(rel).sorted())
        }
        return file
    }

    /// The storage root owning `key`, if any (used to skip `.board` polling while a NAS root is offline).
    func boardRoot(for key: String) -> StorageRoot? {
        if key.hasPrefix("root:"), let id = UUID(uuidString: String(key.dropFirst(5))) {
            return roots.first(where: { $0.id == id })
        }
        if key.hasPrefix("folder:") {
            let path = StorageDeviceResolver.normalizePath(String(key.dropFirst(7)))
            return roots.first(where: {
                let rp = StorageDeviceResolver.normalizePath($0.path)
                return path == rp || path.hasPrefix(rp + "/")
            })
        }
        return nil
    }

    /// Checks the open folder for changes from the other Mac every few seconds, and when the app comes
    /// back to the front. (A Mac isn't told when a file on the NAS changes, so it has to look.)
    func startBoardSync() {
        boardTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard NSApp?.isActive ?? false, let self else { return }
                guard Self.shouldPollBoardPeriodically(for: self.boardRoot(for: self.currentViewKey)?.kind) else { return }
                self.syncBoard(forceRead: false)
            }
        }
        boardTimer?.tolerance = 1.5
        appActiveObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // Check local bookmarks and poll `.board/` metadata on app focus so folders moved in
            // Finder or edited on another Mac update right away without re-reading unchanged JSON.
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.remapRemountedVolumesAsync()
                self.syncBoard(forceRead: false)
            }
        }
    }

    /// Reads the open folder's `.board` files and takes any newer arrangement from another Mac.
    func syncBoard(forceRead: Bool = true) {
        let key = currentViewKey
        guard drag.draggingID == nil, heroZoom == nil,
              let folder = boardFolder(for: key) else { return }
        if let root = boardRoot(for: key), !isRootAccessible(root) {
            return
        }
        if boardReadInFlight {
            boardSyncPending = true
            return
        }
        boardReadInFlight = true
        boardSyncPending = false
        let ownName = boardFileName
        let prevMetas = boardFileMetaByKey[key] ?? [:]
        Task { @MainActor [weak self] in
            let poll = await Task.detached(priority: .utility) {
                BoardIO.poll(folder: folder, ownFileName: ownName, previousMetas: prevMetas, forceRead: forceRead)
            }.value
            guard let self else { return }
            self.boardReadInFlight = false
            // Never treat an unreachable/offline folder as missing `.board/` (avoids infinite offline write loop).
            guard poll.folderReachable else { return }
            // Re-check after the NAS read returns: never pull cards out from under a drag or zoom,
            // and ONLY record `boardFileMetaByKey[key]` after `mergeBoard` actually applies the poll
            // so a deferred drag/zoom never marks an unapplied edit from another Mac as seen.
            if self.drag.draggingID == nil, self.heroZoom == nil {
                self.boardFileMetaByKey[key] = poll.metas
                self.mergeBoard(poll.files, hasOwnFile: poll.hasOwnFile, key: key, folder: folder)
            } else {
                self.boardSyncPending = true
            }
            if self.boardSyncPending, self.drag.draggingID == nil, self.heroZoom == nil {
                self.boardSyncPending = false
                if self.currentViewKey != key {
                    self.syncBoard(forceRead: true)
                }
            }
        }
    }

    func mergeBoard(_ files: [String: BoardFile], hasOwnFile: Bool? = nil, key: String, folder: URL) {
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        func full(_ rel: String) -> String { prefix + rel }
        var stamps = boardStamps[key] ?? [:]
        func newest<V>(_ pick: (BoardFile) -> Stamped<V>?) -> Stamped<V>? {
            var best: Stamped<V>?
            for file in files.values {
                if let s = pick(file), s.stamp.isNewer(than: best?.stamp) { best = s }
            }
            return best
        }
        func adopt(_ kind: BoardKind, _ stamp: BoardStamp) -> Bool {
            guard stamp.isNewer(than: stamps[kind.rawValue]) else { return false }
            stamps[kind.rawValue] = stamp
            boardClock = max(boardClock, stamp.at)
            return true
        }
        var changedOnScreen = false
        if let s = newest({ $0.settings }), adopt(.settings, s.stamp) {
            viewSettings[key] = StoredViewSettings(mode: s.value.mode, sort: s.value.sort)
            persistViewSettings()
            if key == currentViewKey { applyViewSettings(); changedOnScreen = true }
        }
        if let s = newest({ $0.order }), adopt(.order, s.stamp) {
            customOrderByView[key] = s.value.map(full)
            persistCustomOrder()
            changedOnScreen = changedOnScreen || key == currentViewKey
        }
        if let s = newest({ $0.columns }), adopt(.columns, s.stamp) {
            for memKey in columnMemory.keys where Self.columnMemoryColumnCount(memKey: memKey, viewKey: key) != nil {
                columnMemory[memKey] = nil
            }
            for (count, memory) in s.value {
                columnMemory["\(key)|\(count)"] = Dictionary(memory.map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            }
            persistColumnMemory()
            changedOnScreen = changedOnScreen || key == currentViewKey
        }
        if let s = newest({ $0.mosaic }), adopt(.mosaic, s.stamp) {
            mosaicRoles[key] = Dictionary(s.value.map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            persistMosaicRoles()
            changedOnScreen = changedOnScreen || key == currentViewKey
        }
        if let s = newest({ $0.favorites }), adopt(.favorites, s.stamp) {
            var next = favoritePaths.filter { !$0.hasPrefix(prefix) }
            for relPath in s.value {
                next.insert(full(relPath))
            }
            if next != favoritePaths {
                let added = Array(next.subtracting(favoritePaths))
                let removed = Array(favoritePaths.subtracting(next))
                favoritePaths = next
                catalog.addFavorites(added)
                catalog.removeFavorites(removed)
                changedOnScreen = changedOnScreen || key == currentViewKey || selection == .favorites
            }
        }
        // Retry any earlier offline write once the folder is reachable again.
        if dirtyBoardKeys.contains(key) {
            scheduleBoardWrite(key)
        }
        // Moving over from before: this Mac's arrangement of the folder, saved only on this Mac, is
        // written into the folder once (stamped as old, so anything the other Mac changed since wins).
        let ownFilePresent = hasOwnFile ?? (files[boardFileName] != nil)
        if !ownFilePresent {
            var migrated = false
            func old(_ kind: BoardKind, has: Bool) {
                guard has, stamps[kind.rawValue] == nil else { return }
                stamps[kind.rawValue] = BoardStamp(at: 1, by: boardFileName)
                migrated = true
            }
            old(.settings, has: viewSettings[key] != nil)
            old(.order, has: !(customOrderByView[key] ?? []).isEmpty)
            old(.columns, has: columnMemory.keys.contains { Self.columnMemoryColumnCount(memKey: $0, viewKey: key) != nil })
            old(.mosaic, has: !(mosaicRoles[key] ?? [:]).isEmpty)
            old(.favorites, has: favoritePaths.contains { $0.hasPrefix(prefix) })
            let hasOwn = BoardKind.allCases.contains { stamps[$0.rawValue]?.by == boardFileName }
            if migrated || hasOwn {
                if boardStamps[key] != stamps {
                    boardStamps[key] = stamps
                    persistBoardStamps()
                }
                scheduleBoardWrite(key)
            }
        }
        if boardStamps[key] != stamps {
            boardStamps[key] = stamps
            persistBoardStamps()
        }
        // A change from the other Mac fades in like a new sort.
        if changedOnScreen { gridRevealToken += 1 }
    }
}
