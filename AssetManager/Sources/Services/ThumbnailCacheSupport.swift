import AppKit
import Foundation

struct SendableImage: @unchecked Sendable {
    let nsImage: NSImage
}

/// Thread-safe `NSCache` wrapper for Swift 6 strict concurrency (`NSCache` is thread-safe per Foundation docs).
final class SendableImageCache: @unchecked Sendable {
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
final class SendablePaletteCache: @unchecked Sendable {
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
final class CacheKeyMemo: @unchecked Sendable {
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
actor DiskDecodeQueue {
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
