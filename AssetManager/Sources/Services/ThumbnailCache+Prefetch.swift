import AppKit
import Foundation

extension ThumbnailCache {
    /// Cap for eager background micro-thumbnail bitmap decoding so launching a 50k library never
    /// saturates CPU cores or evicts the active folder; everything else decodes on demand in ~0.15ms.
    private nonisolated static let eagerMicroDecodeLimit = 300

    /// Updates the rolling SSD-to-RAM prefetch window without cancelling in-flight decodes.
    /// Visible cards are promoted to high priority; lookahead cards fill the low-priority lane;
    /// stale queued prefetches behind the scroll position are pruned automatically.
    /// Also pre-decodes tiny ~80px micro-thumbnails off the main thread from in-memory blobs so
    /// newly entering cards hit `microMemoryCache` in 0ms without ever running ImageIO on main.
    nonisolated func updateRollingSmallPreheat(visible: [AssetItem], ahead: [AssetItem]) {
        guard !visible.isEmpty || !ahead.isEmpty else { return }
        let tier = Self.smallTier
        let seq = nextPreheatSeq()
        Task.detached(priority: .userInitiated) { [self] in
            var microMissingKeys: [String] = []
            func makeEntries(_ list: [AssetItem]) -> [(key: String, work: @Sendable () -> SendableImage?)] {
                var entries: [(key: String, work: @Sendable () -> SendableImage?)] = []
                entries.reserveCapacity(list.count)
                for item in list {
                    let key = cacheKey(for: item, size: tier)
                    if smallMemoryCache.object(forKey: key) != nil { continue }
                    if microMemoryCache.object(forKey: key) == nil {
                        microMissingKeys.append(key)
                    }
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

            // Warm 560px SSD queue immediately, then decode any missing ~80px micro-blobs off-thread
            // (in-memory ~2 KB blobs, zero disk I/O) so Frame-1 card mounts stay 100% RAM-only.
            if !highEntries.isEmpty || !lowEntries.isEmpty {
                await smallDiskQueue.updatePrefetch(seq: seq, high: highEntries, low: lowEntries)
            }
            if !microMissingKeys.isEmpty {
                let uniqueKeys = Array(microMissingKeys.prefix(160))
                for key in uniqueKeys {
                    if smallMemoryCache.object(forKey: key) != nil || microMemoryCache.object(forKey: key) != nil {
                        continue
                    }
                    if let blob = microBlobs.data(forKey: key),
                       let decoded = MicroThumbnailStore.decodeBlob(blob) {
                        microMemoryCache.setObject(decoded, forKey: key)
                    }
                }
            }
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
}
