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
    /// Captures `core` weakly so closing the editing window within 1s never drops the pending write.
    func scheduleBoardWrite(_ key: String) {
        boardWriteTasks[key]?.cancel()
        let sharedCore = core
        let folder = boardFolder(for: key)
        guard let folder else { return }
        boardWriteTasks[key] = Task { @MainActor [weak sharedCore] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let sharedCore else { return }
            let driver = sharedCore.preferredToastSession ?? sharedCore.activeSessions.first
            let targetFolder = driver?.boardFolder(for: key) ?? folder
            let file = Self.buildBoardFile(for: key, folder: targetFolder, in: sharedCore)
            let name = sharedCore.boardFileName
            let ok = await Task.detached(priority: .utility) { BoardIO.write(file, named: name, folder: targetFolder) }.value
            if ok {
                sharedCore.dirtyBoardKeys.remove(key)
            } else {
                sharedCore.dirtyBoardKeys.insert(key)
            }
        }
    }

    /// This Mac's arrangement of a view, with paths made relative to the folder.
    func boardFile(for key: String, folder: URL) -> BoardFile {
        Self.buildBoardFile(for: key, folder: folder, in: core)
    }

    private static func buildBoardFile(for key: String, folder: URL, in core: LibraryCore) -> BoardFile {
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        func rel(_ path: String) -> String? { path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil }
        let stamps = core.boardStamps[key] ?? [:]
        var file = BoardFile()
        if let st = stamps[BoardKind.settings.rawValue], let v = core.viewSettings[key] {
            file.settings = Stamped(stamp: st, value: BoardSettings(mode: v.mode, sort: v.sort, gridSizeStep: v.gridSizeStep))
        }
        if let st = stamps[BoardKind.order.rawValue] {
            file.order = Stamped(stamp: st, value: (core.customOrderByView[key] ?? []).compactMap(rel))
        }
        if let st = stamps[BoardKind.columns.rawValue] {
            var cols: [String: [String: Int]] = [:]
            for (memKey, memory) in core.columnMemory {
                guard let count = Self.columnMemoryColumnCount(memKey: memKey, viewKey: key) else { continue }
                cols[count] = Dictionary(memory.compactMap { k, v in rel(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
            }
            file.columns = Stamped(stamp: st, value: cols)
        }
        if let st = stamps[BoardKind.mosaic.rawValue] {
            let chosen = core.mosaicRoles[key] ?? [:]
            file.mosaic = Stamped(stamp: st, value: Dictionary(chosen.compactMap { k, v in rel(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a }))
        }
        if let st = stamps[BoardKind.favorites.rawValue] {
            file.favorites = Stamped(stamp: st, value: core.favoritePaths.compactMap(rel).sorted())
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

    /// Checks open folders across all windows for changes from another Mac every few seconds, and when
    /// the app comes back to the front. Captures `core` weakly so closing Window 1 never stops syncing Window 2.
    func startBoardSync() {
        let sharedCore = core
        boardTimer?.invalidate()
        boardTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak sharedCore] _ in
            Task { @MainActor [weak sharedCore] in
                guard NSApp?.isActive ?? false, let sharedCore else { return }
                let sessions = sharedCore.activeSessions
                guard let driver = sharedCore.preferredToastSession ?? sessions.first else { return }
                var seenKeys = Set<String>()
                for session in sessions {
                    let key = session.currentViewKey
                    guard seenKeys.insert(key).inserted else { continue }
                    guard Self.shouldPollBoardPeriodically(for: driver.boardRoot(for: key)?.kind) else { continue }
                    driver.syncBoard(forceRead: false, key: key)
                }
            }
        }
        boardTimer?.tolerance = 1.5
        if let existing = appActiveObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        appActiveObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak sharedCore] _ in
            Task { @MainActor [weak sharedCore] in
                guard let sharedCore,
                      let driver = sharedCore.preferredToastSession ?? sharedCore.activeSessions.first else { return }
                await driver.remapRemountedVolumesAsync()
                var seenKeys = Set<String>()
                for session in sharedCore.activeSessions {
                    let key = session.currentViewKey
                    guard seenKeys.insert(key).inserted else { continue }
                    driver.syncBoard(forceRead: false, key: key)
                }
            }
        }
    }

    /// True if any open window currently displaying `key` is mid-drag or mid-HeroZoom.
    private func isAnyWindowBusy(forViewKey key: String) -> Bool {
        core.activeSessions.contains { session in
            session.currentViewKey == key && (session.drag.draggingID != nil || session.heroZoom != nil)
        }
    }

    /// Reads the folder's `.board` files and takes any newer arrangement from another Mac.
    func syncBoard(forceRead: Bool = true, key overrideKey: String? = nil) {
        let key = overrideKey ?? currentViewKey
        guard !isAnyWindowBusy(forViewKey: key),
              let folder = boardFolder(for: key) else { return }
        if let root = boardRoot(for: key), !isRootAccessible(root) {
            return
        }
        if core.boardReadInFlightKeys.contains(key) {
            core.boardSyncPendingKeys.insert(key)
            return
        }
        core.boardReadInFlightKeys.insert(key)
        core.boardSyncPendingKeys.remove(key)
        let ownName = boardFileName
        let prevMetas = boardFileMetaByKey[key] ?? [:]
        let sharedCore = core
        Task { @MainActor [weak sharedCore] in
            let poll = await Task.detached(priority: .utility) {
                BoardIO.poll(folder: folder, ownFileName: ownName, previousMetas: prevMetas, forceRead: forceRead)
            }.value
            guard let sharedCore else { return }
            sharedCore.boardReadInFlightKeys.remove(key)
            guard let driver = sharedCore.preferredToastSession ?? sharedCore.activeSessions.first else { return }
            guard poll.folderReachable else { return }
            if !driver.isAnyWindowBusy(forViewKey: key) {
                sharedCore.boardFileMetaByKey[key] = poll.metas
                driver.mergeBoard(poll.files, hasOwnFile: poll.hasOwnFile, key: key, folder: folder)
            } else {
                sharedCore.boardSyncPendingKeys.insert(key)
            }
            if sharedCore.boardSyncPendingKeys.remove(key) != nil,
               !driver.isAnyWindowBusy(forViewKey: key),
               sharedCore.activeSessions.contains(where: { $0.currentViewKey == key }) {
                driver.syncBoard(forceRead: true, key: key)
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
        var revealTargetView = false
        var revealFavorites = false
        let openSessionsCount = core.activeSessions.count
        if let s = newest({ $0.settings }), adopt(.settings, s.stamp) {
            let preservedStep = s.value.gridSizeStep ?? viewSettings[key]?.gridSizeStep
            viewSettings[key] = StoredViewSettings(mode: s.value.mode, sort: s.value.sort, gridSizeStep: preservedStep)
            persistViewSettings()
            core.forEachSession { session in
                guard session.currentViewKey == key else { return }
                // Don't clobber an open window whose layout/sort/size was customized independently
                // while multiple windows are open; single-window and newly navigated windows adopt normally.
                if openSessionsCount <= 1 || !session.hasLocalViewSettingsOverride {
                    session.applyViewSettings()
                    session.gridRevealToken += 1
                }
            }
        }
        if let s = newest({ $0.order }), adopt(.order, s.stamp) {
            customOrderByView[key] = s.value.map(full)
            persistCustomOrder()
            revealTargetView = true
        }
        if let s = newest({ $0.columns }), adopt(.columns, s.stamp) {
            for memKey in columnMemory.keys where Self.columnMemoryColumnCount(memKey: memKey, viewKey: key) != nil {
                columnMemory[memKey] = nil
            }
            for (count, memory) in s.value {
                columnMemory["\(key)|\(count)"] = Dictionary(memory.map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            }
            persistColumnMemory()
            revealTargetView = true
        }
        if let s = newest({ $0.mosaic }), adopt(.mosaic, s.stamp) {
            mosaicRoles[key] = Dictionary(s.value.map { (full($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            persistMosaicRoles()
            revealTargetView = true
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
                revealTargetView = true
                revealFavorites = true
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
        if revealTargetView || revealFavorites {
            core.forEachSession { session in
                if (revealTargetView && session.currentViewKey == key) || (revealFavorites && session.selection == .favorites) {
                    session.gridRevealToken += 1
                }
            }
        }
    }
}
