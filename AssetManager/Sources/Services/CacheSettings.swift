import Foundation
import Observation

/// Configurable disk budget for on-demand 1,600 px viewer previews (oldest unused copies are pruned first).
enum ViewerCacheLimit: Int, CaseIterable, Identifiable, Sendable {
    case mb500 = 500
    case gb1 = 1024
    case gb2 = 2048
    case gb5 = 5120
    case gb10 = 10240
    case unlimited = 0

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .mb500: return "500 MB"
        case .gb1: return "1 GB"
        case .gb2: return "2 GB"
        case .gb5: return "5 GB"
        case .gb10: return "10 GB"
        case .unlimited: return "Unlimited"
        }
    }

    var byteLimit: Int64 {
        rawValue == 0 ? 0 : Int64(rawValue) * 1024 * 1024
    }
}

struct CacheStorageStats: Equatable, Sendable {
    var viewerBytes: Int64 = 0
    var viewerCount: Int = 0
}

/// Thread-safe runtime mirror read by `ThumbnailCache` from background decode threads with zero actor hops.
final class CacheRuntimeConfig: @unchecked Sendable {
    static let shared = CacheRuntimeConfig()

    private let lock = NSLock()
    private var viewerCacheDir: URL
    private var viewerLimitBytes: Int64
    private var lastPruneAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var writesSincePrune: Int = 0
    private var isPruning: Bool = false

    private init() {
        let savedMB = UserDefaults.standard.object(forKey: CacheSettingsStore.limitDefaultsKey) as? Int
        let initialLimit = savedMB.flatMap(ViewerCacheLimit.init(rawValue:)) ?? .gb1
        let savedPath = UserDefaults.standard.string(forKey: CacheSettingsStore.customPathDefaultsKey)
        let baseURL: URL
        if let savedPath, !savedPath.isEmpty, CacheSettingsStore.isUsableCacheBase(URL(fileURLWithPath: savedPath, isDirectory: true)) {
            baseURL = URL(fileURLWithPath: savedPath, isDirectory: true)
        } else {
            baseURL = CacheSettingsStore.defaultAppCacheDir
        }
        let viewerDir = baseURL.appendingPathComponent("ViewerPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: viewerDir, withIntermediateDirectories: true)
        self.viewerCacheDir = viewerDir
        self.viewerLimitBytes = initialLimit.byteLimit
    }

    func activeViewerCacheDir() -> URL {
        lock.lock(); defer { lock.unlock() }
        return viewerCacheDir
    }

    func update(viewerCacheDir dir: URL? = nil, limitBytes: Int64? = nil, resetPruneThrottle: Bool = false) {
        lock.lock()
        if let dir { viewerCacheDir = dir }
        if let limitBytes { viewerLimitBytes = limitBytes }
        if resetPruneThrottle {
            lastPruneAt = ProcessInfo.processInfo.systemUptime
            writesSincePrune = 0
        }
        lock.unlock()
    }

    /// Called by `ThumbnailCache` after writing a 1,600 px viewer preview. Prunes at most once per
    /// 50 writes or 60 seconds with an `isPruning` guard and 15% headroom so steady-state browsing
    /// never thrashes directory scans.
    func noteViewerCacheWrite() {
        let shouldPrune: (URL, Int64)? = {
            lock.lock(); defer { lock.unlock() }
            guard viewerLimitBytes > 0, !isPruning else { return nil }
            writesSincePrune += 1
            let now = ProcessInfo.processInfo.systemUptime
            if writesSincePrune >= 50 || (now - lastPruneAt) >= 60 {
                writesSincePrune = 0
                lastPruneAt = now
                isPruning = true
                return (viewerCacheDir, viewerLimitBytes)
            }
            return nil
        }()
        guard let (dir, cap) = shouldPrune else { return }
        Task.detached(priority: .utility) { [self] in
            defer { self.finishPruning() }
            _ = CacheSettingsStore.pruneDirectory(dir, limitBytes: cap, targetRatio: 0.85)
        }
    }

    private func finishPruning() {
        lock.lock()
        isPruning = false
        lock.unlock()
    }
}

/// Persists and coordinates the NAS/viewer preview cache limit and storage folder.
@MainActor
@Observable
final class CacheSettingsStore {
    static let shared = CacheSettingsStore()

    nonisolated static let limitDefaultsKey = "AssetManager.ViewerCacheLimitMB.v1"
    nonisolated static let customPathDefaultsKey = "AssetManager.ViewerCacheBasePath.v1"

    nonisolated static var defaultAppCacheDir: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("com.atelier.AssetManager", isDirectory: true)
    }

    var limit: ViewerCacheLimit {
        didSet {
            guard limit != oldValue else { return }
            UserDefaults.standard.set(limit.rawValue, forKey: Self.limitDefaultsKey)
            CacheRuntimeConfig.shared.update(limitBytes: limit.byteLimit, resetPruneThrottle: true)
            schedulePrune(force: true)
        }
    }

    /// Custom base folder chosen by the user (`nil` = default `~/Library/Caches/com.atelier.AssetManager`).
    var customBasePath: String?
    var stats = CacheStorageStats()

    var effectiveBaseDirectory: URL {
        if let customBasePath, !customBasePath.isEmpty {
            return URL(fileURLWithPath: customBasePath, isDirectory: true)
        }
        return Self.defaultAppCacheDir
    }

    var viewerCacheDirectory: URL {
        effectiveBaseDirectory.appendingPathComponent("ViewerPreviews", isDirectory: true)
    }

    init() {
        let savedMB = UserDefaults.standard.object(forKey: Self.limitDefaultsKey) as? Int
        let initialLimit = savedMB.flatMap(ViewerCacheLimit.init(rawValue:)) ?? .gb1
        let savedPath = UserDefaults.standard.string(forKey: Self.customPathDefaultsKey)
        let baseURL: URL
        if let savedPath, !savedPath.isEmpty, Self.isUsableCacheBase(URL(fileURLWithPath: savedPath, isDirectory: true)) {
            baseURL = URL(fileURLWithPath: savedPath, isDirectory: true)
            self.customBasePath = savedPath
        } else {
            baseURL = Self.defaultAppCacheDir
            self.customBasePath = nil
        }
        let viewerDir = baseURL.appendingPathComponent("ViewerPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: viewerDir, withIntermediateDirectories: true)

        self.limit = initialLimit
        CacheRuntimeConfig.shared.update(viewerCacheDir: viewerDir, limitBytes: initialLimit.byteLimit)
    }

    func schedulePrune(force: Bool = false) {
        let dir = viewerCacheDirectory
        let cap = limit.byteLimit
        guard cap > 0 else { return }
        if force {
            CacheRuntimeConfig.shared.update(resetPruneThrottle: true)
        }
        Task.detached(priority: .utility) { [weak self] in
            let removed = Self.pruneDirectory(dir, limitBytes: cap)
            if removed.removedCount > 0 {
                await self?.refreshStats()
            }
        }
    }

    func refreshStats() async {
        let vDir = viewerCacheDirectory
        let computed = await Task.detached(priority: .utility) { () -> CacheStorageStats in
            let v = Self.directoryUsage(vDir)
            return CacheStorageStats(viewerBytes: v.bytes, viewerCount: v.count)
        }.value
        stats = computed
    }

    /// Switches the viewer cache base folder, moving existing cached 1,600 px previews cleanly.
    func setCustomDirectory(_ url: URL) async -> String? {
        let base = Self.normalizedCacheBase(url)
        if let validationError = Self.validateCacheBase(base) {
            return validationError
        }
        let oldDir = viewerCacheDirectory
        let newDir = base.appendingPathComponent("ViewerPreviews", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        } catch {
            return "Couldn't create cache folder: \(error.localizedDescription)"
        }
        guard FileManager.default.isWritableFile(atPath: newDir.path) else {
            return "That folder is read-only. Choose a writable folder on a local or external drive."
        }

        if oldDir.standardizedFileURL != newDir.standardizedFileURL {
            await Task.detached(priority: .utility) {
                Self.moveContents(from: oldDir, to: newDir)
            }.value
        }

        customBasePath = base.path
        UserDefaults.standard.set(base.path, forKey: Self.customPathDefaultsKey)
        CacheRuntimeConfig.shared.update(viewerCacheDir: newDir)
        schedulePrune(force: true)
        await refreshStats()
        return nil
    }

    func resetToDefaultDirectory() async {
        let oldDir = viewerCacheDirectory
        let newDir = Self.defaultAppCacheDir.appendingPathComponent("ViewerPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        if oldDir.standardizedFileURL != newDir.standardizedFileURL {
            await Task.detached(priority: .utility) {
                Self.moveContents(from: oldDir, to: newDir)
            }.value
        }
        customBasePath = nil
        UserDefaults.standard.removeObject(forKey: Self.customPathDefaultsKey)
        CacheRuntimeConfig.shared.update(viewerCacheDir: newDir)
        schedulePrune(force: true)
        await refreshStats()
    }

    func clearViewerCache() async {
        let dir = viewerCacheDirectory
        ThumbnailCache.shared.clearViewerMemoryCache()
        await Task.detached(priority: .utility) {
            _ = Self.clearManagedFiles(in: dir)
        }.value
        await refreshStats()
    }

    // MARK: - Pure File Helpers (Testable Offline)

    /// Strict ownership check so cache clearing, pruning, stats, and moves ONLY ever touch
    /// AssetManager's exact generated preview filenames (`v2_<32 lowercase hex>.jpg/.png`)—
    /// never unrelated user files (even `v2_portrait.png` or `v2_final.jpg`) or subfolders.
    /// Checks the filename in memory first to avoid `resourceValues` syscalls on non-managed entries.
    nonisolated static func isManagedPreviewFile(_ url: URL) -> Bool {
        guard ThumbnailCache.isManagedCacheFilename(url.lastPathComponent) else { return false }
        guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              vals.isRegularFile == true,
              vals.isSymbolicLink != true else { return false }
        return true
    }

    @discardableResult
    nonisolated static func clearManagedFiles(in dir: URL) -> Int {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        for url in urls where isManagedPreviewFile(url) {
            if (try? fm.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// If the user picked `.../ViewerPreviews` directly, normalize to its parent so we never nest `ViewerPreviews/ViewerPreviews`.
    nonisolated static func normalizedCacheBase(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        if standardized.lastPathComponent == "ViewerPreviews" {
            return standardized.deletingLastPathComponent()
        }
        return standardized
    }

    nonisolated static func validateCacheBase(_ url: URL) -> String? {
        let path = url.standardizedFileURL.path
        if path.hasPrefix("/Volumes/") && !StorageDeviceResolver.isMountedVolumePath(path) {
            return "That drive isn't mounted. Choose a local or mounted external folder."
        }
        if let vals = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
           vals.volumeIsLocal == false {
            return "Choose a local or external drive folder, not a network NAS share."
        }
        if FileManager.default.fileExists(atPath: path),
           !FileManager.default.isWritableFile(atPath: path) {
            return "That folder is read-only. Choose a writable folder on a local or external drive."
        }
        return nil
    }

    nonisolated static func isUsableCacheBase(_ url: URL) -> Bool {
        validateCacheBase(url) == nil
    }

    nonisolated static func directoryUsage(_ dir: URL) -> (bytes: Int64, count: Int) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var total: Int64 = 0
        var count = 0
        for url in urls {
            guard ThumbnailCache.isManagedCacheFilename(url.lastPathComponent),
                  let vals = try? url.resourceValues(forKeys: keys),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else { continue }
            total += Int64(vals.fileSize ?? 0)
            count += 1
        }
        return (total, count)
    }

    /// Removes oldest-modified managed preview files in `dir` once total size exceeds `limitBytes` (0 = unlimited).
    /// When `targetRatio < 1.0` (e.g. `0.85` for background pruning), prunes down to `limitBytes * targetRatio`
    /// to leave headroom so subsequent writes don't trigger repeated full-directory scans.
    @discardableResult
    nonisolated static func pruneDirectory(
        _ dir: URL,
        limitBytes: Int64,
        targetRatio: Double = 1.0
    ) -> (removedCount: Int, removedBytes: Int64) {
        guard limitBytes > 0 else { return (0, 0) }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }

        struct Entry {
            let url: URL
            let size: Int64
            let mtime: Date
        }
        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        var totalBytes: Int64 = 0
        for url in urls {
            guard ThumbnailCache.isManagedCacheFilename(url.lastPathComponent),
                  let vals = try? url.resourceValues(forKeys: keys),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else { continue }
            let sz = Int64(vals.fileSize ?? 0)
            totalBytes += sz
            entries.append(Entry(url: url, size: sz, mtime: vals.contentModificationDate ?? .distantPast))
        }
        guard totalBytes > limitBytes else { return (0, 0) }

        let clampedRatio = min(1.0, max(0.5, targetRatio))
        let targetBytes = Int64(Double(limitBytes) * clampedRatio)
        entries.sort { $0.mtime < $1.mtime }
        var removedCount = 0
        var removedBytes: Int64 = 0
        for entry in entries {
            guard totalBytes > targetBytes else { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
                removedCount += 1
                removedBytes += entry.size
            }
        }
        return (removedCount, removedBytes)
    }

    private nonisolated static func moveContents(from oldDir: URL, to newDir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: oldDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for src in urls where isManagedPreviewFile(src) {
            let dst = newDir.appendingPathComponent(src.lastPathComponent)
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: src)
                continue
            }
            if (try? fm.moveItem(at: src, to: dst)) == nil {
                if (try? fm.copyItem(at: src, to: dst)) != nil {
                    try? fm.removeItem(at: src)
                }
            }
        }
    }
}
