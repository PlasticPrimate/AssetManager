import CoreServices
import Foundation

/// Lightweight macOS `FSEvents` watcher for local Source folders.
/// Watches entire local directory trees with ONE kernel stream (zero per-subfolder file descriptors),
/// automatically detects when a local Source folder itself is moved or renamed (`WatchRoot`), and
/// strictly ignores NAS/network drives so Wi-Fi/SMB shares are never polled.
final class LocalFolderWatcher: @unchecked Sendable {
    struct WatchedRoot: Equatable, Sendable {
        let id: UUID
        let path: String
    }

    private let queue = DispatchQueue(label: "com.atelier.assetmanager.fsevents", qos: .utility)
    private var stream: FSEventStreamRef?
    private var watchedRoots: [WatchedRoot] = []
    private var pendingRootIDs: Set<UUID> = []
    private var pendingFoldersByRoot: [UUID: Set<String>] = [:]
    private var pendingFullScanRootIDs: Set<UUID> = []
    private var pendingRootMoved = false
    private var debounceWork: DispatchWorkItem?
    private let onDetailedChanges: @Sendable (_ changedRootIDs: Set<UUID>, _ changedFoldersByRoot: [UUID: Set<String>], _ rootMoved: Bool) -> Void

    init(
        onDetailedChanges: @escaping @Sendable (
            _ changedRootIDs: Set<UUID>,
            _ changedFoldersByRoot: [UUID: Set<String>],
            _ rootMoved: Bool
        ) -> Void
    ) {
        self.onDetailedChanges = onDetailedChanges
    }

    convenience init(onChanges: @escaping @Sendable (_ changedRootIDs: Set<UUID>, _ rootMoved: Bool) -> Void) {
        self.init(onDetailedChanges: { changedRootIDs, _, rootMoved in
            onChanges(changedRootIDs, rootMoved)
        })
    }

    deinit {
        stop()
    }

    /// Updates the watched local root set. Restarts the FSEvents stream only if the paths changed.
    func update(roots: [WatchedRoot]) {
        let normalized = roots
            .map { WatchedRoot(id: $0.id, path: StorageDeviceResolver.normalizePath($0.path)) }
            .sorted { $0.path < $1.path }
        queue.async { [weak self] in
            guard let self else { return }
            guard normalized != self.watchedRoots else { return }
            self.stopLocked()
            self.watchedRoots = normalized
            guard !normalized.isEmpty else { return }
            self.startLocked(roots: normalized)
        }
    }

    func stop() {
        queue.sync {
            stopLocked()
            watchedRoots = []
        }
    }

    /// Filters out self-written `.board` sync files and Finder metadata noise so saving layout/favorites
    /// never triggers a redundant folder rescan.
    static func shouldIgnoreEventPath(_ rawPath: String) -> Bool {
        let path = StorageDeviceResolver.normalizePath(rawPath)
        let components = path.split(separator: "/")
        if components.contains(Substring(BoardIO.folderName)) { return true }
        guard let last = components.last else { return true }
        if last == ".DS_Store" || last.hasPrefix("._") { return true }
        return false
    }

    /// Filters out plain regular-file events for non-asset extensions (e.g. `.txt`, `.tmp`, `.log`,
    /// `.part`, `.download`) while always passing directories, sidecar `.json`, supported media,
    /// extensionless paths, and structural flags (`RootChanged`, `MustScanSubDirs`, `Mount`, `Unmount`).
    static func shouldIgnoreFileEvent(path rawPath: String, flags: FSEventStreamEventFlags) -> Bool {
        let path = StorageDeviceResolver.normalizePath(rawPath)
        if shouldIgnoreEventPath(path) { return true }
        let isFile = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)) != 0
        let isDir = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
        let structuralMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
        )
        if isFile && !isDir && (flags & structuralMask) == 0 {
            let ext = fileExtensionLowercased(of: path)
            if !ext.isEmpty && ext != "json" && !LibraryScanner.supportedExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    private static func fileExtensionLowercased(of normalizedPath: String) -> String {
        let name: Substring
        if let slash = normalizedPath.lastIndex(of: "/") {
            name = normalizedPath[normalizedPath.index(after: slash)...]
        } else {
            name = normalizedPath[...]
        }
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "" }
        let extStart = name.index(after: dot)
        guard extStart < name.endIndex else { return "" }
        return name[extStart...].lowercased()
    }

    private static func parentDirectoryPath(of normalizedPath: String) -> String {
        guard let slash = normalizedPath.lastIndex(of: "/") else { return "" }
        if slash == normalizedPath.startIndex { return "/" }
        return String(normalizedPath[..<slash])
    }

    private func startLocked(roots: [WatchedRoot]) {
        let paths = roots.map(\.path) as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagNoDefer
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<LocalFolderWatcher>.fromOpaque(info).takeUnretainedValue()
            guard let cfPaths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
            watcher.handleEvents(paths: cfPaths, flags: eventFlags, count: numEvents)
        }
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.8,
            flags
        ) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    private func stopLocked() {
        debounceWork?.cancel()
        debounceWork = nil
        pendingRootIDs.removeAll()
        pendingFoldersByRoot.removeAll()
        pendingFullScanRootIDs.removeAll()
        pendingRootMoved = false
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private func escalateRootToFullScan(_ rootID: UUID) {
        pendingRootIDs.insert(rootID)
        pendingFullScanRootIDs.insert(rootID)
        pendingFoldersByRoot.removeValue(forKey: rootID)
    }

    private func handleEvents(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let limit = min(count, paths.count)
        guard limit > 0 else { return }
        var matchedAny = false
        let relevantMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagItemModified
            | kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
        )
        let fullRootMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
        )
        let dirMutationMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
        )

        for i in 0..<limit {
            let flag = flags[i]
            let path = StorageDeviceResolver.normalizePath(paths[i])
            if (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 {
                pendingRootMoved = true
                if let owner = owningRoot(for: path) {
                    escalateRootToFullScan(owner.id)
                } else {
                    for r in watchedRoots { escalateRootToFullScan(r.id) }
                }
                matchedAny = true
                continue
            }
            if Self.shouldIgnoreFileEvent(path: path, flags: flag) { continue }
            // Only react to meaningful filesystem mutations (add, remove, rename, modify, rescan).
            guard (flag & relevantMask) != 0 else { continue }
            guard let owner = owningRoot(for: path) else { continue }
            matchedAny = true

            if (flag & fullRootMask) != 0 || path == owner.path {
                escalateRootToFullScan(owner.id)
                continue
            }

            pendingRootIDs.insert(owner.id)
            if pendingFullScanRootIDs.contains(owner.id) { continue }

            let isDir = (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
            let targetDir: String
            if isDir {
                targetDir = (flag & dirMutationMask) != 0 ? Self.parentDirectoryPath(of: path) : path
            } else {
                targetDir = Self.parentDirectoryPath(of: path)
            }

            if targetDir == owner.path || !StorageDeviceResolver.isPath(targetDir, inside: owner.path) {
                escalateRootToFullScan(owner.id)
            } else {
                var dirs = pendingFoldersByRoot[owner.id] ?? []
                dirs.insert(targetDir)
                if dirs.count > 4 {
                    escalateRootToFullScan(owner.id)
                } else {
                    pendingFoldersByRoot[owner.id] = dirs
                }
            }
        }
        guard matchedAny else { return }
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let ids = self.pendingRootIDs
            let folders = self.pendingFoldersByRoot
            let moved = self.pendingRootMoved
            self.pendingRootIDs.removeAll()
            self.pendingFoldersByRoot.removeAll()
            self.pendingFullScanRootIDs.removeAll()
            self.pendingRootMoved = false
            guard !ids.isEmpty || moved else { return }
            self.onDetailedChanges(ids, folders, moved)
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func owningRoot(for normalizedPath: String) -> WatchedRoot? {
        for r in watchedRoots {
            if normalizedPath == r.path || StorageDeviceResolver.isPath(normalizedPath, inside: r.path) {
                return r
            }
        }
        return nil
    }
}
