import AppKit
import Dispatch
import PDFKit
import os

/// Thread-safe, byte-budgeted multi-worker background PDF page renderer and artwork cache for one active document.
///
/// Architectural guarantees:
/// 1. **Apple-safe thread isolation & parallel scaling:** Each background worker slot creates and owns
///    its OWN independent `PDFDocument` instance on its own serial lane — never sharing a `PDFDocument`
///    or `PDFPage` across threads or with `PDFView`. When immutable file bytes are in RAM (`<= 128 MiB`),
///    up to 3 independent workers share the same `Data` backing buffer (<1 MiB overhead per worker),
///    preloading full documents ~3.5–4x faster than a single worker. Streaming URL documents (>128 MiB)
///    stay strictly on 1 serial worker so SMB/disk I/O is never thrashed.
/// 2. **Strict byte budgets (not page counts):**
///    - Full reading pages: up to 192 MiB (Display P3 decoded `CGImage`s sized to the reader's Fit-Page
///      Retina resolution, prioritized around `focusPageIndex` and the active scroll direction).
///    - Lightweight previews & sidebar thumbnails: up to 32 MiB (~420px long edge so typical 50–80 page
///      reports keep EVERY page warm for instant sidebar & scroll-jump previews).
///    - Edge strips: standalone 1px Display P3 `PDFPageEdgeStrips` (~10 KB/page) retaining zero bytes of
///      the full-page bitmap, used to clamp PDFKit's white tile padding in both fast-blit and vector paths.
/// 3. **Zero main-thread downscaling:** Compact 300px sidebar thumbnails are downscaled off-main on the
///    worker threads before delivery to `@MainActor`.
/// 4. **Safe resolution & annotation gating:** `lookupForDraw` only returns a cached bitmap when BOTH
///    cached pixel dimensions meet or exceed the requested draw transform AND the page has no interactive
///    widget/form annotations. Zooming in close automatically falls back to crisp live vector drawing.
final class PDFPageCache: @unchecked Sendable {
    nonisolated static let maxActiveFileBytes: Int = 128 * 1024 * 1024
    nonisolated static let defaultMaxFullBytes: Int = 192 * 1024 * 1024
    nonisolated static let defaultMaxPreviewBytes: Int = 32 * 1024 * 1024
    nonisolated static let defaultPreviewLongEdgePx: Int = 420
    nonisolated static let minFullLongEdgePx: Int = 1200
    nonisolated static let maxFullLongEdgePx: Int = 2048

    struct DrawLookup: Sendable {
        let image: CGImage?
        let strips: PDFPageEdgeStrips?
    }

    private struct FullEntry {
        let image: CGImage
        let strips: PDFPageEdgeStrips?
        let rotation: Int
        let byteCost: Int
        let hasInteractiveAnnotations: Bool
    }

    private struct PreviewEntry {
        let image: CGImage
        let strips: PDFPageEdgeStrips?
        let rotation: Int
        let byteCost: Int
    }

    private struct State {
        var cancelled: Bool = false
        var sourceData: Data?
        var dataGeneration: Int = 0
        var focusPage: Int = 0
        var scrollDirection: Int = 1 // +1 forward, -1 backward
        var targetFullLongEdgePx: Int = 1600
        var activeWorkers: Int = 0
        var fullBudgetSaturatedForFocus: Int? = nil
        var previewBudgetSaturatedForFocus: Int? = nil
        var totalFullRenders: Int = 0
        var totalPreviewRenders: Int = 0

        var inFlightFull: Set<Int> = []
        var inFlightPreview: Set<Int> = []
        var priorityPreviews: [Int] = []

        var fullPages: [Int: FullEntry] = [:]
        var fullBytes: Int = 0
        var previewPages: [Int: PreviewEntry] = [:]
        var previewBytes: Int = 0
        var edgeStrips: [Int: PDFPageEdgeStrips] = [:]
        var rotationOverrides: [Int: Int] = [:]
        var failedPages: Set<Int> = []
    }

    /// Dedicated per-slot worker context; each slot owns its own private `PDFDocument` strictly on its own serial queue.
    private final class WorkerSlot: @unchecked Sendable {
        let queue: DispatchQueue
        var document: PDFDocument?
        var documentGeneration: Int = -1
        var isRunning: Bool = false

        init(index: Int) {
            self.queue = DispatchQueue(
                label: "com.atelier.AssetManager.pdf-page-cache.worker-\(index).\(UUID().uuidString)",
                qos: .userInitiated
            )
        }
    }

    let url: URL
    let pageCount: Int
    let maxFullBytes: Int
    let maxPreviewBytes: Int
    let maxParallelWorkers: Int

    var sourceData: Data? { lock.withLock { $0.sourceData } }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let workerSlots: [WorkerSlot]
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    /// Invoked on the main thread when a page becomes ready: `(pageIndex, compactSidebarImage, isFull)`.
    private let onPageReadyLock = OSAllocatedUnfairLock<(@MainActor @Sendable (Int, CGImage, Bool) -> Void)?>(initialState: nil)

    init(
        url: URL,
        sourceData: Data?,
        pageCount: Int,
        initialFullLongEdgePx: Int = 1600,
        maxFullBytes: Int = PDFPageCache.defaultMaxFullBytes,
        maxPreviewBytes: Int = PDFPageCache.defaultMaxPreviewBytes,
        maxParallelWorkers: Int? = nil,
        onPageReady: (@MainActor @Sendable (Int, CGImage, Bool) -> Void)? = nil
    ) {
        self.url = url
        self.pageCount = max(0, pageCount)
        self.maxFullBytes = max(4 * 1024 * 1024, maxFullBytes)
        self.maxPreviewBytes = max(2 * 1024 * 1024, maxPreviewBytes)
        let defaultWorkers = min(3, max(1, ProcessInfo.processInfo.activeProcessorCount / 3))
        let slotCount = max(1, min(4, maxParallelWorkers ?? defaultWorkers))
        self.maxParallelWorkers = slotCount
        self.workerSlots = (0..<slotCount).map { WorkerSlot(index: $0) }

        let clampedTarget = max(Self.minFullLongEdgePx, min(Self.maxFullLongEdgePx, initialFullLongEdgePx))
        self.lock.withLock { state in
            state.sourceData = sourceData
            state.dataGeneration = sourceData != nil ? 1 : 0
            state.targetFullLongEdgePx = clampedTarget
        }
        self.onPageReadyLock.withLock { $0 = onPageReady }
        setupMemoryPressureHandler()
    }

    deinit {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
    }

    // MARK: Public Control

    func start() {
        guard pageCount > 0 else { return }
        scheduleWorkersIfNeeded()
    }

    /// Upgrades a URL-backed cache (e.g. adopted from a speculative grid preload) once the immutable
    /// PDF bytes finish loading into RAM, enabling multi-worker parallel rendering with zero disk I/O.
    func upgradeSourceData(_ data: Data) {
        let shouldWake: Bool = lock.withLock { state in
            guard !state.cancelled, state.sourceData == nil else { return false }
            state.sourceData = data
            state.dataGeneration &+= 1
            return true
        }
        if shouldWake {
            scheduleWorkersIfNeeded()
        }
    }

    func cancel() {
        lock.withLock { state in
            state.cancelled = true
            state.sourceData = nil
            state.inFlightFull.removeAll(keepingCapacity: false)
            state.inFlightPreview.removeAll(keepingCapacity: false)
            state.priorityPreviews.removeAll(keepingCapacity: false)
            state.fullPages.removeAll(keepingCapacity: false)
            state.fullBytes = 0
            state.previewPages.removeAll(keepingCapacity: false)
            state.previewBytes = 0
            state.edgeStrips.removeAll(keepingCapacity: false)
        }
        onPageReadyLock.withLock { $0 = nil }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        for slot in workerSlots {
            slot.queue.async {
                slot.document = nil
            }
        }
    }

    func setOnPageReady(_ handler: (@MainActor @Sendable (Int, CGImage, Bool) -> Void)?) {
        onPageReadyLock.withLock { $0 = handler }
    }

    func updateFocus(pageIndex: Int, scrollDirection: Int? = nil, targetFullLongEdgePx: Int? = nil) {
        guard pageCount > 0 else { return }
        let clampedPage = max(0, min(pageCount - 1, pageIndex))
        let shouldSchedule: Bool = lock.withLock { state in
            guard !state.cancelled else { return false }
            let oldFocus = state.focusPage
            let oldDir = state.scrollDirection
            let oldTarget = state.targetFullLongEdgePx
            state.focusPage = clampedPage
            if let dir = scrollDirection, dir != 0 {
                state.scrollDirection = dir > 0 ? 1 : -1
            } else if clampedPage != oldFocus {
                state.scrollDirection = clampedPage > oldFocus ? 1 : -1
            }
            if let targetPx = targetFullLongEdgePx {
                let clamped = max(Self.minFullLongEdgePx, min(Self.maxFullLongEdgePx, targetPx))
                if abs(clamped - state.targetFullLongEdgePx) >= 160 {
                    state.targetFullLongEdgePx = clamped
                }
            }
            if state.focusPage != oldFocus || state.scrollDirection != oldDir || state.targetFullLongEdgePx != oldTarget {
                state.fullBudgetSaturatedForFocus = nil
                state.previewBudgetSaturatedForFocus = nil
                return true
            }
            return state.activeWorkers == 0
        }
        if shouldSchedule {
            scheduleWorkersIfNeeded()
        }
    }

    /// Prioritizes rendering a sidebar thumbnail on the existing isolated worker pool (avoiding
    /// spawning duplicate `PDFDocument` instances when scrolling quickly through the sidebar).
    func requestPriorityPreview(pageIndex: Int) {
        guard pageIndex >= 0 && pageIndex < pageCount else { return }
        let shouldWake: Bool = lock.withLock { state in
            guard !state.cancelled, !state.failedPages.contains(pageIndex) else { return false }
            if state.previewPages[pageIndex] != nil || state.fullPages[pageIndex] != nil { return false }
            if state.inFlightPreview.contains(pageIndex) || state.inFlightFull.contains(pageIndex) { return false }
            if !state.priorityPreviews.contains(pageIndex) {
                state.priorityPreviews.append(pageIndex)
                if state.priorityPreviews.count > 24 {
                    state.priorityPreviews.removeFirst()
                }
            }
            return true
        }
        if shouldWake {
            scheduleWorkersIfNeeded()
        }
    }

    /// Invalidates cached artwork for `pageIndex` after an in-memory rotation and schedules a fresh render.
    func invalidatePage(_ pageIndex: Int, newRotation: Int) {
        let normRot = ((newRotation % 360) + 360) % 360
        lock.withLock { state in
            state.rotationOverrides[pageIndex] = normRot
            if let old = state.fullPages.removeValue(forKey: pageIndex) {
                state.fullBytes = max(0, state.fullBytes - old.byteCost)
            }
            if let old = state.previewPages.removeValue(forKey: pageIndex) {
                state.previewBytes = max(0, state.previewBytes - old.byteCost)
            }
            state.edgeStrips.removeValue(forKey: pageIndex)
            state.failedPages.remove(pageIndex)
            state.fullBudgetSaturatedForFocus = nil
            state.previewBudgetSaturatedForFocus = nil
        }
        scheduleWorkersIfNeeded()
    }

    /// Seeds a pre-rendered sidebar preview from `PDFPreloadCache` so Frame 0 already has it.
    func seedPreview(pageIndex: Int, image: CGImage, rotation: Int) {
        let normRot = ((rotation % 360) + 360) % 360
        let cost = image.bytesPerRow * image.height
        lock.withLock { state in
            guard !state.cancelled, state.previewPages[pageIndex] == nil else { return }
            let expectedRot = state.rotationOverrides[pageIndex]
            if let expectedRot, expectedRot != normRot { return }
            state.previewPages[pageIndex] = PreviewEntry(
                image: image,
                strips: nil,
                rotation: normRot,
                byteCost: cost
            )
            state.previewBytes += cost
            evictPreviewsLocked(&state)
        }
    }

    // MARK: Fast Lock-Protected Reads (Safe from PDFTilePool Background Threads & MainActor)

    /// Fast O(1) lookup used inside `AssetPDFView.draw(_:to:)` on PDFKit's tile threads.
    /// Returns a cached bitmap ONLY when it has sufficient native pixels in BOTH dimensions and
    /// contains no interactive annotations; always returns matching 1px edge strips when available.
    func lookupForDraw(
        pageIndex: Int,
        rotation: Int,
        requiredPixelWidth: CGFloat,
        requiredPixelHeight: CGFloat
    ) -> DrawLookup {
        let normRot = ((rotation % 360) + 360) % 360
        return lock.withLock { state in
            guard !state.cancelled else { return DrawLookup(image: nil, strips: nil) }
            let strips: PDFPageEdgeStrips? = {
                if let full = state.fullPages[pageIndex], full.rotation == normRot, let s = full.strips {
                    return s
                }
                if let s = state.edgeStrips[pageIndex], s.rotation == normRot {
                    return s
                }
                if let prev = state.previewPages[pageIndex], prev.rotation == normRot, let s = prev.strips {
                    return s
                }
                return nil
            }()

            if let full = state.fullPages[pageIndex],
               full.rotation == normRot,
               !full.hasInteractiveAnnotations,
               CGFloat(full.image.width) >= requiredPixelWidth * 0.96,
               CGFloat(full.image.height) >= requiredPixelHeight * 0.96 {
                return DrawLookup(image: full.image, strips: strips)
            }
            return DrawLookup(image: nil, strips: strips)
        }
    }

    /// Best immediately available RAM image for a page (Tier-1 full if present, else Tier-2 preview).
    /// Used for 0ms zoom-curtain / sidebar-curtain capture and instant scroll-jump previews.
    func bestPreviewImage(pageIndex: Int, rotation: Int) -> (image: CGImage, isFull: Bool)? {
        let normRot = ((rotation % 360) + 360) % 360
        return lock.withLock { state in
            guard !state.cancelled else { return nil }
            if let full = state.fullPages[pageIndex], full.rotation == normRot {
                return (full.image, true)
            }
            if let prev = state.previewPages[pageIndex], prev.rotation == normRot {
                return (prev.image, false)
            }
            return nil
        }
    }

    /// Lightweight preview image (or full image if preview was evicted) suitable for sidebar thumbnails.
    func sidebarImage(pageIndex: Int, rotation: Int) -> NSImage? {
        guard let hit = bestPreviewImage(pageIndex: pageIndex, rotation: rotation) else { return nil }
        return NSImage(cgImage: hit.image, size: NSSize(width: hit.image.width, height: hit.image.height))
    }

    /// Inspection stats for automated tests & diagnostics.
    var stats: (fullCount: Int, previewCount: Int, stripCount: Int, fullBytes: Int, previewBytes: Int) {
        lock.withLock { state in
            (state.fullPages.count, state.previewPages.count, state.edgeStrips.count, state.fullBytes, state.previewBytes)
        }
    }

    /// Worker status & render counts for verifying finite termination and multi-worker scaling.
    var workerStatsForTesting: (isRunning: Bool, fullRenders: Int, previewRenders: Int, activePoolLimit: Int) {
        lock.withLock { state in
            let limit = state.sourceData != nil ? maxParallelWorkers : 1
            return (state.activeWorkers > 0, state.totalFullRenders, state.totalPreviewRenders, limit)
        }
    }

    /// Trims distant cached artwork under system memory pressure while preserving the active spread.
    func trimForMemoryPressure(aggressive: Bool) {
        lock.withLock { state in
            guard !state.cancelled else { return }
            let focus = state.focusPage
            let fullCap = aggressive ? (maxFullBytes / 4) : (maxFullBytes / 2)
            let prevCap = aggressive ? (maxPreviewBytes / 2) : maxPreviewBytes

            while state.fullBytes > fullCap {
                guard let victim = farthestKey(in: state.fullPages.keys, from: focus, direction: state.scrollDirection),
                      abs(victim - focus) > 1 else { break }
                if let removed = state.fullPages.removeValue(forKey: victim) {
                    state.fullBytes = max(0, state.fullBytes - removed.byteCost)
                }
            }
            while state.previewBytes > prevCap {
                guard let victim = farthestKey(in: state.previewPages.keys, from: focus, direction: state.scrollDirection),
                      abs(victim - focus) > 2 else { break }
                if let removed = state.previewPages.removeValue(forKey: victim) {
                    state.previewBytes = max(0, state.previewBytes - removed.byteCost)
                }
            }
        }
    }

    // MARK: Isolated Multi-Worker Pool

    private func setupMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: workerSlots[0].queue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            self.trimForMemoryPressure(aggressive: source.data.contains(.critical))
        }
        source.resume()
        memoryPressureSource = source
    }

    private func scheduleWorkersIfNeeded() {
        let slotsToStart: [WorkerSlot] = lock.withLock { state in
            guard !state.cancelled else { return [] }
            // Parallelize up to `maxParallelWorkers` ONLY when source bytes are already in RAM
            // (zero disk/NAS contention); keep streaming URL documents strictly on 1 serial worker.
            let targetCount = state.sourceData != nil ? min(maxParallelWorkers, max(1, pageCount)) : 1
            var launched: [WorkerSlot] = []
            for idx in 0..<targetCount {
                let slot = workerSlots[idx]
                if !slot.isRunning {
                    slot.isRunning = true
                    state.activeWorkers += 1
                    launched.append(slot)
                }
            }
            return launched
        }

        for slot in slotsToStart {
            slot.queue.async { [weak self] in
                self?.runWorkerLoop(for: slot)
            }
        }
    }

    private enum WorkItem {
        case full(pageIndex: Int, longEdgePx: Int, expectedRotation: Int?)
        case preview(pageIndex: Int, expectedRotation: Int?, isPriority: Bool)
    }

    private func ensureWorkerDocument(for slot: WorkerSlot) -> PDFDocument? {
        let (data, gen, cancelled) = lock.withLock { ($0.sourceData, $0.dataGeneration, $0.cancelled) }
        guard !cancelled else { return nil }
        if let existing = slot.document, slot.documentGeneration == gen {
            return existing
        }
        let doc: PDFDocument? = if let data {
            PDFDocument(data: data)
        } else {
            PDFDocument(url: url)
        }
        slot.document = doc
        slot.documentGeneration = gen
        return doc
    }

    private func runWorkerLoop(for slot: WorkerSlot) {
        while true {
            guard let item = claimNextWorkItem(for: slot) else {
                return
            }
            guard let doc = ensureWorkerDocument(for: slot) else {
                releaseInFlight(for: item)
                lock.withLock { state in
                    slot.isRunning = false
                    state.activeWorkers = max(0, state.activeWorkers - 1)
                }
                return
            }

            autoreleasepool {
                switch item {
                case .full(let idx, let longEdgePx, let overrideRot):
                    defer { releaseInFlight(for: item) }
                    renderFullPage(idx, in: doc, longEdgePx: longEdgePx, rotationOverride: overrideRot)
                case .preview(let idx, let overrideRot, let isPriority):
                    defer { releaseInFlight(for: item) }
                    renderPreviewPage(idx, in: doc, rotationOverride: overrideRot, isPriority: isPriority)
                }
            }
        }
    }

    private func releaseInFlight(for item: WorkItem) {
        lock.withLock { state in
            switch item {
            case .full(let idx, _, _):
                _ = state.inFlightFull.remove(idx)
            case .preview(let idx, _, _):
                _ = state.inFlightPreview.remove(idx)
            }
        }
    }

    /// Atomically claims the next highest-priority page (marking it in-flight before releasing the lock
    /// so parallel workers never duplicate work) or marks `slot` idle if no work remains.
    private func claimNextWorkItem(for slot: WorkerSlot) -> WorkItem? {
        lock.withLock { state -> WorkItem? in
            func finishIdle() -> WorkItem? {
                slot.isRunning = false
                state.activeWorkers = max(0, state.activeWorkers - 1)
                return nil
            }

            guard !state.cancelled, pageCount > 0 else { return finishIdle() }
            let focus = max(0, min(pageCount - 1, state.focusPage))
            let dir = state.scrollDirection >= 0 ? 1 : -1
            let targetPx = state.targetFullLongEdgePx

            func needsFull(_ idx: Int) -> Bool {
                guard idx >= 0 && idx < pageCount,
                      !state.failedPages.contains(idx),
                      !state.inFlightFull.contains(idx) else { return false }
                guard let existing = state.fullPages[idx] else { return true }
                if let rot = state.rotationOverrides[idx], existing.rotation != rot { return true }
                let existingMax = max(existing.image.width, existing.image.height)
                return existingMax + 140 < targetPx
            }

            func needsPreview(_ idx: Int) -> Bool {
                guard idx >= 0 && idx < pageCount,
                      !state.failedPages.contains(idx),
                      !state.inFlightPreview.contains(idx),
                      !state.inFlightFull.contains(idx) else { return false }
                if let existing = state.previewPages[idx] {
                    if let rot = state.rotationOverrides[idx], existing.rotation != rot { return true }
                    return false
                }
                if let full = state.fullPages[idx] {
                    if let rot = state.rotationOverrides[idx], full.rotation != rot { return true }
                    return false
                }
                return true
            }

            let avgFullBytes = state.fullPages.isEmpty
                ? (6 * 1024 * 1024)
                : max(512 * 1024, state.fullBytes / state.fullPages.count)
            let avgPreviewBytes = state.previewPages.isEmpty
                ? (450 * 1024)
                : max(64 * 1024, state.previewBytes / state.previewPages.count)
            let projectedFullBytes = state.fullBytes + state.inFlightFull.count * avgFullBytes
            let projectedPreviewBytes = state.previewBytes + state.inFlightPreview.count * avgPreviewBytes
            let fullCapacity = max(1, maxFullBytes / avgFullBytes)

            // 1. Immediate visible neighborhood (capped strictly to `fullCapacity` so Step 1 can never evict itself).
            let immediateOffsets = [0, dir, -dir, 2 * dir].prefix(fullCapacity)
            for off in immediateOffsets {
                let idx = focus + off
                if needsFull(idx) {
                    state.inFlightFull.insert(idx)
                    return .full(pageIndex: idx, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[idx])
                }
            }

            // 1b. Explicit sidebar scroll requests (rendered immediately on this shared pool, zero extra PDFDocuments).
            while let priorityIdx = state.priorityPreviews.first {
                state.priorityPreviews.removeFirst()
                if needsPreview(priorityIdx) {
                    state.inFlightPreview.insert(priorityIdx)
                    return .preview(pageIndex: priorityIdx, expectedRotation: state.rotationOverrides[priorityIdx], isPriority: true)
                }
            }

            // 2. Ahead in scroll direction & short reverse buffer in Tier 1 (stops cleanly once budget saturates).
            if state.fullBudgetSaturatedForFocus != focus
                && fullCapacity > immediateOffsets.count
                && projectedFullBytes + avgFullBytes <= maxFullBytes {
                let extraSlots = fullCapacity - immediateOffsets.count
                let aheadLimit = min(10, max(1, (extraSlots * 2) / 3))
                for step in 1...aheadLimit {
                    let idx = focus + step * dir
                    if needsFull(idx) {
                        state.inFlightFull.insert(idx)
                        return .full(pageIndex: idx, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[idx])
                    }
                }
                let behindLimit = min(3, max(0, extraSlots - aheadLimit))
                if behindLimit >= 1 {
                    for step in 1...behindLimit {
                        let idx = focus - step * dir
                        if needsFull(idx) {
                            state.inFlightFull.insert(idx)
                            return .full(pageIndex: idx, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[idx])
                        }
                    }
                }
            }

            // 3. Warm lightweight Tier-2 previews + edge strips outward across the document until 32 MiB fills
            //    (latches `previewBudgetSaturatedForFocus` on first eviction so it never oscillates on 150+ page PDFs).
            let maxRadius = max(focus, pageCount - 1 - focus)
            if state.previewBudgetSaturatedForFocus != focus
                && projectedPreviewBytes + avgPreviewBytes <= maxPreviewBytes {
                for radius in 0...maxRadius {
                    let forward = focus + radius * dir
                    if needsPreview(forward) {
                        state.inFlightPreview.insert(forward)
                        return .preview(pageIndex: forward, expectedRotation: state.rotationOverrides[forward], isPriority: false)
                    }
                    if radius > 0 {
                        let backward = focus - radius * dir
                        if needsPreview(backward) {
                            state.inFlightPreview.insert(backward)
                            return .preview(pageIndex: backward, expectedRotation: state.rotationOverrides[backward], isPriority: false)
                        }
                    }
                }
            }

            // 4. Fill remaining Tier-1 budget outward until budget saturates (typical decks stay 100% full-res in RAM).
            if maxRadius >= 1
                && state.fullBudgetSaturatedForFocus != focus
                && projectedFullBytes + avgFullBytes <= maxFullBytes {
                for radius in 1...maxRadius {
                    let forward = focus + radius * dir
                    if needsFull(forward) {
                        state.inFlightFull.insert(forward)
                        return .full(pageIndex: forward, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[forward])
                    }
                    let backward = focus - radius * dir
                    if needsFull(backward) {
                        state.inFlightFull.insert(backward)
                        return .full(pageIndex: backward, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[backward])
                    }
                }
            }

            return finishIdle()
        }
    }

    private func renderFullPage(_ pageIndex: Int, in doc: PDFDocument, longEdgePx: Int, rotationOverride: Int?) {
        guard let page = doc.page(at: pageIndex) else {
            lock.withLock { _ = $0.failedPages.insert(pageIndex) }
            return
        }
        if let rot = rotationOverride, ((page.rotation % 360) + 360) % 360 != rot {
            page.rotation = rot
        }
        let rot = ((page.rotation % 360) + 360) % 360
        let size = PDFPageRenderer.rotatedPageSize(for: page)
        guard size.width > 1, size.height > 1 else {
            lock.withLock { _ = $0.failedPages.insert(pageIndex) }
            return
        }
        let scale = CGFloat(longEdgePx) / max(size.width, size.height)
        let pw = max(1, Int((size.width * scale).rounded()))
        let ph = max(1, Int((size.height * scale).rounded()))
        let hasInteractive = Self.pageHasInteractiveAnnotations(page)

        guard let rendered = PDFPageRenderer.renderCGImageWithEdgeStrips(
            page: page,
            pixelWidth: pw,
            pixelHeight: ph,
            maxDimension: Self.maxFullLongEdgePx
        ) else {
            lock.withLock { _ = $0.failedPages.insert(pageIndex) }
            return
        }

        // Produce compact <=300px sidebar image OFF-MAIN right here so MainActor never allocates CGContexts.
        let sidebarCG = Self.downsampleOffMain(rendered.image, maxLongEdge: 300) ?? rendered.image

        let cost = rendered.image.bytesPerRow * rendered.image.height
        let stored: Bool = lock.withLock { state in
            guard !state.cancelled else { return false }
            if let currentOverride = state.rotationOverrides[pageIndex], currentOverride != rot {
                return false
            }
            if let old = state.fullPages[pageIndex] {
                state.fullBytes = max(0, state.fullBytes - old.byteCost)
            }
            state.fullPages[pageIndex] = FullEntry(
                image: rendered.image,
                strips: rendered.strips,
                rotation: rot,
                byteCost: cost,
                hasInteractiveAnnotations: hasInteractive
            )
            state.fullBytes += cost
            if let strips = rendered.strips {
                state.edgeStrips[pageIndex] = strips
            }
            state.totalFullRenders &+= 1
            if evictFullLocked(&state, protectedIndex: pageIndex) {
                state.fullBudgetSaturatedForFocus = state.focusPage
            }
            return true
        }

        if stored {
            notifyPageReady(pageIndex: pageIndex, sidebarImage: sidebarCG, isFull: true)
        }
    }

    private func renderPreviewPage(_ pageIndex: Int, in doc: PDFDocument, rotationOverride: Int?, isPriority: Bool) {
        guard let page = doc.page(at: pageIndex) else {
            lock.withLock { _ = $0.failedPages.insert(pageIndex) }
            return
        }
        if let rot = rotationOverride, ((page.rotation % 360) + 360) % 360 != rot {
            page.rotation = rot
        }
        let rot = ((page.rotation % 360) + 360) % 360
        let size = PDFPageRenderer.rotatedPageSize(for: page)
        guard size.width > 1, size.height > 1 else {
            lock.withLock { _ = $0.failedPages.insert(pageIndex) }
            return
        }
        let longEdge = pageCount > 90 ? 300 : Self.defaultPreviewLongEdgePx
        let scale = CGFloat(longEdge) / max(size.width, size.height)
        let pw = max(1, Int((size.width * scale).rounded()))
        let ph = max(1, Int((size.height * scale).rounded()))

        guard let rendered = PDFPageRenderer.renderCGImageWithEdgeStrips(
            page: page,
            pixelWidth: pw,
            pixelHeight: ph,
            maxDimension: longEdge
        ) else {
            lock.withLock { _ = $0.failedPages.insert(pageIndex) }
            return
        }

        let cost = rendered.image.bytesPerRow * rendered.image.height
        let stored: Bool = lock.withLock { state in
            guard !state.cancelled else { return false }
            if let currentOverride = state.rotationOverrides[pageIndex], currentOverride != rot {
                return false
            }
            if let old = state.previewPages[pageIndex] {
                state.previewBytes = max(0, state.previewBytes - old.byteCost)
            }
            state.previewPages[pageIndex] = PreviewEntry(
                image: rendered.image,
                strips: rendered.strips,
                rotation: rot,
                byteCost: cost
            )
            state.previewBytes += cost
            if state.edgeStrips[pageIndex] == nil, let strips = rendered.strips {
                state.edgeStrips[pageIndex] = strips
            }
            state.totalPreviewRenders &+= 1
            if evictPreviewsLocked(&state, protectedIndex: pageIndex) && !isPriority {
                state.previewBudgetSaturatedForFocus = state.focusPage
            }
            return true
        }

        if stored {
            notifyPageReady(pageIndex: pageIndex, sidebarImage: rendered.image, isFull: false)
        }
    }

    private func notifyPageReady(pageIndex: Int, sidebarImage: CGImage, isFull: Bool) {
        guard let handler = onPageReadyLock.withLock({ $0 }) else { return }
        Task { @MainActor in
            handler(pageIndex, sidebarImage, isFull)
        }
    }

    @discardableResult
    private func evictFullLocked(_ state: inout State, protectedIndex: Int? = nil) -> Bool {
        let focus = state.focusPage
        let dir = state.scrollDirection
        var evicted = false
        while state.fullBytes > maxFullBytes {
            guard let victim = farthestKey(
                in: state.fullPages.keys,
                from: focus,
                direction: dir,
                excluding: protectedIndex
            ) else { break }
            if let removed = state.fullPages.removeValue(forKey: victim) {
                state.fullBytes = max(0, state.fullBytes - removed.byteCost)
                evicted = true
            }
        }
        return evicted
    }

    @discardableResult
    private func evictPreviewsLocked(_ state: inout State, protectedIndex: Int? = nil) -> Bool {
        let focus = state.focusPage
        let dir = state.scrollDirection
        var evicted = false
        while state.previewBytes > maxPreviewBytes {
            guard let victim = farthestKey(
                in: state.previewPages.keys,
                from: focus,
                direction: dir,
                excluding: protectedIndex
            ) else { break }
            if let removed = state.previewPages.removeValue(forKey: victim) {
                state.previewBytes = max(0, state.previewBytes - removed.byteCost)
                evicted = true
            }
        }
        return evicted
    }

    /// Picks the page farthest from `focus`, biasing eviction toward pages *behind* the active scroll direction.
    private func farthestKey<C: Collection>(
        in keys: C,
        from focus: Int,
        direction: Int,
        excluding protectedIndex: Int? = nil
    ) -> Int? where C.Element == Int {
        var bestKey: Int?
        var bestScore = -1
        for k in keys {
            if k == protectedIndex { continue }
            let delta = k - focus
            let dist = abs(delta)
            let isAhead = (direction >= 0 && delta > 0) || (direction < 0 && delta < 0)
            let score = dist * 2 + (isAhead ? 0 : 1)
            if score > bestScore {
                bestScore = score
                bestKey = k
            }
        }
        return bestKey
    }

    private static func downsampleOffMain(_ image: CGImage, maxLongEdge: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > maxLongEdge else { return image }
        let scale = CGFloat(maxLongEdge) / CGFloat(longest)
        let w = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let h = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: PDFPageRenderer.colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Detects interactive form widgets / editable annotations so we bypass cached bitmap blits
    /// and let PDFKit render live form field states directly.
    private static func pageHasInteractiveAnnotations(_ page: PDFPage) -> Bool {
        for annotation in page.annotations {
            guard let type = annotation.type else { continue }
            if type == "Widget" || type == "Popup" || type == "FreeText" {
                return true
            }
        }
        return false
    }
}
