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
    private var pendingRootMoved = false
    private var debounceWork: DispatchWorkItem?
    private let onChanges: @Sendable (_ changedRootIDs: Set<UUID>, _ rootMoved: Bool) -> Void

    init(onChanges: @escaping @Sendable (_ changedRootIDs: Set<UUID>, _ rootMoved: Bool) -> Void) {
        self.onChanges = onChanges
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
        pendingRootMoved = false
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private func handleEvents(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let limit = min(count, paths.count)
        guard limit > 0 else { return }
        var matchedAny = false
        for i in 0..<limit {
            let flag = flags[i]
            let path = StorageDeviceResolver.normalizePath(paths[i])
            if (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 {
                pendingRootMoved = true
                if let owner = owningRoot(for: path) {
                    pendingRootIDs.insert(owner.id)
                } else {
                    for r in watchedRoots { pendingRootIDs.insert(r.id) }
                }
                matchedAny = true
                continue
            }
            if Self.shouldIgnoreEventPath(path) { continue }
            // Only react to meaningful filesystem mutations (add, remove, rename, modify, rescan).
            let relevantMask = FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagItemModified
                | kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagMount
                | kFSEventStreamEventFlagUnmount
            )
            guard (flag & relevantMask) != 0 else { continue }
            if let owner = owningRoot(for: path) {
                pendingRootIDs.insert(owner.id)
                matchedAny = true
            }
        }
        guard matchedAny else { return }
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let ids = self.pendingRootIDs
            let moved = self.pendingRootMoved
            self.pendingRootIDs.removeAll()
            self.pendingRootMoved = false
            guard !ids.isEmpty || moved else { return }
            self.onChanges(ids, moved)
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
