import AppKit
import Dispatch
import PDFKit
import os

/// Thread-safe, byte-budgeted background PDF page renderer and artwork cache for one active document.
///
/// Architectural guarantees:
/// 1. **Apple-safe thread isolation:** Creates and owns an *independent* `PDFDocument` instance strictly
///    on one serial background queue (sharing immutable file bytes when <= 128 MiB for <1 MiB overhead).
///    Never touches the `PDFDocument` owned by `PDFView`.
/// 2. **Strict byte budgets (not page counts):**
///    - Full reading pages: up to 192 MiB (Display P3 decoded `CGImage`s sized to the reader's Fit-Page
///      Retina resolution, prioritized around `focusPageIndex` and the active scroll direction).
///    - Lightweight previews & sidebar thumbnails: up to 32 MiB (~420px long edge so typical 50–80 page
///      reports keep EVERY page warm for instant sidebar & scroll-jump previews).
///    - Edge strips: standalone 1px Display P3 `PDFPageEdgeStrips` (~10 KB/page) retaining zero bytes of
///      the full-page bitmap, used to clamp PDFKit's white tile padding in both fast-blit and vector paths.
/// 3. **Safe resolution & annotation gating:** `lookupForDraw` only returns a cached bitmap when BOTH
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
        var focusPage: Int = 0
        var scrollDirection: Int = 1 // +1 forward, -1 backward
        var targetFullLongEdgePx: Int = 1600
        var workerScheduled: Bool = false
        var fullBudgetSaturatedForFocus: Int? = nil
        var previewBudgetSaturatedForFocus: Int? = nil
        var totalFullRenders: Int = 0
        var totalPreviewRenders: Int = 0

        var fullPages: [Int: FullEntry] = [:]
        var fullBytes: Int = 0
        var previewPages: [Int: PreviewEntry] = [:]
        var previewBytes: Int = 0
        var edgeStrips: [Int: PDFPageEdgeStrips] = [:]
        var rotationOverrides: [Int: Int] = [:]

        /// Pages that should never be rendered again in the current configuration (e.g. failed render).
        var failedPages: Set<Int> = []
    }

    let url: URL
    let sourceData: Data?
    let pageCount: Int
    let maxFullBytes: Int
    let maxPreviewBytes: Int

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let workerQueue: DispatchQueue
    private var workerDocument: PDFDocument?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    /// Invoked on the main thread when a page's preview or full image becomes ready.
    private let onPageReadyLock = OSAllocatedUnfairLock<(@MainActor @Sendable (Int, CGImage, Bool) -> Void)?>(initialState: nil)

    init(
        url: URL,
        sourceData: Data?,
        pageCount: Int,
        initialFullLongEdgePx: Int = 1600,
        maxFullBytes: Int = PDFPageCache.defaultMaxFullBytes,
        maxPreviewBytes: Int = PDFPageCache.defaultMaxPreviewBytes,
        onPageReady: (@MainActor @Sendable (Int, CGImage, Bool) -> Void)? = nil
    ) {
        self.url = url
        self.sourceData = sourceData
        self.pageCount = max(0, pageCount)
        self.maxFullBytes = max(4 * 1024 * 1024, maxFullBytes)
        self.maxPreviewBytes = max(2 * 1024 * 1024, maxPreviewBytes)
        self.workerQueue = DispatchQueue(
            label: "com.atelier.AssetManager.pdf-page-cache.\(UUID().uuidString)",
            qos: .userInitiated
        )
        let clampedTarget = max(Self.minFullLongEdgePx, min(Self.maxFullLongEdgePx, initialFullLongEdgePx))
        self.lock.withLock { $0.targetFullLongEdgePx = clampedTarget }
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
        scheduleWorkerIfNeeded()
    }

    func cancel() {
        lock.withLock { state in
            state.cancelled = true
            state.fullPages.removeAll(keepingCapacity: false)
            state.fullBytes = 0
            state.previewPages.removeAll(keepingCapacity: false)
            state.previewBytes = 0
            state.edgeStrips.removeAll(keepingCapacity: false)
        }
        onPageReadyLock.withLock { $0 = nil }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        workerQueue.async { [weak self] in
            self?.workerDocument = nil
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
                // Only bump target upward materially (or on big viewport changes) so minor resizes don't churn RAM.
                if abs(clamped - state.targetFullLongEdgePx) >= 160 {
                    state.targetFullLongEdgePx = clamped
                }
            }
            if state.focusPage != oldFocus || state.scrollDirection != oldDir || state.targetFullLongEdgePx != oldTarget {
                state.fullBudgetSaturatedForFocus = nil
                state.previewBudgetSaturatedForFocus = nil
            }
            return !state.workerScheduled
        }
        if shouldSchedule {
            scheduleWorkerIfNeeded()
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
        scheduleWorkerIfNeeded()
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

    /// Worker status & render counts for verifying finite termination under tight budgets.
    var workerStatsForTesting: (isRunning: Bool, fullRenders: Int, previewRenders: Int) {
        lock.withLock { ($0.workerScheduled, $0.totalFullRenders, $0.totalPreviewRenders) }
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

    // MARK: Isolated Serial Background Worker

    private func setupMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: workerQueue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            self.trimForMemoryPressure(aggressive: source.data.contains(.critical))
        }
        source.resume()
        memoryPressureSource = source
    }

    private func scheduleWorkerIfNeeded() {
        let shouldStart = lock.withLock { state -> Bool in
            guard !state.cancelled, !state.workerScheduled else { return false }
            state.workerScheduled = true
            return true
        }
        guard shouldStart else { return }
        workerQueue.async { [weak self] in
            self?.runWorkerLoop()
        }
    }

    private enum WorkItem {
        case full(pageIndex: Int, longEdgePx: Int, expectedRotation: Int?)
        case preview(pageIndex: Int, expectedRotation: Int?)
    }

    private func ensureWorkerDocument() -> PDFDocument? {
        if let workerDocument { return workerDocument }
        let doc: PDFDocument? = if let sourceData {
            PDFDocument(data: sourceData)
        } else {
            PDFDocument(url: url)
        }
        workerDocument = doc
        return doc
    }

    private func runWorkerLoop() {
        while true {
            guard let item = nextWorkItem() else {
                lock.withLock { $0.workerScheduled = false }
                return
            }
            guard let doc = ensureWorkerDocument() else {
                lock.withLock { state in
                    state.cancelled = true
                    state.workerScheduled = false
                }
                return
            }

            autoreleasepool {
                switch item {
                case .full(let idx, let longEdgePx, let overrideRot):
                    renderFullPage(idx, in: doc, longEdgePx: longEdgePx, rotationOverride: overrideRot)
                case .preview(let idx, let overrideRot):
                    renderPreviewPage(idx, in: doc, rotationOverride: overrideRot)
                }
            }
        }
    }

    private func nextWorkItem() -> WorkItem? {
        lock.withLock { state -> WorkItem? in
            guard !state.cancelled, pageCount > 0 else { return nil }
            let focus = max(0, min(pageCount - 1, state.focusPage))
            let dir = state.scrollDirection >= 0 ? 1 : -1
            let targetPx = state.targetFullLongEdgePx

            func needsFull(_ idx: Int) -> Bool {
                guard idx >= 0 && idx < pageCount, !state.failedPages.contains(idx) else { return false }
                guard let existing = state.fullPages[idx] else { return true }
                if let rot = state.rotationOverrides[idx], existing.rotation != rot { return true }
                let existingMax = max(existing.image.width, existing.image.height)
                return existingMax + 140 < targetPx
            }

            func needsPreview(_ idx: Int) -> Bool {
                guard idx >= 0 && idx < pageCount, !state.failedPages.contains(idx) else { return false }
                if let existing = state.previewPages[idx] {
                    if let rot = state.rotationOverrides[idx], existing.rotation != rot { return true }
                    return false
                }
                // If we already have a valid full image + strips, no separate preview needed unless full is evicted later.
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
            let fullCapacity = max(1, maxFullBytes / avgFullBytes)

            // 1. Immediate visible neighborhood (capped strictly to `fullCapacity` so Step 1 can never evict itself).
            let immediateOffsets = [0, dir, -dir, 2 * dir].prefix(fullCapacity)
            for off in immediateOffsets {
                let idx = focus + off
                if needsFull(idx) {
                    return .full(pageIndex: idx, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[idx])
                }
            }

            // 2. Ahead in scroll direction & short reverse buffer in Tier 1 (stops cleanly once budget saturates).
            if state.fullBudgetSaturatedForFocus != focus && fullCapacity > immediateOffsets.count {
                let extraSlots = fullCapacity - immediateOffsets.count
                let aheadLimit = min(10, max(1, (extraSlots * 2) / 3))
                for step in 1...aheadLimit {
                    let idx = focus + step * dir
                    if needsFull(idx) {
                        return .full(pageIndex: idx, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[idx])
                    }
                }
                let behindLimit = min(3, max(0, extraSlots - aheadLimit))
                if behindLimit >= 1 {
                    for step in 1...behindLimit {
                        let idx = focus - step * dir
                        if needsFull(idx) {
                            return .full(pageIndex: idx, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[idx])
                        }
                    }
                }
            }

            // 3. Warm lightweight Tier-2 previews + edge strips outward across the document until 32 MiB fills
            //    (latches `previewBudgetSaturatedForFocus` on first eviction so it never oscillates on 150+ page PDFs).
            let maxRadius = max(focus, pageCount - 1 - focus)
            if state.previewBudgetSaturatedForFocus != focus && state.previewBytes + avgPreviewBytes <= maxPreviewBytes {
                for radius in 0...maxRadius {
                    let forward = focus + radius * dir
                    if needsPreview(forward) {
                        return .preview(pageIndex: forward, expectedRotation: state.rotationOverrides[forward])
                    }
                    if radius > 0 {
                        let backward = focus - radius * dir
                        if needsPreview(backward) {
                            return .preview(pageIndex: backward, expectedRotation: state.rotationOverrides[backward])
                        }
                    }
                }
            }

            // 4. Fill remaining Tier-1 budget outward until budget saturates (typical decks stay 100% full-res in RAM).
            if maxRadius >= 1
                && state.fullBudgetSaturatedForFocus != focus
                && state.fullBytes + avgFullBytes <= maxFullBytes {
                for radius in 1...maxRadius {
                    let forward = focus + radius * dir
                    if needsFull(forward) {
                        return .full(pageIndex: forward, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[forward])
                    }
                    let backward = focus - radius * dir
                    if needsFull(backward) {
                        return .full(pageIndex: backward, longEdgePx: targetPx, expectedRotation: state.rotationOverrides[backward])
                    }
                }
            }

            return nil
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
            notifyPageReady(pageIndex: pageIndex, image: rendered.image, isFull: true)
        }
    }

    private func renderPreviewPage(_ pageIndex: Int, in doc: PDFDocument, rotationOverride: Int?) {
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
        // Adapt preview long-edge slightly for huge 100+ page documents so more pages fit in 32 MiB.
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
            if evictPreviewsLocked(&state, protectedIndex: pageIndex) {
                state.previewBudgetSaturatedForFocus = state.focusPage
            }
            return true
        }

        if stored {
            notifyPageReady(pageIndex: pageIndex, image: rendered.image, isFull: false)
        }
    }

    private func notifyPageReady(pageIndex: Int, image: CGImage, isFull: Bool) {
        guard let handler = onPageReadyLock.withLock({ $0 }) else { return }
        Task { @MainActor in
            handler(pageIndex, image, isFull)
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
            // Keep pages ahead of scroll slightly longer than pages behind scroll.
            let isAhead = (direction >= 0 && delta > 0) || (direction < 0 && delta < 0)
            let score = dist * 2 + (isAhead ? 0 : 1)
            if score > bestScore {
                bestScore = score
                bestKey = k
            }
        }
        return bestKey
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
