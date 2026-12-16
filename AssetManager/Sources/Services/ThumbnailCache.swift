import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct SendableImage: @unchecked Sendable {
    let nsImage: NSImage
}

/// Thread-safe `NSCache` wrapper for Swift 6 strict concurrency (`NSCache` is thread-safe per Foundation docs).
private final class SendableImageCache: @unchecked Sendable {
    private let cache = NSCache<NSString, NSImage>()

    init(countLimit: Int, totalCostLimit: Int) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    func object(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func setObject(_ image: NSImage, forKey key: String, cost: Int? = nil) {
        if let cost {
            cache.setObject(image, forKey: key as NSString, cost: cost)
        } else {
            cache.setObject(image, forKey: key as NSString)
        }
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Thread-safe `NSCache` wrapper for extracted dominant color palettes so memory-pressure handlers
/// can clear it without an actor hop.
private final class SendablePaletteCache: @unchecked Sendable {
    private let cache = NSCache<NSString, NSArray>()

    init(countLimit: Int) {
        cache.countLimit = countLimit
    }

    func object(forKey key: String) -> [NSColor]? {
        cache.object(forKey: key as NSString) as? [NSColor]
    }

    func setObject(_ colors: [NSColor], forKey key: String) {
        cache.setObject(colors as NSArray, forKey: key as NSString)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Lock-protected bounded memo table for `ThumbnailCache.cacheKey(for:size:)` so hot scroll/hover/preheat
/// lookups skip repeated SHA-256 hashing and `String`/`Data` allocations.
private final class CacheKeyMemo: @unchecked Sendable {
    struct LookupKey: Hashable {
        let id: String
        let fileSize: Int64
        let mtimeSec: Int
        let size: Int
    }

    private let lock = NSLock()
    private var entries: [LookupKey: String] = [:]
    private let maxCount: Int

    init(maxCount: Int = 20_000) {
        self.maxCount = max(1, maxCount)
    }

    func value(for key: LookupKey) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func insert(_ value: String, for key: LookupKey) {
        lock.lock()
        if entries.count >= maxCount {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = value
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        entries.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

/// Deterministic, thread-safe O(1) in-memory LRU store for tiny ~80px micro-thumbnails.
/// Unlike `NSCache` (which macOS `libcache` can evict unpredictably alongside larger image caches),
/// this keeps micro-thumbnails reliably pinned in RAM (~24 KB each; 2,500 ≈ 60 MB), evicts the oldest
/// tail entries in O(1) without sorting under lock, trims on `.warning`, and clears on `.critical`.
final class MicroImageMap: @unchecked Sendable {
    private struct Entry {
        var key: String
        var image: NSImage?
        var prev: Int // -1 = head (most recently used)
        var next: Int // -1 = tail (least recently used)
    }

    private let lock = NSLock()
    private var indexByKey: [String: Int] = [:]
    private var entries: [Entry] = []
    private var freeIndices: [Int] = []
    private var head: Int = -1
    private var tail: Int = -1
    private let maxCount: Int
    private var pressureSource: DispatchSourceMemoryPressure?

    init(maxCount: Int = 2_500, handleMemoryPressure: Bool = true) {
        self.maxCount = max(1, maxCount)
        if handleMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: .global(qos: .utility)
            )
            self.pressureSource = source
            source.setEventHandler { [weak self] in
                guard let self, let event = self.pressureSource?.data else { return }
                if event.contains(.critical) {
                    self.removeAll()
                } else if event.contains(.warning) {
                    self.trim(to: 0.5)
                }
            }
            source.resume()
        }
    }

    deinit {
        pressureSource?.cancel()
    }

    func object(forKey key: String) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = indexByKey[key], let image = entries[idx].image else { return nil }
        moveToFrontLocked(idx)
        return image
    }

    func setObject(_ image: NSImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let idx = indexByKey[key] {
            entries[idx].image = image
            moveToFrontLocked(idx)
            return
        }
        if indexByKey.count >= maxCount {
            // Evict the oldest ~10% (at least 1) from the LRU tail in O(1) per entry.
            let dropCount = max(1, maxCount / 10)
            evictOldestLocked(count: dropCount)
        }
        let idx: Int
        if let reused = freeIndices.popLast() {
            entries[reused] = Entry(key: key, image: image, prev: -1, next: head)
            idx = reused
        } else {
            idx = entries.count
            entries.append(Entry(key: key, image: image, prev: -1, next: head))
        }
        if head != -1 {
            entries[head].prev = idx
        } else {
            tail = idx
        }
        head = idx
        indexByKey[key] = idx
    }

    /// Drops the oldest entries to retain at most `fraction` (0.0...1.0) of cached images.
    func trim(to fraction: Double) {
        lock.lock()
        defer { lock.unlock() }
        let current = indexByKey.count
        guard current > 0 else { return }
        let keep = max(0, Int(Double(current) * min(1.0, max(0.0, fraction))))
        let dropCount = current - keep
        if dropCount > 0 {
            evictOldestLocked(count: dropCount)
        }
    }

    func removeAll() {
        lock.lock()
        indexByKey.removeAll(keepingCapacity: false)
        entries.removeAll(keepingCapacity: false)
        freeIndices.removeAll(keepingCapacity: false)
        head = -1
        tail = -1
        lock.unlock()
    }

    private func moveToFrontLocked(_ idx: Int) {
        guard idx != head else { return }
        let p = entries[idx].prev
        let n = entries[idx].next
        if p != -1 {
            entries[p].next = n
        }
        if n != -1 {
            entries[n].prev = p
        } else {
            tail = p
        }
        entries[idx].prev = -1
        entries[idx].next = head
        if head != -1 {
            entries[head].prev = idx
        } else {
            tail = idx
        }
        head = idx
    }

    private func evictOldestLocked(count dropCount: Int) {
        var remaining = dropCount
        while remaining > 0, tail != -1 {
            let idx = tail
            let prevIdx = entries[idx].prev
            let oldKey = entries[idx].key
            indexByKey.removeValue(forKey: oldKey)
            entries[idx].key = ""
            entries[idx].image = nil
            entries[idx].prev = -1
            entries[idx].next = -1
            freeIndices.append(idx)
            if prevIdx != -1 {
                entries[prevIdx].next = -1
                tail = prevIdx
            } else {
                head = -1
                tail = -1
            }
            remaining -= 1
        }
    }
}

/// Priority-bounded, deduplicated local SSD image decoder so scrolling a huge folder never
/// saturates all CPU cores with 80 simultaneous JPEG decodes and visible cards always decode first.
private actor DiskDecodeQueue {
    enum Priority: Sendable {
        case high // visible on-screen cards, viewer, inspector
        case low  // proactive lookahead preheating and offscreen cards
    }

    private struct Job {
        var isRunning: Bool
        var isHighPriority: Bool
        var isPrefetch: Bool
        var waiters: [UUID: CheckedContinuation<SendableImage?, Never>]
        let work: @Sendable () -> SendableImage?
    }

    private let maxConcurrent: Int
    private var activeCount = 0
    private var lastPrefetchSeq: UInt64 = 0
    private var highQueue: [String] = []
    private var lowQueue: [String] = []
    private var jobs: [String: Job] = [:]

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    /// Rolling window update (like PHCachingImageManager): keeps in-flight decodes running, ignores
    /// out-of-order older scroll ticks via `seq`, prunes stale queued prefetches from BOTH high and low queues,
    /// puts current visible cards at the very front of `highQueue`, and queues upcoming lookahead cards in `lowQueue`.
    func updatePrefetch(
        seq: UInt64 = 0,
        high: [(key: String, work: @Sendable () -> SendableImage?)],
        low: [(key: String, work: @Sendable () -> SendableImage?)]
    ) {
        if seq > 0 {
            guard seq >= lastPrefetchSeq else { return }
            lastPrefetchSeq = seq
        }
        let desiredHighKeys = Set(high.map(\.key))
        let desiredLowKeys = Set(low.map(\.key))

        // Prune stale high-priority prefetch cards that scrolled off screen so fast scrollbar drags
        // never pile hundreds of dead cards in front of the screen you stop on.
        highQueue.removeAll { key in
            guard !desiredHighKeys.contains(key),
                  let job = jobs[key],
                  !job.isRunning,
                  job.waiters.isEmpty else { return false }
            if desiredLowKeys.contains(key) {
                var demoted = job
                demoted.isHighPriority = false
                jobs[key] = demoted
                lowQueue.append(key)
            } else {
                jobs.removeValue(forKey: key)
            }
            return true
        }

        lowQueue.removeAll { key in
            guard !desiredLowKeys.contains(key),
                  let job = jobs[key],
                  !job.isRunning,
                  job.waiters.isEmpty else { return false }
            jobs.removeValue(forKey: key)
            return true
        }

        // Insert current visible cards at the FRONT of highQueue in screen order so whatever is on
        // screen right now always decodes before anything else.
        var promotedFront: [String] = []
        promotedFront.reserveCapacity(high.count)
        for (key, work) in high {
            if var existing = jobs[key] {
                existing.isPrefetch = true
                if !existing.isRunning {
                    if !existing.isHighPriority {
                        existing.isHighPriority = true
                        if let idx = lowQueue.firstIndex(of: key) { lowQueue.remove(at: idx) }
                        promotedFront.append(key)
                    } else if let idx = highQueue.firstIndex(of: key) {
                        highQueue.remove(at: idx)
                        promotedFront.append(key)
                    }
                }
                jobs[key] = existing
            } else {
                jobs[key] = Job(
                    isRunning: false,
                    isHighPriority: true,
                    isPrefetch: true,
                    waiters: [:],
                    work: work
                )
                promotedFront.append(key)
            }
        }
        if !promotedFront.isEmpty {
            highQueue.insert(contentsOf: promotedFront, at: 0)
        }

        for (key, work) in low {
            if jobs[key] != nil { continue }
            jobs[key] = Job(
                isRunning: false,
                isHighPriority: false,
                isPrefetch: true,
                waiters: [:],
                work: work
            )
            lowQueue.append(key)
        }

        pump()
    }

    func decode(
        key: String,
        priority: Priority,
        work: @escaping @Sendable () -> SendableImage?
    ) async -> SendableImage? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<SendableImage?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                addWaiter(key: key, id: waiterID, cont: cont, priority: priority, work: work)
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, id: waiterID) }
        }
    }

    private func addWaiter(
        key: String,
        id: UUID,
        cont: CheckedContinuation<SendableImage?, Never>,
        priority: Priority,
        work: @escaping @Sendable () -> SendableImage?
    ) {
        if var existing = jobs[key] {
            existing.waiters[id] = cont
            if !existing.isRunning && priority == .high && !existing.isHighPriority {
                existing.isHighPriority = true
                if let idx = lowQueue.firstIndex(of: key) {
                    lowQueue.remove(at: idx)
                }
                highQueue.append(key)
            }
            jobs[key] = existing
            return
        }

        jobs[key] = Job(
            isRunning: false,
            isHighPriority: priority == .high,
            isPrefetch: false,
            waiters: [id: cont],
            work: work
        )
        if priority == .high {
            highQueue.append(key)
        } else {
            lowQueue.append(key)
        }
        pump()
    }

    private func cancelWaiter(key: String, id: UUID) {
        guard let cont = jobs[key]?.waiters.removeValue(forKey: id) else { return }
        cont.resume(returning: nil)
        guard let job = jobs[key], job.waiters.isEmpty, !job.isRunning else { return }
        // If a card scrolled away and cancelled its high-priority wait, drop it from highQueue
        // even if a previous prefetch had touched it so it never blocks newly visible cards.
        if !job.isPrefetch || job.isHighPriority {
            jobs.removeValue(forKey: key)
            if job.isHighPriority {
                if let idx = highQueue.firstIndex(of: key) { highQueue.remove(at: idx) }
            } else {
                if let idx = lowQueue.firstIndex(of: key) { lowQueue.remove(at: idx) }
            }
        }
    }

    private func pump() {
        while activeCount < maxConcurrent {
            let nextKey: String
            if !highQueue.isEmpty {
                nextKey = highQueue.removeFirst()
            } else if !lowQueue.isEmpty {
                nextKey = lowQueue.removeFirst()
            } else {
                break
            }
            guard var job = jobs[nextKey], !job.isRunning,
                  (!job.waiters.isEmpty || job.isPrefetch) else { continue }
            job.isRunning = true
            jobs[nextKey] = job
            activeCount += 1
            let work = job.work
            let isHigh = job.isHighPriority
            Task.detached(priority: isHigh ? .userInitiated : .utility) {
                let result = work()
                await self.complete(key: nextKey, result: result)
            }
        }
    }

    private func complete(key: String, result: SendableImage?) {
        activeCount -= 1
        if let job = jobs.removeValue(forKey: key) {
            for cont in job.waiters.values {
                cont.resume(returning: result)
            }
        }
        pump()
    }
}

/// Two-tier local preview cache (small 560px + large 1,600px, with PNG transparency preservation)
/// backed by memory + SSD so browsing NAS shares stays instant.
///
/// - Grid cards, filmstrip, Inspector, and palette share the two permanent sizes (never 10 separate sizes).
/// - Small (560px) and large (1,600px) tiers live in separate RAM caches so loading large previews
///   never evicts hundreds of small grid thumbnails while scrolling big folders.
/// - Background preparation and grid cards share the exact same `PreviewLoader` key, so a file is never
///   read twice over the NAS and queued background work is promoted immediately when a card appears.
actor ThumbnailCache {
    static let shared = ThumbnailCache()

    /// Two permanent saved preview sizes (longest side, pixels), plus tiny ~80px micro-thumbnails
    /// kept in memory for the whole library so rapid scrollbar drags never show a wall of placeholders.
    nonisolated static let microTier = MicroThumbnailStore.maxPixelSize
    nonisolated static let smallTier = 560
    nonisolated static let largeTier = 1600
    nonisolated static let gridTiers = [smallTier, largeTier]
    nonisolated static let cacheFilePrefix = "v2_"
    nonisolated static let cacheKeyHexLength = 32
    private nonisolated static let hexTable: [UInt8] = Array("0123456789abcdef".utf8)

    /// Exact filename ownership check matching `diskURL(forKey:ext:in:)`:
    /// `v2_` + 32 lowercase hex characters + `.jpg` or `.png` (39 ASCII bytes total).
    /// Prevents cache clearing/pruning from ever matching unrelated user files like `v2_portrait.png`.
    nonisolated static func isManagedCacheFilename(_ name: String) -> Bool {
        let utf8 = name.utf8
        let expectedLen = 3 + cacheKeyHexLength + 4 // "v2_" + 32 hex + ".jpg" or ".png"
        guard utf8.count == expectedLen else { return false }
        var idx = utf8.startIndex
        guard utf8[idx] == 0x76 else { return false } // 'v'
        utf8.formIndex(after: &idx)
        guard utf8[idx] == 0x32 else { return false } // '2'
        utf8.formIndex(after: &idx)
        guard utf8[idx] == 0x5F else { return false } // '_'
        utf8.formIndex(after: &idx)
        for _ in 0..<cacheKeyHexLength {
            let b = utf8[idx]
            let isDigit = b >= 0x30 && b <= 0x39 // '0'...'9'
            let isLowerHex = b >= 0x61 && b <= 0x66 // 'a'...'f'
            if !isDigit && !isLowerHex { return false }
            utf8.formIndex(after: &idx)
        }
        guard utf8[idx] == 0x2E else { return false } // '.'
        utf8.formIndex(after: &idx)
        let e1 = utf8[idx]; utf8.formIndex(after: &idx)
        let e2 = utf8[idx]; utf8.formIndex(after: &idx)
        let e3 = utf8[idx]
        let isJpg = (e1 == 0x6A && e2 == 0x70 && e3 == 0x67) // "jpg"
        let isPng = (e1 == 0x70 && e2 == 0x6E && e3 == 0x67) // "png"
        return isJpg || isPng
    }

    /// Cap for eager background micro-thumbnail bitmap decoding so launching a 50k library never
    /// saturates CPU cores or evicts the active folder; everything else decodes on demand in ~0.15ms.
    private nonisolated static let eagerMicroDecodeLimit = 300

    private nonisolated let microMemoryCache = MicroImageMap(maxCount: 2_500, handleMemoryPressure: false)
    private nonisolated let microBlobs = MicroBlobIndex()
    private nonisolated let smallMemoryCache = SendableImageCache(countLimit: 1000, totalCostLimit: 240 * 1024 * 1024)
    private nonisolated let largeMemoryCache = SendableImageCache(countLimit: 28, totalCostLimit: 96 * 1024 * 1024)
    private nonisolated let fullImageCache = SendableImageCache(countLimit: 7, totalCostLimit: 180 * 1024 * 1024)
    /// Separate SSD decode lanes so slow 1,600px upgrades never block fast 560px grid cards.
    private nonisolated let smallDiskQueue = DiskDecodeQueue(maxConcurrent: 10)
    private nonisolated let largeDiskQueue = DiskDecodeQueue(maxConcurrent: 4)
    private nonisolated let diskCacheDir: URL
    private nonisolated let microStore: MicroThumbnailStore
    private nonisolated let microInitialLoadTask: Task<Void, Never>
    private nonisolated let paletteCache = SendablePaletteCache(countLimit: 500)
    private nonisolated let cacheKeyMemo = CacheKeyMemo(maxCount: 20_000)
    private nonisolated let memoryPressureSource: DispatchSourceMemoryPressure
    /// Monotonic counter so out-of-order scroll preheat Tasks never let an older tick prune the active screen.
    private nonisolated let preheatSeqLock = NSLock()
    private nonisolated(unsafe) var preheatSeq: UInt64 = 0
    private nonisolated(unsafe) var largePrewarmTask: Task<Void, Never>?
    /// Negative cache for 0-byte, corrupt, or unsupported files (keyed by path + size + mtime) so scrolling
    /// never re-hammers the NAS repeatedly for permanently unreadable files.
    private nonisolated let failedKeysLock = NSLock()
    private nonisolated(unsafe) var failedKeys: Set<String> = []
    /// Tracks 1,600px viewer preview keys whose `mtime` was already refreshed this session so repeat
    /// views avoid redundant APFS metadata writes.
    private nonisolated let touchedViewerKeysLock = NSLock()
    private nonisolated(unsafe) var touchedViewerKeys: Set<String> = []

    private nonisolated func nextPreheatSeq() -> UInt64 {
        preheatSeqLock.lock(); defer { preheatSeqLock.unlock() }
        preheatSeq &+= 1
        return preheatSeq
    }

    private nonisolated func isKnownFailed(_ key: String) -> Bool {
        failedKeysLock.lock(); defer { failedKeysLock.unlock() }
        return failedKeys.contains(key)
    }

    private nonisolated func markFailed(_ key: String) {
        failedKeysLock.lock(); defer { failedKeysLock.unlock() }
        if failedKeys.count >= 2000 { failedKeys.removeAll(keepingCapacity: true) }
        failedKeys.insert(key)
    }

    private nonisolated func markViewerKeyTouchedIfNeeded(_ key: String) -> Bool {
        touchedViewerKeysLock.lock(); defer { touchedViewerKeysLock.unlock() }
        if touchedViewerKeys.contains(key) {
            return false
        }
        if touchedViewerKeys.count >= 2_000 {
            touchedViewerKeys.removeAll(keepingCapacity: true)
        }
        touchedViewerKeys.insert(key)
        return true
    }

    private nonisolated func clearTouchedViewerKeys() {
        touchedViewerKeysLock.lock()
        touchedViewerKeys.removeAll(keepingCapacity: false)
        touchedViewerKeysLock.unlock()
    }

    private nonisolated func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        if event.contains(.critical) {
            largeMemoryCache.removeAll()
            fullImageCache.removeAll()
            smallMemoryCache.removeAll()
            microMemoryCache.removeAll()
            paletteCache.removeAll()
            cacheKeyMemo.removeAll()
            clearTouchedViewerKeys()
        } else if event.contains(.warning) {
            largeMemoryCache.removeAll()
            smallMemoryCache.removeAll()
            microMemoryCache.trim(to: 0.5)
        }
    }

    private nonisolated func memoryCache(for tier: Int) -> SendableImageCache {
        tier <= Self.smallTier ? smallMemoryCache : largeMemoryCache
    }

    private nonisolated func diskQueue(for tier: Int) -> DiskDecodeQueue {
        tier <= Self.smallTier ? smallDiskQueue : largeDiskQueue
    }

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let appCacheDir = caches.appendingPathComponent("com.atelier.AssetManager", isDirectory: true)
        diskCacheDir = appCacheDir.appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskCacheDir, withIntermediateDirectories: true)
        microStore = MicroThumbnailStore(cacheDirectory: appCacheDir)

        // Immediately load all compressed ~2 KB micro-thumbnail blobs into RAM ONCE (~15ms sequential SQLite read)
        // so every card has an instant Frame-1 fallback and `warmMicroThumbnails` / `extractColorKeys`
        // await this single load instead of re-reading the entire database from disk.
        let store = microStore
        let blobIndex = microBlobs
        microInitialLoadTask = Task.detached(priority: .userInitiated) {
            blobIndex.merge(store.readAllBlobs())
        }

        // Respond to macOS memory pressure by trimming caches on `.warning` and clearing all RAM caches on `.critical`.
        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        memoryPressureSource = pressure
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            self.handleMemoryPressure(self.memoryPressureSource.data)
        }
        pressure.resume()

        // Quietly clean up pre-v2 multi-tier cache files left on disk after upgrading (one-time per install).
        if !UserDefaults.standard.bool(forKey: Self.legacyLargeSweepKey) {
            let dir = diskCacheDir
            Task.detached(priority: .background) {
                try? await Task.sleep(for: .seconds(15))
                Self.cleanupLegacyFiles(in: dir)
            }
        }
    }

    deinit {
        memoryPressureSource.cancel()
    }

    /// Smallest permanent tier that fills a card of `size` points at `scale` (Retina = 2) without stretching.
    nonisolated static func gridTier(forCard size: CGSize, aspectRatio: CGFloat, scale: CGFloat) -> Int {
        let r = max(0.05, aspectRatio)
        let w = size.width * scale, h = size.height * scale
        let needed = r >= 1 ? max(w, h * r) : max(h, w / r)
        return needed <= CGFloat(smallTier) ? smallTier : largeTier
    }

    /// Instant RAM lookup for the tiny ~80px micro-thumbnail (0ms RAM bitmap hit, or ~0.15ms synchronous
    /// decode from the in-memory 2 KB compressed blob so fast scrollbar drags never show placeholders).
    nonisolated func cachedMicroThumbnail(for item: AssetItem) -> NSImage? {
        cachedMicroThumbnail(forSmallKey: cacheKey(for: item, size: Self.smallTier))
    }

    private nonisolated func cachedMicroThumbnail(forSmallKey key: String) -> NSImage? {
        if let mem = microMemoryCache.object(forKey: key) {
            return mem
        }
        if let blob = microBlobs.data(forKey: key), let decoded = MicroThumbnailStore.decodeBlob(blob) {
            microMemoryCache.setObject(decoded, forKey: key)
            return decoded
        }
        return nil
    }

    /// Instant RAM lookup returning the sharpest image currently in memory (1,600 -> 560 -> 112 micro)
    /// along with its tier so grid cards know whether to keep upgrading to 560/1,600.
    nonisolated func cachedBestGridThumbnail(for item: AssetItem, upTo tier: Int) -> (image: NSImage, tier: Int)? {
        var smallKey: String?
        for size in Self.gridTiers.reversed() where size <= tier {
            let key = cacheKey(for: item, size: size)
            if size == Self.smallTier { smallKey = key }
            if let mem = memoryCache(for: size).object(forKey: key) {
                return (mem, size)
            }
        }
        let resolvedSmallKey = smallKey ?? cacheKey(for: item, size: Self.smallTier)
        if let micro = cachedMicroThumbnail(forSmallKey: resolvedSmallKey) {
            return (micro, Self.microTier)
        }
        return nil
    }

    /// Instant RAM lookup for an *exact* preview tier (used by the fast-scroll debounce check).
    nonisolated func cachedExactGridThumbnail(for item: AssetItem, tier: Int) -> NSImage? {
        memoryCache(for: tier).object(forKey: cacheKey(for: item, size: tier))
    }

    /// Clears cached 1,600 px viewer previews from RAM (called alongside disk clear in Settings).
    nonisolated func clearViewerMemoryCache() {
        largeMemoryCache.removeAll()
        clearTouchedViewerKeys()
    }

    /// Synchronous 0ms RAM lookup for an already-decoded full-screen image (3,200px RAM-only copy).
    nonisolated func syncFullImage(for item: AssetItem) -> NSImage? {
        let key = cacheKey(for: item, size: 3200)
        return fullImageCache.object(forKey: key)
    }

    /// Synchronous 0ms RAM lookup for the best already-cached preview image (largest first).
    nonisolated func syncPreviewImage(for item: AssetItem) -> NSImage? {
        if let full = syncFullImage(for: item) {
            return full
        }
        for size in Self.gridTiers.reversed() {
            if let mem = memoryCache(for: size).object(forKey: cacheKey(for: item, size: size)) {
                return mem
            }
        }
        return nil
    }

    /// Returns the best already-cached preview image (memory first, then local disk cache) for instant blur-up.
    nonisolated func cachedPreview(for item: AssetItem) async -> SendableImage? {
        if let mem = syncPreviewImage(for: item) {
            return SendableImage(nsImage: mem)
        }
        for size in Self.gridTiers.reversed() {
            let key = cacheKey(for: item, size: size)
            if let loaded = await loadFromDiskQueued(key: key, tier: size, priority: .high) {
                return loaded
            }
        }
        return nil
    }

    /// Decodes a crisp full-screen viewer image (RAM-only, capped at 3,200px) off the main thread.
    /// When opened in the `.viewer` lane, quietly saves a compact 1,600px copy to local SSD from the
    /// already-decoded pixels (zero extra NAS read) so repeat opens sharpen in ~5–8ms across restarts.
    nonisolated func fullImage(
        for item: AssetItem,
        maxPixelSize: Int = 3200,
        lane: PreviewLoader.Lane = .viewer
    ) async -> SendableImage? {
        let key = cacheKey(for: item, size: maxPixelSize)
        if let mem = fullImageCache.object(forKey: key) {
            return SendableImage(nsImage: mem)
        }
        return await PreviewLoader.shared.load(key: "full|" + key, lane: lane) { [self] in
            if let mem = fullImageCache.object(forKey: key) { return SendableImage(nsImage: mem) }
            let decoded: NSImage? = Self.generateImageThumbnail(url: item.url, maxPixelSize: CGFloat(maxPixelSize))
                ?? Self.decodedImage(at: item.url)
            guard let decoded else { return nil }
            fullImageCache.setObject(decoded, forKey: key, cost: Self.cost(of: decoded))
            let sendable = SendableImage(nsImage: decoded)
            if lane == .viewer {
                let largeKey = cacheKey(for: item, size: Self.largeTier)
                if existingDiskURL(forKey: largeKey, tier: Self.largeTier) == nil {
                    Task.detached(priority: .utility) { [self] in
                        guard self.existingDiskURL(forKey: largeKey, tier: Self.largeTier) == nil,
                              let large = Self.downsample(sendable.nsImage, maxPixelSize: Self.largeTier)
                        else { return }
                        self.largeMemoryCache.setObject(large, forKey: largeKey, cost: Self.cost(of: large))
                        self.saveToDisk(image: large, key: largeKey, tier: Self.largeTier, saveMicro: false)
                    }
                }
            }
            return sendable
        }
    }

    /// A preview of `item` quantized to the two permanent tiers (`smallTier` or `largeTier`):
    /// checks RAM, then saved SSD copy (via the bounded priority queue), then generates through `PreviewLoader`.
    nonisolated func thumbnail(
        for item: AssetItem,
        maxPixelSize: CGFloat = CGFloat(smallTier),
        lane: PreviewLoader.Lane = .grid,
        generate: Bool = true,
        highPriority: Bool = true
    ) async -> SendableImage? {
        let tier = Int(maxPixelSize) <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        let cache = memoryCache(for: tier)
        if let mem = cache.object(forKey: key) {
            return SendableImage(nsImage: mem)
        }

        if let diskLoaded = await loadFromDiskQueued(key: key, tier: tier, priority: highPriority ? .high : .low) {
            return diskLoaded
        }
        if Task.isCancelled || !generate || isKnownFailed(key) { return nil }

        let loaded = await PreviewLoader.shared.load(key: key, lane: lane) { [self] in
            if let mem = cache.object(forKey: key) { return SendableImage(nsImage: mem) }
            if let diskImage = loadFromDisk(key: key, tier: tier) { return SendableImage(nsImage: diskImage) }
            guard let generated = await Self.generate(for: item, maxPixelSize: CGFloat(tier)) else {
                if !Task.isCancelled { markFailed(key) }
                return nil
            }
            let sendable = SendableImage(nsImage: generated)
            let shouldSaveMicro = (tier == Self.smallTier)
            if lane == .background {
                saveToDisk(image: generated, key: key, tier: tier, saveMicro: shouldSaveMicro)
            } else {
                // Release the bounded NAS slot and return pixels to the UI immediately; encode/write off-lane.
                Task.detached(priority: .utility) { [self] in
                    self.saveToDisk(image: sendable.nsImage, key: key, tier: tier, saveMicro: shouldSaveMicro)
                }
            }
            return sendable
        }
        if let loaded {
            cache.setObject(loaded.nsImage, forKey: key, cost: Self.cost(of: loaded.nsImage))
        }
        return loaded
    }

    /// Updates the rolling SSD-to-RAM prefetch window without cancelling in-flight decodes.
    /// Visible cards are promoted to high priority; lookahead cards fill the low-priority lane;
    /// stale queued prefetches behind the scroll position are pruned automatically.
    nonisolated func updateRollingSmallPreheat(visible: [AssetItem], ahead: [AssetItem]) {
        guard !visible.isEmpty || !ahead.isEmpty else { return }
        let tier = Self.smallTier
        let seq = nextPreheatSeq()
        Task.detached(priority: .userInitiated) { [self] in
            func makeEntries(_ list: [AssetItem]) -> [(key: String, work: @Sendable () -> SendableImage?)] {
                var entries: [(key: String, work: @Sendable () -> SendableImage?)] = []
                entries.reserveCapacity(list.count)
                for item in list {
                    let key = cacheKey(for: item, size: tier)
                    if smallMemoryCache.object(forKey: key) != nil { continue }
                    entries.append((key: key, work: { [self] in
                        if let mem = smallMemoryCache.object(forKey: key) {
                            return SendableImage(nsImage: mem)
                        }
                        guard let img = loadFromDisk(key: key) else { return nil }
                        smallMemoryCache.setObject(img, forKey: key, cost: Self.cost(of: img))
                        return SendableImage(nsImage: img)
                    }))
                }
                return entries
            }
            let highEntries = makeEntries(visible)
            let lowEntries = makeEntries(ahead)
            guard !highEntries.isEmpty || !lowEntries.isEmpty else { return }
            await smallDiskQueue.updatePrefetch(seq: seq, high: highEntries, low: lowEntries)
        }
    }

    /// Debounce (in ms) before generating an uncached 1,600px preview from the original file:
    /// 0ms when stationary or right after a grid size/layout change (instant settle like Apple Photos),
    /// 120ms only while actively scrolling fast so flings never flood the NAS.
    nonisolated static func largeUpgradeDelayMs(isScrollingActively: Bool, isRecentSizeChange: Bool) -> Int {
        guard isScrollingActively && !isRecentSizeChange else { return 0 }
        return 120
    }

    /// Immediately pre-warms visible 1,600px cards at Frame 0 of a size or layout change so local SSD
    /// copies finish decoding during the 0.34s dissolve and uncached originals start sharpening immediately.
    nonisolated func prewarmVisibleLarge(items: [AssetItem]) {
        preheatSeqLock.lock()
        largePrewarmTask?.cancel()
        guard !items.isEmpty else {
            largePrewarmTask = nil
            preheatSeqLock.unlock()
            return
        }
        let batch = Array(items.prefix(24))
        let task = Task.detached(priority: .userInitiated) { [self] in
            let largeSize = CGFloat(Self.largeTier)
            await withTaskGroup(of: Void.self) { group in
                for item in batch {
                    if Task.isCancelled { break }
                    if self.cachedExactGridThumbnail(for: item, tier: Self.largeTier) != nil { continue }
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        _ = await self.thumbnail(for: item, maxPixelSize: largeSize, generate: true, highPriority: true)
                    }
                }
            }
        }
        largePrewarmTask = task
        preheatSeqLock.unlock()
    }

    /// One-shot background preheat (used at startup and folder switch) through the rolling queue.
    nonisolated func preheatSmallThumbnails(for items: [AssetItem], highPriority: Bool = false) async {
        guard !items.isEmpty else { return }
        updateRollingSmallPreheat(
            visible: highPriority ? items : [],
            ahead: highPriority ? [] : items
        )
    }

    /// Warms ~80px micro-thumbnails into RAM for the entire library in the background (100% local SSD,
    /// zero NAS reads): loads existing blobs from `micro_thumbs.sqlite` in one sequential pass and quietly
    /// backfills any missing ones from already-saved local 560px previews.
    nonisolated func warmMicroThumbnails(for items: [AssetItem]) async {
        guard !items.isEmpty else { return }
        let smallTier = Self.smallTier
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        var targetKeys: [String] = []
        targetKeys.reserveCapacity(items.count)
        for item in items {
            let key = cacheKey(for: item, size: smallTier)
            if microMemoryCache.object(forKey: key) != nil { continue }
            if seen.insert(key).inserted {
                targetKeys.append(key)
            }
        }
        guard !targetKeys.isEmpty else { return }

        // Await the single launch-time SQLite blob read instead of re-reading the full DB on every scan.
        await microInitialLoadTask.value
        var toDecode: [(key: String, data: Data)] = []
        var missingFromDB: [String] = []
        toDecode.reserveCapacity(targetKeys.count)
        for key in targetKeys {
            if let blob = microBlobs.data(forKey: key) {
                toDecode.append((key, blob))
            } else {
                missingFromDB.append(key)
            }
        }

        // Phase 1: Eagerly decode only the first 300 items (active folder's top items passed first by
        // LibraryStore) into `microMemoryCache`. Everything else stays compressed in `microBlobs`
        // (~2 KB each) and decodes synchronously on demand in ~0.15ms when scrolled into view.
        let eagerCount = min(Self.eagerMicroDecodeLimit, toDecode.count)
        if eagerCount > 0 {
            let decodeList = Array(toDecode.prefix(eagerCount))
            await withTaskGroup(of: Void.self) { group in
                var next = 0
                let concurrency = min(8, decodeList.count)
                for _ in 0..<concurrency {
                    let entry = decodeList[next]; next += 1
                    group.addTask { [self] in
                        if let img = MicroThumbnailStore.decodeBlob(entry.data) {
                            self.microMemoryCache.setObject(img, forKey: entry.key)
                        }
                    }
                }
                while await group.next() != nil {
                    if Task.isCancelled { group.cancelAll(); break }
                    if next < decodeList.count {
                        let entry = decodeList[next]; next += 1
                        group.addTask { [self] in
                            if let img = MicroThumbnailStore.decodeBlob(entry.data) {
                                self.microMemoryCache.setObject(img, forKey: entry.key)
                            }
                        }
                    }
                }
            }
        }

        guard !Task.isCancelled, !missingFromDB.isEmpty else { return }

        // Phase 2: One-time local backfill from already-saved 560px SSD files (zero NAS traffic).
        // Save all backfilled blobs into `microBlobs` and SQLite, but only populate `microMemoryCache`
        // for the first 300 items so backfilling thousands of files never evicts the active folder.
        let existingFiles = savedDiskFilenames()
        var localSources: [(key: String, url: URL, cacheInRAM: Bool)] = []
        localSources.reserveCapacity(missingFromDB.count)
        for key in missingFromDB {
            let cacheInRAM = localSources.count < Self.eagerMicroDecodeLimit
            let jpgName = "\(Self.cacheFilePrefix)\(key).jpg"
            if existingFiles.contains(jpgName) {
                localSources.append((key, diskCacheDir.appendingPathComponent(jpgName), cacheInRAM))
            } else {
                let pngName = "\(Self.cacheFilePrefix)\(key).png"
                if existingFiles.contains(pngName) {
                    localSources.append((key, diskCacheDir.appendingPathComponent(pngName), cacheInRAM))
                }
            }
        }
        guard !localSources.isEmpty else { return }

        let sources = localSources
        await withTaskGroup(of: (String, Data)?.self) { group in
            var next = 0
            let concurrency = min(6, sources.count)
            var pendingWrites: [(String, Data)] = []
            pendingWrites.reserveCapacity(100)

            for _ in 0..<concurrency {
                let src = sources[next]; next += 1
                group.addTask { [self] in
                    guard let made = MicroThumbnailStore.makeMicro(fromLocalPreviewURL: src.url) else { return nil }
                    self.microBlobs.set(made.data, forKey: src.key)
                    if src.cacheInRAM {
                        self.microMemoryCache.setObject(made.image, forKey: src.key)
                    }
                    return (src.key, made.data)
                }
            }

            while let produced = await group.next() {
                if let entry = produced {
                    pendingWrites.append(entry)
                    if pendingWrites.count >= 100 {
                        microStore.saveBatch(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                }
                if Task.isCancelled { group.cancelAll(); break }
                if next < sources.count {
                    let src = sources[next]; next += 1
                    group.addTask { [self] in
                        guard let made = MicroThumbnailStore.makeMicro(fromLocalPreviewURL: src.url) else { return nil }
                        self.microBlobs.set(made.data, forKey: src.key)
                        if src.cacheInRAM {
                            self.microMemoryCache.setObject(made.image, forKey: src.key)
                        }
                        return (src.key, made.data)
                    }
                }
            }
            if !pendingWrites.isEmpty {
                microStore.saveBatch(pendingWrites)
            }
        }
    }

    /// Extracts perceptual OKLCH `ColorSortKey`s in parallel using **only local RAM and SSD caches**
    /// (micro-thumbnails -> compressed micro blobs -> cached 560px RAM/SSD previews, zero NAS reads).
    nonisolated func extractColorKeys(for items: [AssetItem]) async -> [String: UInt32] {
        guard !items.isEmpty else { return [:] }
        // Guarantee launch-time micro-thumbnail blobs are loaded before Color Sort runs (zero NAS reads).
        await microInitialLoadTask.value
        let smallTier = Self.smallTier
        let diskDir = diskCacheDir
        let prefix = Self.cacheFilePrefix

        // Lazily scan `Thumbnails/` only if an item misses both `microMemoryCache` and `microBlobs`.
        final class LazyDiskNames: @unchecked Sendable {
            private let lock = NSLock()
            private var cached: Set<String>?
            private let load: @Sendable () -> Set<String>
            init(load: @escaping @Sendable () -> Set<String>) { self.load = load }
            func names() -> Set<String> {
                lock.lock(); defer { lock.unlock() }
                if let cached { return cached }
                let loaded = load()
                cached = loaded
                return loaded
            }
        }
        let lazyDiskNames = LazyDiskNames { [self] in self.savedDiskFilenames() }

        let work: [(id: String, key: String)] = items.map { ($0.id, cacheKey(for: $0, size: smallTier)) }

        func localCGImage(for key: String) -> CGImage? {
            if let micro = microMemoryCache.object(forKey: key),
               let cg = micro.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return cg
            }
            if let blob = microBlobs.data(forKey: key),
               let micro = MicroThumbnailStore.decodeBlob(blob) {
                microMemoryCache.setObject(micro, forKey: key)
                if let cg = micro.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    return cg
                }
            }
            if let small = smallMemoryCache.object(forKey: key),
               let cg = small.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return cg
            }
            let existingFiles = lazyDiskNames.names()
            let jpgName = "\(prefix)\(key).jpg"
            let pngName = "\(prefix)\(key).png"
            let url: URL?
            if existingFiles.contains(jpgName) {
                url = diskDir.appendingPathComponent(jpgName)
            } else if existingFiles.contains(pngName) {
                url = diskDir.appendingPathComponent(pngName)
            } else {
                url = nil
            }
            guard let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 64,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        }

        return await withTaskGroup(of: (String, UInt32)?.self, returning: [String: UInt32].self) { group in
            var results: [String: UInt32] = [:]
            results.reserveCapacity(work.count)
            var next = 0
            let concurrency = min(8, work.count)
            for _ in 0..<concurrency {
                let entry = work[next]; next += 1
                group.addTask {
                    guard let cg = localCGImage(for: entry.key),
                          let key = ColorSortKey.extract(from: cg) else { return nil }
                    return (entry.id, key.packed)
                }
            }
            while let pair = await group.next() {
                if let pair {
                    results[pair.0] = pair.1
                }
                if Task.isCancelled { group.cancelAll(); break }
                if next < work.count {
                    let entry = work[next]; next += 1
                    group.addTask {
                        guard let cg = localCGImage(for: entry.key),
                              let key = ColorSortKey.extract(from: cg) else { return nil }
                        return (entry.id, key.packed)
                    }
                }
            }
            return results
        }
    }

    /// Snapshot of all filenames currently saved in the local disk cache (one directory read instead of
    /// thousands of per-file `stat()` calls when checking which assets need background preparation).
    nonisolated func savedDiskFilenames() -> Set<String> {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: diskCacheDir.path) else {
            return []
        }
        return Set(names)
    }

    /// Fast O(1) check against a `savedDiskFilenames()` snapshot.
    nonisolated func hasSavedCopy(for item: AssetItem, size: Int, in existingFiles: Set<String>) -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        return existingFiles.contains("\(Self.cacheFilePrefix)\(key).jpg")
            || existingFiles.contains("\(Self.cacheFilePrefix)\(key).png")
    }

    /// True if a copy of this tier is already saved on the Mac (PNG or JPEG).
    nonisolated func hasSavedCopy(for item: AssetItem, size: Int) -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        return existingDiskURL(forKey: cacheKey(for: item, size: tier), tier: tier) != nil
    }

    /// Makes and saves a copy ahead of time in the background lane without filling RAM.
    /// Shares the exact same load key as `thumbnail(...)` so a visible card promotes this job instead of
    /// reading the NAS twice.
    @discardableResult
    nonisolated func prepareSavedCopy(for item: AssetItem, size: Int, lane: PreviewLoader.Lane = .background) async -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        if existingDiskURL(forKey: key, tier: tier) != nil { return true }
        let loaded = await PreviewLoader.shared.load(key: key, lane: lane) { [self] in
            if let existing = loadFromDisk(key: key, tier: tier) { return SendableImage(nsImage: existing) }
            guard let generated = await Self.generate(for: item, maxPixelSize: CGFloat(tier)) else { return nil }
            saveToDisk(image: generated, key: key, tier: tier, saveMicro: tier == Self.smallTier)
            return SendableImage(nsImage: generated)
        }
        return loaded != nil
    }

    /// Extracts dominant colors by reusing the saved `smallTier` copy (never generating a separate tiny file).
    func dominantPalette(for item: AssetItem) async -> [Color] {
        let key = "pal_\(item.id)_\(item.dateModified.timeIntervalSince1970)"
        if let cached = paletteCache.object(forKey: key) {
            return cached.map { Color(nsColor: $0) }
        }
        guard let thumb = await thumbnail(for: item, maxPixelSize: CGFloat(Self.smallTier), lane: .viewer)?.nsImage,
              let cgImage = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }

        let colors = extractPalette(from: cgImage, count: 5)
        paletteCache.setObject(colors, forKey: key)
        return colors.map { Color(nsColor: $0) }
    }

    // MARK: - Disk & Transparency Helpers

    private nonisolated func cacheKey(for item: AssetItem, size: Int) -> String {
        let mtimeSec = Int(item.dateModified.timeIntervalSince1970)
        let lookup = CacheKeyMemo.LookupKey(
            id: item.id,
            fileSize: item.fileSize,
            mtimeSec: mtimeSec,
            size: size
        )
        if let cached = cacheKeyMemo.value(for: lookup) {
            return cached
        }
        let raw = "\(item.id)|\(item.fileSize)|\(mtimeSec)|\(size)|v2"
        let digest = SHA256.hash(data: Data(raw.utf8))
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for byte in digest.prefix(16) {
            out.append(Self.hexTable[Int(byte >> 4)])
            out.append(Self.hexTable[Int(byte & 0x0F)])
        }
        let key = String(decoding: out, as: UTF8.self)
        cacheKeyMemo.insert(key, for: lookup)
        return key
    }

    private nonisolated func cacheDirectory(for tier: Int) -> URL {
        tier > Self.smallTier ? CacheRuntimeConfig.shared.activeViewerCacheDir() : diskCacheDir
    }

    private nonisolated func diskURL(forKey key: String, ext: String, in dir: URL) -> URL {
        dir.appendingPathComponent("\(Self.cacheFilePrefix)\(key).\(ext)")
    }

    private nonisolated func existingDiskURL(forKey key: String, tier: Int = smallTier) -> URL? {
        let fm = FileManager.default
        let primaryDir = cacheDirectory(for: tier)
        // Most assets are opaque JPEGs; checking .jpg first cuts failed stat() syscalls nearly in half.
        let jpg = diskURL(forKey: key, ext: "jpg", in: primaryDir)
        if fm.fileExists(atPath: jpg.path) { return jpg }
        let png = diskURL(forKey: key, ext: "png", in: primaryDir)
        if fm.fileExists(atPath: png.path) { return png }
        // Backward compatibility: check legacy Thumbnails dir for pre-v0.5.182 1,600px files.
        if tier > Self.smallTier, primaryDir != diskCacheDir {
            let legacyJpg = diskURL(forKey: key, ext: "jpg", in: diskCacheDir)
            if fm.fileExists(atPath: legacyJpg.path) { return legacyJpg }
            let legacyPng = diskURL(forKey: key, ext: "png", in: diskCacheDir)
            if fm.fileExists(atPath: legacyPng.path) { return legacyPng }
        }
        return nil
    }

    private nonisolated func loadFromDisk(key: String, tier: Int = smallTier) -> NSImage? {
        guard let url = existingDiskURL(forKey: key, tier: tier) else { return nil }
        if tier > Self.smallTier && markViewerKeyTouchedIfNeeded(key) {
            // Touch mtime at most once per session so LRU pruning keeps recently viewed photos
            // without hammering APFS metadata on repeat views.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return Self.decodedImage(at: url)
    }

    private nonisolated func loadFromDiskQueued(
        key: String,
        tier: Int,
        priority: DiskDecodeQueue.Priority
    ) async -> SendableImage? {
        let cache = memoryCache(for: tier)
        if let mem = cache.object(forKey: key) {
            return SendableImage(nsImage: mem)
        }
        return await diskQueue(for: tier).decode(key: key, priority: priority) { [self] in
            if let mem = cache.object(forKey: key) {
                return SendableImage(nsImage: mem)
            }
            guard let img = loadFromDisk(key: key, tier: tier) else { return nil }
            cache.setObject(img, forKey: key, cost: Self.cost(of: img))
            return SendableImage(nsImage: img)
        }
    }

    /// Saves transparent images as PNG (preserving see-through areas on PNGs/stickers/WebPs) and opaque
    /// images as compact 90% JPEG. For 560px previews, also saves a ~80px micro-thumbnail locally.
    private nonisolated func saveToDisk(image: NSImage, key: String, tier: Int = smallTier, saveMicro: Bool = false) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let keepAlpha = Self.hasMeaningfulAlpha(cg)
        let ext = keepAlpha ? "png" : "jpg"
        let uti = keepAlpha ? UTType.png.identifier : UTType.jpeg.identifier
        let dir = cacheDirectory(for: tier)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = diskURL(forKey: key, ext: ext, in: dir)

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else { return }
        let props: CFDictionary? = keepAlpha ? nil : ([kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        CGImageDestinationAddImage(dest, cg, props)
        guard CGImageDestinationFinalize(dest) else { return }
        try? (data as Data).write(to: url, options: .atomic)

        if tier > Self.smallTier {
            CacheRuntimeConfig.shared.noteViewerCacheWrite()
        }

        if saveMicro, let micro = MicroThumbnailStore.encodeMicro(from: cg, preserveAlpha: keepAlpha) {
            microBlobs.set(micro.data, forKey: key)
            microMemoryCache.setObject(micro.image, forKey: key)
            microStore.save(key: key, data: micro.data)
        }
    }

    /// Exact full-resolution check for whether an image actually has any see-through pixel, so opaque
    /// PNG screenshots stay compact JPEGs while stickers and PNGs with even tiny (e.g. 1×1 or 8×8)
    /// transparent regions preserve PNG transparency. Zero-copy direct byte scan for standard 32-bit
    /// buffers, with a bounded-memory full-resolution RGBA8 strip fallback for 16-bit/exotic formats.
    nonisolated static func hasMeaningfulAlpha(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return false }

        if cgImage.bitsPerComponent == 8 && cgImage.bitsPerPixel == 32,
           let alphaOffset = alphaByteOffset(for: cgImage.alphaInfo, bitmapInfo: cgImage.bitmapInfo),
           let cfData = cgImage.dataProvider?.data,
           let ptr = CFDataGetBytePtr(cfData) {
            let bytesPerRow = cgImage.bytesPerRow
            let totalBytes = CFDataGetLength(cfData)
            if bytesPerRow >= width * 4 && bytesPerRow * (height - 1) + width * 4 <= totalBytes {
                for y in 0..<height {
                    var idx = y * bytesPerRow + alphaOffset
                    let end = y * bytesPerRow + width * 4
                    while idx < end {
                        if ptr[idx] < 255 { return true }
                        idx += 4
                    }
                }
                return false
            }
        }

        // Exact full-resolution fallback for 16-bit/float/indexed formats, rendered in horizontal
        // RGBA8 strips so memory stays bounded even for very large images while checking every pixel.
        let stripHeight = min(height, 256)
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 255, count: bytesPerRow * stripHeight)
        let rgbSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        var stripY = 0
        while stripY < height {
            let rows = min(stripHeight, height - stripY)
            guard let slice = cgImage.cropping(to: CGRect(x: 0, y: stripY, width: width, height: rows)),
                  let ctx = CGContext(
                      data: &rgba,
                      width: width,
                      height: rows,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: rgbSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return true }
            ctx.setBlendMode(.copy)
            ctx.draw(slice, in: CGRect(x: 0, y: 0, width: width, height: rows))
            let byteCount = bytesPerRow * rows
            var idx = 3
            while idx < byteCount {
                if rgba[idx] < 255 { return true }
                idx += 4
            }
            stripY += rows
        }
        return false
    }

    private nonisolated static func alphaByteOffset(for alphaInfo: CGImageAlphaInfo, bitmapInfo: CGBitmapInfo) -> Int? {
        let order = bitmapInfo.intersection(.byteOrderMask)
        let isLittle = (order == .byteOrder32Little)
        let isBigOrDefault = (order == .byteOrder32Big || order == CGBitmapInfo(rawValue: 0))
        guard isLittle || isBigOrDefault else { return nil }
        switch alphaInfo {
        case .premultipliedLast, .last:
            return isLittle ? 0 : 3
        case .premultipliedFirst, .first:
            return isLittle ? 3 : 0
        default:
            return nil
        }
    }

    nonisolated static let legacyLargeSweepKey = "AssetManager.didSweepLegacyLargeThumbnails.v1"

    /// Removes pre-v2 files and (once per install) any leftover pre-v0.5.182 large (>560px)
    /// viewer previews that were stored inside `Thumbnails/` before `ViewerPreviews/` existed.
    @discardableResult
    nonisolated static func cleanupLegacyFiles(
        in dir: URL,
        userDefaults: UserDefaults = .standard
    ) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return 0 }
        var removed = 0
        for name in names where !name.hasPrefix(cacheFilePrefix) && !name.hasPrefix(".") {
            if (try? fm.removeItem(at: dir.appendingPathComponent(name))) != nil {
                removed += 1
            }
        }

        if !userDefaults.bool(forKey: legacyLargeSweepKey) {
            for name in names where name.hasPrefix(cacheFilePrefix) {
                let url = dir.appendingPathComponent(name)
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
                    continue
                }
                let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
                let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
                if max(w, h) > smallTier {
                    if (try? fm.removeItem(at: url)) != nil {
                        removed += 1
                    }
                }
            }
            userDefaults.set(true, forKey: legacyLargeSweepKey)
        }
        return removed
    }

    // MARK: - Generation

    private nonisolated static func generate(for item: AssetItem, maxPixelSize: CGFloat) async -> NSImage? {
        switch item.mediaType {
        case .image:
            return generateImageThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        case .video:
            return await generateVideoThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        case .design, .other:
            if item.isPDFCompatible {
                if Task.isCancelled { return nil }
                if let pdfThumb = generatePDFThumbnail(url: item.url, maxPixelSize: maxPixelSize) {
                    return pdfThumb
                }
            }
            return await generateQuickLookThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        }
    }

    nonisolated static func generatePDFThumbnail(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard maxPixelSize > 0,
              let doc = PDFDocument(url: url),
              !doc.isLocked,
              doc.pageCount > 0,
              let page = doc.page(at: 0) else {
            return nil
        }
        let box = page.bounds(for: .cropBox)
        let rot = abs(page.rotation) % 180
        let effW = abs(rot == 90 ? box.height : box.width)
        let effH = abs(rot == 90 ? box.width : box.height)
        guard maxPixelSize.isFinite,
              effW.isFinite, effH.isFinite,
              effW > 0, effH > 0,
              effW < 1_000_000, effH < 1_000_000 else { return nil }

        let scale = maxPixelSize / max(effW, effH)
        let dstW = max(1, Int((effW * scale).rounded()))
        let dstH = max(1, Int((effH * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: dstW, height: dstH))

        ctx.saveGState()
        // `PDFPage.draw(with: .cropBox, to:)` already applies `page.transform(for: .cropBox)`
        // (mapping cropBox origin to (0, 0) and rotating into (0..effW, 0..effH)), so we only scale to fit.
        ctx.scaleBy(x: CGFloat(dstW) / effW, y: CGFloat(dstH) / effH)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: dstW, height: dstH))
    }

    private nonisolated static func generateImageThumbnail(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSUserCancelledError { return true }
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return true }
        return false
    }

    private nonisolated static func generateVideoThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        if Task.isCancelled { return nil }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTime(seconds: 1.0, preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: time)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        } catch {
            if Task.isCancelled || isCancellationError(error) { return nil }
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            } catch {
                if Task.isCancelled || isCancellationError(error) { return nil }
                return await Self.generateQuickLookThumbnail(url: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    private struct SendableQLRequest: @unchecked Sendable {
        let value: QLThumbnailGenerator.Request
    }

    private nonisolated static func generateQuickLookThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        if Task.isCancelled { return nil }
        // `maxPixelSize` is already in pixels, so use `scale: 1.0` (2.0 rendered 4x pixel area & 4x RAM/SSD).
        let reqBox = SendableQLRequest(value: QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 1.0,
            representationTypes: .thumbnail
        ))
        let result: SendableImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                QLThumbnailGenerator.shared.generateBestRepresentation(for: reqBox.value) { rep, _ in
                    if let img = rep?.nsImage {
                        continuation.resume(returning: SendableImage(nsImage: img))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(reqBox.value)
        }
        return result?.nsImage
    }

    private nonisolated static func decodedImage(at url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Downsamples an already-decoded image in memory without upscaling (preserves Display P3 / alpha).
    nonisolated static func downsample(_ image: NSImage, maxPixelSize: Int) -> NSImage? {
        guard maxPixelSize > 0,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let maxDim = max(cg.width, cg.height)
        guard maxDim > 0 else { return nil }
        if maxDim <= maxPixelSize { return image }
        let scale = Double(maxPixelSize) / Double(maxDim)
        let newW = max(1, Int((Double(cg.width) * scale).rounded()))
        let newH = max(1, Int((Double(cg.height) * scale).rounded()))
        let cs: CGColorSpace = {
            if let src = cg.colorSpace, src.model == .rgb { return src }
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        }()
        let isOpaqueSource: Bool = {
            switch cg.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return true
            default: return false
            }
        }()
        let alphaInfo: CGImageAlphaInfo = isOpaqueSource ? .noneSkipLast : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: alphaInfo.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: newW, height: newH))
    }

    /// True decoded RGBA RAM footprint based on backing pixel dimensions (never DPI-scaled points).
    nonisolated static func cost(of image: NSImage) -> Int {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cg.width * cg.height * 4)
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }

    private func extractPalette(from cgImage: CGImage, count: Int) -> [NSColor] {
        Self.extractPaletteColors(from: cgImage, count: count)
    }

    nonisolated static func extractPaletteColors(from cgImage: CGImage, count: Int) -> [NSColor] {
        let sampleW = 24
        let sampleH = 24
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var buckets: [UInt32: (r: Int, g: Int, b: Int, n: Int)] = [:]
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[i + 3])
            if alpha < 32 { continue } // ignore transparent pixels on stickers/PNGs
            // Un-premultiply RGB so semi-transparent pixels don't darken swatches toward black/gray.
            let r = min(255, Int(pixels[i]) * 255 / alpha)
            let g = min(255, Int(pixels[i + 1]) * 255 / alpha)
            let b = min(255, Int(pixels[i + 2]) * 255 / alpha)
            let qr = UInt32(r / 32)
            let qg = UInt32(g / 32)
            let qb = UInt32(b / 32)
            let key = (qr << 10) | (qg << 5) | qb
            if var existing = buckets[key] {
                existing.r += r
                existing.g += g
                existing.b += b
                existing.n += 1
                buckets[key] = existing
            } else {
                buckets[key] = (r, g, b, 1)
            }
        }

        let sorted = buckets.values.sorted { $0.n > $1.n }.prefix(count)
        return sorted.map { b in
            NSColor(
                srgbRed: CGFloat(b.r) / CGFloat(b.n) / 255.0,
                green: CGFloat(b.g) / CGFloat(b.n) / 255.0,
                blue: CGFloat(b.b) / CGFloat(b.n) / 255.0,
                alpha: 1.0
            )
        }
    }
}
