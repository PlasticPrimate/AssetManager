import AppKit
import Foundation

extension ThumbnailCache {
    /// Cap for eager background micro-thumbnail bitmap decoding so launching a 50k library never
    /// saturates CPU cores or evicts the active folder; everything else decodes on demand in ~0.15ms.
    private nonisolated static let eagerMicroDecodeLimit = 300

    /// Updates the rolling SSD-to-RAM prefetch window without cancelling in-flight decodes.
    /// - Always issues `madvise(MADV_WILLNEED)` off-main for upcoming `MicroStripStore` pages.
    /// - During rapid scrollbar scrubbing (`isScrubbingFast == true`), flushes stale queued 560px
    ///   prefetches and skips enqueueing new 560px SSD decodes so CPU stays idle until scrolling slows.
    /// - Aborts immediately if a newer `seq` supersedes this tick (zero stale background bursts).
    nonisolated func updateRollingSmallPreheat(
        visible: [AssetItem],
        ahead: [AssetItem],
        isScrubbingFast: Bool = false
    ) {
        guard !visible.isEmpty || !ahead.isEmpty else { return }
        let tier = Self.smallTier
        let seq = nextPreheatSeq()
        Task.detached(priority: .userInitiated) { [self] in
            guard currentPreheatSeq() == seq else { return }

            // Hint macOS VM to page in upcoming strip slots off the main thread (cheap, zero JPEG decode).
            var stripRefsToWarm: [MicroStripStore.StripRef] = []
            var astcRefsToWarm: [ASTCStripStore.StripRef] = []
            stripRefsToWarm.reserveCapacity(visible.count + ahead.count)
            astcRefsToWarm.reserveCapacity(visible.count + ahead.count)
            for item in visible {
                let k = cacheKey(for: item, size: tier)
                let r = microStrip.ref(forKey: k)
                if r.isValid { stripRefsToWarm.append(r) }
                let ar = astcStrip.ref(forKey: k)
                if ar.isValid { astcRefsToWarm.append(ar) }
            }
            for item in ahead {
                let k = cacheKey(for: item, size: tier)
                let r = microStrip.ref(forKey: k)
                if r.isValid { stripRefsToWarm.append(r) }
                let ar = astcStrip.ref(forKey: k)
                if ar.isValid { astcRefsToWarm.append(ar) }
            }
            if !astcRefsToWarm.isEmpty {
                astcStrip.adviseWillNeed(refs: astcRefsToWarm)
            }
            if !stripRefsToWarm.isEmpty {
                microStrip.adviseWillNeed(refs: stripRefsToWarm)
            }

            guard currentPreheatSeq() == seq else { return }
            if isScrubbingFast {
                await smallDiskQueue.clearPrefetch(seq: seq)
                return
            }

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
            guard currentPreheatSeq() == seq else { return }
            if !highEntries.isEmpty || !lowEntries.isEmpty {
                await smallDiskQueue.updatePrefetch(seq: seq, high: highEntries, low: lowEntries)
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

    /// Backfills missing items into the Display P3 memory-mapped `MicroStripStore` strictly from
    /// local caches (100% local SSD, zero NAS reads):
    /// 1. Converts existing `micro_thumbs.sqlite` blobs in priority order (active folder first).
    /// 2. Backfills any remaining entries locally from already-saved 560px SSD previews.
    /// 3. Releases legacy in-RAM compressed blobs once coverage is complete to save ~33+ MB of app RAM.
    nonisolated func warmMicroThumbnails(for items: [AssetItem]) async {
        guard !items.isEmpty else { return }
        await microStrip.ready()
        await astcStrip.ready()
        await microInitialLoadTask.value
        guard !Task.isCancelled else { return }

        // Prioritize populating the v2 ASTC GPU strip strictly from local 560px SSD files first
        // (never 80px legacy blobs, zero NAS traffic) so the native GPU grid is crisp immediately.
        await warmASTCStrip(for: items)
        guard !Task.isCancelled else { return }

        let smallTier = Self.smallTier
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        var missingFromStrip: [String] = []
        missingFromStrip.reserveCapacity(items.count)
        for item in items {
            let key = cacheKey(for: item, size: smallTier)
            if microStrip.contains(key: key) { continue }
            if seen.insert(key).inserted {
                missingFromStrip.append(key)
            }
        }
        if missingFromStrip.isEmpty {
            // Full coverage already mapped in `MicroStripStore`: drop legacy RAM buffers and compact if needed.
            microBlobs.removeAll()
            microMemoryCache.removeAll()
            _ = microStrip.compactIfNeededSync()
            return
        }

        // Phase 1: Convert existing compressed blobs from `micro_thumbs.sqlite` (loaded lazily if needed).
        var blobsByKey: [String: Data] = [:]
        var needSQLiteBlobs = false
        for key in missingFromStrip {
            if let cached = microBlobs.data(forKey: key) {
                blobsByKey[key] = cached
            } else {
                needSQLiteBlobs = true
            }
        }
        if needSQLiteBlobs {
            let diskBlobs = microStore.readAllBlobs()
            for key in missingFromStrip where blobsByKey[key] == nil {
                if let b = diskBlobs[key] {
                    blobsByKey[key] = b
                }
            }
        }

        var blobWork: [(key: String, data: Data)] = []
        var missingFromDB: [String] = []
        blobWork.reserveCapacity(missingFromStrip.count)
        for key in missingFromStrip {
            if let blob = blobsByKey[key] {
                blobWork.append((key, blob))
            } else {
                missingFromDB.append(key)
            }
        }

        if !blobWork.isEmpty {
            let batchInput = blobWork
            await withTaskGroup(of: MicroStripStore.RenderedSlot?.self) { group in
                var next = 0
                let concurrency = min(8, batchInput.count)
                var pending: [MicroStripStore.RenderedSlot] = []
                pending.reserveCapacity(100)

                for _ in 0..<concurrency {
                    let entry = batchInput[next]; next += 1
                    group.addTask {
                        MicroStripStore.renderSlot(key: entry.key, fromCompressedBlob: entry.data)
                    }
                }
                while let rendered = await group.next() {
                    if let slot = rendered {
                        pending.append(slot)
                        if pending.count >= 100 {
                            microStrip.appendBatchSync(pending)
                            pending.removeAll(keepingCapacity: true)
                        }
                    }
                    if Task.isCancelled { group.cancelAll(); break }
                    if next < batchInput.count {
                        let entry = batchInput[next]; next += 1
                        group.addTask {
                            MicroStripStore.renderSlot(key: entry.key, fromCompressedBlob: entry.data)
                        }
                    }
                }
                if !pending.isEmpty {
                    microStrip.appendBatchSync(pending)
                }
            }
        }

        guard !Task.isCancelled else { return }

        // Phase 2: One-time local backfill from already-saved 560px SSD files (zero NAS traffic).
        if !missingFromDB.isEmpty {
            let existingFiles = savedDiskFilenames()
            var localSources: [(key: String, url: URL)] = []
            localSources.reserveCapacity(missingFromDB.count)
            for key in missingFromDB {
                let jpgName = "\(Self.cacheFilePrefix)\(key).jpg"
                if existingFiles.contains(jpgName) {
                    localSources.append((key, diskCacheDir.appendingPathComponent(jpgName)))
                } else {
                    let pngName = "\(Self.cacheFilePrefix)\(key).png"
                    if existingFiles.contains(pngName) {
                        localSources.append((key, diskCacheDir.appendingPathComponent(pngName)))
                    }
                }
            }
            if !localSources.isEmpty {
                let sources = localSources
                await withTaskGroup(of: MicroStripStore.RenderedSlot?.self) { group in
                    var next = 0
                    let concurrency = min(6, sources.count)
                    var pending: [MicroStripStore.RenderedSlot] = []
                    pending.reserveCapacity(100)

                    for _ in 0..<concurrency {
                        let src = sources[next]; next += 1
                        group.addTask {
                            MicroStripStore.renderSlot(key: src.key, fromLocalPreviewURL: src.url)
                        }
                    }
                    while let rendered = await group.next() {
                        if let slot = rendered {
                            pending.append(slot)
                            if pending.count >= 100 {
                                microStrip.appendBatchSync(pending)
                                pending.removeAll(keepingCapacity: true)
                            }
                        }
                        if Task.isCancelled { group.cancelAll(); break }
                        if next < sources.count {
                            let src = sources[next]; next += 1
                            group.addTask {
                                MicroStripStore.renderSlot(key: src.key, fromLocalPreviewURL: src.url)
                            }
                        }
                    }
                    if !pending.isEmpty {
                        microStrip.appendBatchSync(pending)
                    }
                }
            }
        }

        if !Task.isCancelled {
            microBlobs.removeAll()
            microMemoryCache.removeAll()
            _ = microStrip.compactIfNeededSync()
        }
    }

    /// Backfills missing items into the v2 `ASTCStripStore` (`MicroStrip2/`) strictly from local
    /// 560px SSD files (ZERO NAS reads, NEVER downscales/upscales legacy 80px blobs).
    /// Items without a local 560px file stay unpopulated until their 560px preview is generated.
    nonisolated func warmASTCStrip(for items: [AssetItem]) async {
        guard ASTCStripStore.isASTCEncoderAvailable, !items.isEmpty else { return }
        await astcStrip.ready()
        guard !Task.isCancelled else { return }

        let smallTier = Self.smallTier
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        var missingKeys: [String] = []
        missingKeys.reserveCapacity(items.count)
        for item in items {
            let key = cacheKey(for: item, size: smallTier)
            if astcStrip.contains(key: key) { continue }
            if seen.insert(key).inserted {
                missingKeys.append(key)
            }
        }
        guard !missingKeys.isEmpty else {
            _ = astcStrip.compactIfNeededSync()
            return
        }

        let existingFiles = savedDiskFilenames()
        var localSources: [(key: String, url: URL)] = []
        localSources.reserveCapacity(missingKeys.count)
        for key in missingKeys {
            let jpgName = "\(Self.cacheFilePrefix)\(key).jpg"
            if existingFiles.contains(jpgName) {
                localSources.append((key, diskCacheDir.appendingPathComponent(jpgName)))
            } else {
                let pngName = "\(Self.cacheFilePrefix)\(key).png"
                if existingFiles.contains(pngName) {
                    localSources.append((key, diskCacheDir.appendingPathComponent(pngName)))
                }
            }
        }
        guard !localSources.isEmpty else { return }

        let sources = localSources
        await withTaskGroup(of: ASTCStripStore.EncodedSlot?.self) { group in
            var next = 0
            let concurrency = min(6, sources.count)
            var pending: [ASTCStripStore.EncodedSlot] = []
            pending.reserveCapacity(80)

            for _ in 0..<concurrency {
                let src = sources[next]; next += 1
                group.addTask {
                    ASTCStripStore.encodeSlot(key: src.key, fromLocal560URL: src.url)
                }
            }
            while let encoded = await group.next() {
                if let slot = encoded {
                    pending.append(slot)
                    if pending.count >= 80 {
                        astcStrip.appendBatchSync(pending)
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                if Task.isCancelled { group.cancelAll(); break }
                if next < sources.count {
                    let src = sources[next]; next += 1
                    group.addTask {
                        ASTCStripStore.encodeSlot(key: src.key, fromLocal560URL: src.url)
                    }
                }
            }
            if !pending.isEmpty {
                astcStrip.appendBatchSync(pending)
            }
        }

        if !Task.isCancelled {
            _ = astcStrip.compactIfNeededSync()
        }
    }
}
