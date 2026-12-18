import AppKit
import Foundation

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

    /// RAM-aware memory cache budgets scaled to physical RAM (agreed by Gemini, Opus & Astra):
    /// Now that `MicroStripStore` guarantees zero-decode, zero-gray-box previews from clean
    /// file-backed VM, `smallMemoryCache` stays lean (`160–320 MB`) and legacy `microMemoryCache`
    /// drops to a tiny 512-item migration buffer — cutting dirty app RAM by ~150–250 MB.
    struct MemoryBudgets: Equatable, Sendable {
        let smallCostBytes: Int
        let smallCountLimit: Int
        let largeCostBytes: Int
        let largeCountLimit: Int
        let microCountLimit: Int
        let keyMemoLimit: Int

        static func forPhysicalMemory(_ physicalBytes: UInt64) -> MemoryBudgets {
            let mb = 1024 * 1024
            let gb = Double(physicalBytes) / Double(1024 * 1024 * 1024)
            let smallMB = Int(min(320, max(160, (gb * 20.0).rounded())))
            let largeMB = Int(min(256, max(128, (gb * 15.0).rounded())))
            return MemoryBudgets(
                smallCostBytes: smallMB * mb,
                smallCountLimit: 1_200,
                largeCostBytes: largeMB * mb,
                largeCountLimit: 40,
                microCountLimit: 512,
                keyMemoLimit: 60_000
            )
        }
    }

    nonisolated static let activeBudgets = MemoryBudgets.forPhysicalMemory(ProcessInfo.processInfo.physicalMemory)

    nonisolated let microStrip: MicroStripStore
    nonisolated let microMemoryCache = MicroImageMap(
        maxCount: activeBudgets.microCountLimit,
        handleMemoryPressure: false
    )
    nonisolated let microBlobs = MicroBlobIndex()
    nonisolated let smallMemoryCache = SendableImageCache(
        countLimit: activeBudgets.smallCountLimit,
        totalCostLimit: activeBudgets.smallCostBytes
    )
    private nonisolated let largeMemoryCache = SendableImageCache(
        countLimit: activeBudgets.largeCountLimit,
        totalCostLimit: activeBudgets.largeCostBytes
    )
    private nonisolated let fullImageCache = SendableImageCache(countLimit: 7, totalCostLimit: 180 * 1024 * 1024)
    /// Separate SSD decode lanes so slow 1,600px upgrades never block fast 560px grid cards.
    nonisolated let smallDiskQueue = DiskDecodeQueue(maxConcurrent: 10)
    private nonisolated let largeDiskQueue = DiskDecodeQueue(maxConcurrent: 4)
    nonisolated let diskCacheDir: URL
    nonisolated let astcStrip: ASTCStripStore
    nonisolated let microStore: MicroThumbnailStore
    nonisolated let microInitialLoadTask: Task<Void, Never>
    nonisolated let paletteCache = SendablePaletteCache(countLimit: 500)
    nonisolated let cacheKeyMemo = CacheKeyMemo(maxCount: activeBudgets.keyMemoLimit)
    private nonisolated let memoryPressureSource: DispatchSourceMemoryPressure
    /// Monotonic counter so out-of-order scroll preheat Tasks never let an older tick prune the active screen.
    nonisolated let preheatSeqLock = NSLock()
    private nonisolated(unsafe) var preheatSeq: UInt64 = 0
    nonisolated(unsafe) var largePrewarmTask: Task<Void, Never>?
    /// Negative cache for 0-byte, corrupt, or unsupported files (keyed by path + size + mtime) so scrolling
    /// never re-hammers the NAS repeatedly for permanently unreadable files.
    private nonisolated let failedKeysLock = NSLock()
    private nonisolated(unsafe) var failedKeys: Set<String> = []
    /// Tracks 1,600px viewer preview keys whose `mtime` was already refreshed this session so repeat
    /// views avoid redundant APFS metadata writes.
    private nonisolated let touchedViewerKeysLock = NSLock()
    private nonisolated(unsafe) var touchedViewerKeys: Set<String> = []

    nonisolated func nextPreheatSeq() -> UInt64 {
        preheatSeqLock.lock(); defer { preheatSeqLock.unlock() }
        preheatSeq &+= 1
        return preheatSeq
    }

    nonisolated func currentPreheatSeq() -> UInt64 {
        preheatSeqLock.lock(); defer { preheatSeqLock.unlock() }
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

    nonisolated func markViewerKeyTouchedIfNeeded(_ key: String) -> Bool {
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
            MetalASTCDecoder.shared.trimPool(aggressive: true)
        } else if event.contains(.warning) {
            largeMemoryCache.removeAll()
            smallMemoryCache.removeAll()
            microMemoryCache.trim(to: 0.5)
            MetalASTCDecoder.shared.trimPool(aggressive: false)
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
        microStrip = MicroStripStore(cacheDirectory: appCacheDir)
        astcStrip = ASTCStripStore(cacheDirectory: appCacheDir)
        microStore = MicroThumbnailStore(cacheDirectory: appCacheDir)

        // Wait for both lightweight strip SQLite indices (~5ms, 0 MB dirty pixel RAM).
        // Only eagerly load legacy compressed blobs if v1 strip hasn't been populated yet.
        let strip = microStrip
        let astc = astcStrip
        let store = microStore
        let blobIndex = microBlobs
        microInitialLoadTask = Task.detached(priority: .userInitiated) {
            await strip.ready()
            await astc.ready()
            if strip.liveCount == 0 {
                blobIndex.merge(store.readAllBlobs())
            }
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

    /// Instant ~2–5 µs Display P3 `CGImage` lookup for the tiny micro-thumbnail (zero JPEG decode!).
    /// Checks `MicroStripStore` (clean file-backed VM) first; falls back to legacy migration cache only
    /// if the strip hasn't backfilled this key yet.
    nonisolated func cachedMicroCGImage(for item: AssetItem, decodeOnMiss: Bool = false) -> CGImage? {
        cachedMicroCGImage(forSmallKey: cacheKey(for: item, size: Self.smallTier), decodeOnMiss: decodeOnMiss)
    }

    private nonisolated func cachedMicroCGImage(forSmallKey key: String, decodeOnMiss: Bool = false) -> CGImage? {
        if let cg = microStrip.cgImage(forKey: key) {
            return cg
        }
        if let mem = microMemoryCache.object(forKey: key),
           let cg = mem.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
        guard decodeOnMiss else { return nil }
        if let blob = microBlobs.data(forKey: key), let decoded = MicroThumbnailStore.decodeBlob(blob) {
            microMemoryCache.setObject(decoded, forKey: key)
            return decoded.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return nil
    }

    /// Instant RAM/mapped-strip lookup for the tiny micro-thumbnail.
    /// Hits `MicroStripStore` in ~5 µs with zero JPEG decoding, eliminating gray scroll boxes.
    nonisolated func cachedMicroThumbnail(for item: AssetItem, decodeOnMiss: Bool = true) -> NSImage? {
        cachedMicroThumbnail(forSmallKey: cacheKey(for: item, size: Self.smallTier), decodeOnMiss: decodeOnMiss)
    }

    private nonisolated func cachedMicroThumbnail(forSmallKey key: String, decodeOnMiss: Bool = true) -> NSImage? {
        if let stripImg = microStrip.nsImage(forKey: key) {
            return stripImg
        }
        if let mem = microMemoryCache.object(forKey: key) {
            return mem
        }
        guard decodeOnMiss else { return nil }
        if let blob = microBlobs.data(forKey: key), let decoded = MicroThumbnailStore.decodeBlob(blob) {
            microMemoryCache.setObject(decoded, forKey: key)
            return decoded
        }
        return nil
    }

    /// Decodes an in-memory ~2 KB micro-thumbnail blob strictly off the main thread (zero disk I/O)
    /// and caches the decoded bitmap in `microMemoryCache` (migration fallback before strip backfill finishes).
    nonisolated func decodeMicroOffMain(for item: AssetItem) async -> NSImage? {
        let key = cacheKey(for: item, size: Self.smallTier)
        if let stripImg = microStrip.nsImage(forKey: key) {
            return stripImg
        }
        if let mem = microMemoryCache.object(forKey: key) {
            return mem
        }
        guard let blob = microBlobs.data(forKey: key) else { return nil }
        let decoded: SendableImage? = await Task.detached(priority: .userInitiated) {
            guard let img = MicroThumbnailStore.decodeBlob(blob) else { return nil }
            return SendableImage(nsImage: img)
        }.value
        guard let img = decoded?.nsImage else { return nil }
        microMemoryCache.setObject(img, forKey: key)
        return img
    }

    /// Builds a flat per-`listVersion` array of `StripRef`s off the main thread for hash-free O(1) lookups.
    nonisolated func resolveStripRefs(for items: [AssetItem]) -> [MicroStripStore.StripRef] {
        let keys = items.map { cacheKey(for: $0, size: Self.smallTier) }
        return microStrip.resolveRefs(forKeys: keys)
    }

    /// Returns the retained mapped ASTC v2 slot for `item` (360² opaque / 180² alpha), or `nil` if uncached.
    nonisolated func mappedASTCSlot(for item: AssetItem) -> ASTCStripStore.MappedSlot? {
        astcStrip.mappedSlot(forKey: cacheKey(for: item, size: Self.smallTier))
    }

    /// Renderer-agnostic `CGImage` lookup returning the sharpest ready image (1,600 -> 560 -> mapped micro strip)
    /// with zero JPEG decoding on the main thread — ready for both SwiftUI and Step 2 `CALayer.contents`.
    nonisolated func cachedBestGridCGImage(
        for item: AssetItem,
        upTo tier: Int,
        decodeMicroOnMiss: Bool = false
    ) -> (cgImage: CGImage, tier: Int)? {
        var smallKey: String?
        for size in Self.gridTiers.reversed() where size <= tier {
            let key = cacheKey(for: item, size: size)
            if size == Self.smallTier { smallKey = key }
            if let mem = memoryCache(for: size).object(forKey: key),
               let cg = mem.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return (cg, size)
            }
        }
        let resolvedSmallKey = smallKey ?? cacheKey(for: item, size: Self.smallTier)
        if let micro = cachedMicroCGImage(forSmallKey: resolvedSmallKey, decodeOnMiss: decodeMicroOnMiss) {
            return (micro, Self.microTier)
        }
        return nil
    }

    /// Instant RAM / mapped-strip lookup returning the sharpest image currently ready (1,600 -> 560 -> micro strip)
    /// along with its tier so grid cards know whether to keep upgrading to 560/1,600.
    /// Set `decodeMicroOnMiss: false` from `AssetTileView.init` so scrolling never runs ImageIO on main.
    nonisolated func cachedBestGridThumbnail(
        for item: AssetItem,
        upTo tier: Int,
        decodeMicroOnMiss: Bool = true
    ) -> (image: NSImage, tier: Int)? {
        var smallKey: String?
        for size in Self.gridTiers.reversed() where size <= tier {
            let key = cacheKey(for: item, size: size)
            if size == Self.smallTier { smallKey = key }
            if let mem = memoryCache(for: size).object(forKey: key) {
                return (mem, size)
            }
        }
        let resolvedSmallKey = smallKey ?? cacheKey(for: item, size: Self.smallTier)
        if let micro = cachedMicroThumbnail(forSmallKey: resolvedSmallKey, decodeOnMiss: decodeMicroOnMiss) {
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
            let decoded: NSImage?
            if item.isSVG {
                decoded = await SVGRenderer.renderThumbnail(url: item.url, maxPixelSize: CGFloat(maxPixelSize))
            } else {
                decoded = Self.generateImageThumbnail(url: item.url, maxPixelSize: CGFloat(maxPixelSize))
                    ?? Self.decodedImage(at: item.url)
            }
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
}
