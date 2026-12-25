import AppKit
import PDFKit
import SwiftUI
import os

// MARK: - Models

enum PDFReaderPageLayout: String, CaseIterable, Identifiable, Sendable {
    case singlePage
    case twoPages

    var id: String { rawValue }
    var isTwoUp: Bool { self == .twoPages }
    var label: String { self == .singlePage ? "Single Page" : "Two Pages" }
    var iconName: String { self == .singlePage ? "doc" : "book" }

    func pdfDisplayMode(continuous: Bool) -> PDFDisplayMode {
        switch (self, continuous) {
        case (.singlePage, true): .singlePageContinuous
        case (.singlePage, false): .singlePage
        case (.twoPages, true): .twoUpContinuous
        case (.twoPages, false): .twoUp
        }
    }
}

enum PDFSidebarTab: String, CaseIterable, Identifiable, Sendable {
    case thumbnails
    case outline

    var id: String { rawValue }
    var label: String {
        switch self {
        case .thumbnails: "Pages"
        case .outline: "Contents"
        }
    }
}

struct PDFOutlineItem: Identifiable {
    let id: String
    let label: String
    let depth: Int
    let pageIndex: Int?
    let destination: PDFDestination?
}

/// Per-page observation-isolated thumbnail slot so background preloading updates ONLY the single
/// sidebar row whose page just finished rendering (eliminating global `thumbnailRevision` storms).
@MainActor
@Observable
final class PDFThumbnailSlot {
    var image: NSImage?
    init(image: NSImage? = nil) { self.image = image }
}

// MARK: - Controller

@MainActor
@Observable
final class PDFReaderController {
    var document: PDFDocument?
    var documentURL: URL?
    var assetID: String?
    var isLoading: Bool = false
    var loadFailed: Bool = false
    var isLockedDocument: Bool = false
    var currentPageIndex: Int = 0
    var pageCount: Int = 0
    var pageLayout: PDFReaderPageLayout = .singlePage { didSet { applyDisplaySettingsIfNeeded() } }
    var continuousScroll: Bool = true { didSet { applyDisplaySettingsIfNeeded() } }
    var displaysAsBook: Bool = false { didSet { applyDisplaySettingsIfNeeded() } }
    var effectivePDFDisplayMode: PDFDisplayMode { pageLayout.pdfDisplayMode(continuous: continuousScroll) }
    var isSidebarVisible: Bool = false
    var hasUserToggledSidebar: Bool = false
    var sidebarTab: PDFSidebarTab = .thumbnails
    var isSearchVisible: Bool = false
    var searchQuery: String = ""
    var searchMatches: [PDFSelection] = []
    var currentMatchIndex: Int = 0
    var hasTextSelection: Bool = false
    var isViewModeMenuOpen: Bool = false
    var isPageJumpEditing: Bool = false
    var documentTitle: String?
    var documentAuthor: String?
    var currentPageSizePoints: CGSize = .zero
    var outlineItems: [PDFOutlineItem] = []

    var thumbnailRevision: Int = 0
    var searchFocusTrigger: Int = 0
    /// True once `AssetPDFView` has populated its first page tiles after opening a document,
    /// keeping the HeroZoom cover placeholder on top so heavy PDFs never flash white on open.
    var isFirstPageReady: Bool = false
    var hasOutline: Bool { !outlineItems.isEmpty }

    @ObservationIgnored let readerID = UUID()
    @ObservationIgnored private weak var activePreloadCache: PDFPreloadCache?
    @ObservationIgnored let viewModeFrameBox = StudioDropdownFrameBox()
    @ObservationIgnored var onRelativeZoomChanged: ((Double) -> Void)?
    @ObservationIgnored weak var pdfView: AssetPDFView?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var firstPageReadyTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarWarmTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailBumpTask: Task<Void, Never>?
    @ObservationIgnored private var sourceDataUpgradeTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarSettleTask: Task<Void, Never>?
    @ObservationIgnored private(set) var pageCache: PDFPageCache?
    @ObservationIgnored private var thumbnailSlots: [PDFThumbnailSlot] = []
    @ObservationIgnored private var suppressFitScaleUntil: CFAbsoluteTime = 0
    @ObservationIgnored private var sidebarScaleLockedFactor: CGFloat?
    @ObservationIgnored private var sidebarScaleAnchorAtTop: Bool = true
    @ObservationIgnored private var liveZoomDragStartFactor: CGFloat?
    var isDraggingLiveZoom: Bool { liveZoomDragStartFactor != nil }
    @ObservationIgnored private var baseScaleFactor: CGFloat = 1.0
    @ObservationIgnored private var isFittedToPage: Bool = true
    @ObservationIgnored private(set) var hasRotatedPage: Bool = false
    @ObservationIgnored private var pendingInitialScrollToTop: Bool = false
    @ObservationIgnored private var isProgrammaticZoomUpdate: Bool = false
    @ObservationIgnored private var lastReportedRelativeZoom: Double = 1.0
    @ObservationIgnored private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 80
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    // MARK: Lifecycle

    func load(
        url: URL,
        assetID: String,
        dateModified: Date? = nil,
        expectedPageCount: Int? = nil,
        animateSidebarOpen: Bool = true,
        preloadCache: PDFPreloadCache? = nil
    ) {
        let cache = preloadCache ?? .shared
        if self.assetID == assetID, self.documentURL == url, (document != nil || isLoading), !loadFailed {
            return
        }
        loadTask?.cancel(); loadTask = nil
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        searchTask?.cancel(); searchTask = nil
        clearDocumentState()
        self.documentURL = url
        self.assetID = assetID
        self.isLoading = true
        self.loadFailed = false
        self.isLockedDocument = false
        if !hasUserToggledSidebar, let expectedPageCount {
            let shouldShow = expectedPageCount > 1
            if self.isSidebarVisible != shouldShow {
                setSidebarVisible(shouldShow, animated: shouldShow ? animateSidebarOpen : false)
            }
        }

        // Fast 0ms path: if already warmed by grid selection, recent open, or neighbor preload,
        // adopt the document and pre-rendered sidebar thumbnails synchronously on Frame 0.
        if let warm = cache.syncEntry(for: assetID, url: url, dateModified: dateModified) {
            adoptPreloadedEntry(warm, animateSidebarOpen: animateSidebarOpen, preloadCache: cache)
            return
        }

        loadTask = Task { [weak self] in
            let outcome = await cache.loadDocument(
                url: url,
                assetID: assetID,
                dateModified: dateModified,
                priority: .userInitiated,
                loadBytesIntoMemory: true
            )
            guard let self, !Task.isCancelled, self.assetID == assetID else { return }
            switch outcome {
            case .ready(let entry):
                self.adoptPreloadedEntry(entry, animateSidebarOpen: animateSidebarOpen, preloadCache: cache)
            case .locked:
                self.isLoading = false
                self.isLockedDocument = true
                self.loadFailed = true
            case .failed:
                self.isLoading = false
                self.loadFailed = true
            }
        }
    }

    private func adoptPreloadedEntry(
        _ entry: PDFPreloadedEntry,
        animateSidebarOpen: Bool,
        preloadCache: PDFPreloadCache
    ) {
        guard let isolatedDoc = preloadCache.checkoutDocument(for: entry, readerID: readerID) else {
            self.isLoading = false
            self.loadFailed = true
            return
        }
        let activeBytes = preloadCache.activeSourceData(for: entry.assetID) ?? entry.sourceData
        self.activePreloadCache = preloadCache
        self.document = isolatedDoc
        self.pageCount = isolatedDoc.pageCount
        self.currentPageIndex = 0
        self.documentTitle = entry.title
        self.documentAuthor = entry.author
        self.currentPageSizePoints = entry.firstPageSizePoints
        self.outlineItems = entry.outlineItems
        if self.sidebarTab == .outline && self.outlineItems.isEmpty { self.sidebarTab = .thumbnails }
        self.thumbnailSlots = (0..<isolatedDoc.pageCount).map { idx in
            PDFThumbnailSlot(image: entry.thumbnails[idx])
        }
        for (pageIndex, thumb) in entry.thumbnails {
            self.thumbnailCache.setObject(thumb, forKey: self.thumbnailCacheKey(for: pageIndex))
        }
        if !self.hasUserToggledSidebar {
            let shouldShow = isolatedDoc.pageCount > 1
            if self.isSidebarVisible != shouldShow {
                self.setSidebarVisible(shouldShow, animated: shouldShow ? animateSidebarOpen : false)
            }
        }
        self.baseScaleFactor = 1.0
        self.isFittedToPage = true
        self.pendingInitialScrollToTop = true
        self.lastReportedRelativeZoom = 1.0
        self.isLoading = false
        self.loadFailed = false

        // Start our isolated, byte-budgeted multi-worker background page cache (192 MiB full +
        // 32 MiB previews + 1px Display P3 edge strips) on independent PDFDocument instances sharing
        // immutable file bytes. Compact 300px sidebar thumbnails are downscaled off-main and routed
        // straight into per-page `PDFThumbnailSlot`s (zero MainActor CGContext work, zero global blasts).
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        thumbnailBumpTask?.cancel(); thumbnailBumpTask = nil
        sourceDataUpgradeTask?.cancel(); sourceDataUpgradeTask = nil
        pageCache?.cancel(); pageCache = nil

        let expectedID = entry.assetID
        let initialFullPx = computeTargetFullLongEdgePx(in: pdfView)
        let cacheWorker = PDFPageCache(
            url: entry.url,
            sourceData: activeBytes,
            pageCount: isolatedDoc.pageCount,
            initialFullLongEdgePx: initialFullPx
        )
        for (pageIndex, thumb) in entry.thumbnails {
            if let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let rot = isolatedDoc.page(at: pageIndex)?.rotation ?? 0
                cacheWorker.seedPreview(pageIndex: pageIndex, image: cg, rotation: rot)
            }
        }
        cacheWorker.setOnPageReady { [weak self, weak preloadCache] pageIndex, sidebarCG, isFull in
            guard let self, self.assetID == expectedID else { return }
            let key = self.thumbnailCacheKey(for: pageIndex)
            if !isFull || self.thumbnailCache.object(forKey: key) == nil {
                let thumbImg = NSImage(
                    cgImage: sidebarCG,
                    size: NSSize(width: sidebarCG.width, height: sidebarCG.height)
                )
                let cost = max(1, sidebarCG.bytesPerRow * sidebarCG.height)
                self.thumbnailCache.setObject(thumbImg, forKey: key, cost: cost)
                if pageIndex >= 0 && pageIndex < self.thumbnailSlots.count {
                    self.thumbnailSlots[pageIndex].image = thumbImg
                }
                if !self.hasRotatedPage, pageIndex < PDFPreloadCache.defaultSidebarWarmCount {
                    preloadCache?.storeThumbnail(thumbImg, for: expectedID, pageIndex: pageIndex)
                }
            }
            self.pdfView?.handleBackgroundPageReady(pageIndex: pageIndex)
        }
        self.pageCache = cacheWorker
        if let pdfView, pdfView.document === isolatedDoc {
            pdfView.attachPageCache(cacheWorker, for: isolatedDoc)
        }
        cacheWorker.start()

        // If this entry came from a speculative grid preload (`sourceData == nil`), quietly read its
        // bytes once off-main (<= 128 MiB) and upgrade `cacheWorker` to the 3-worker in-memory pool.
        if activeBytes == nil {
            let fileURL = entry.url
            let maxBytes = PDFPageCache.maxActiveFileBytes
            sourceDataUpgradeTask = Task { [weak self, weak cacheWorker, weak preloadCache] in
                let loaded = await Task.detached(priority: .userInitiated) { () -> Data? in
                    guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                          size > 0, size <= maxBytes else { return nil }
                    return try? Data(contentsOf: fileURL)
                }.value
                guard let self, !Task.isCancelled, self.assetID == expectedID, let loaded else { return }
                preloadCache?.updateActiveSourceData(loaded, for: expectedID)
                cacheWorker?.upgradeSourceData(loaded)
            }
        }
    }

    func thumbnailSlot(for pageIndex: Int) -> PDFThumbnailSlot? {
        guard pageIndex >= 0 && pageIndex < thumbnailSlots.count else { return nil }
        return thumbnailSlots[pageIndex]
    }

    /// Routes an on-demand sidebar thumbnail request into the shared isolated `PDFPageCache` worker
    /// pool (zero duplicate `PDFDocument` spawns when scrolling quickly through a long sidebar).
    func requestSidebarThumbnail(for pageIndex: Int) {
        guard pageIndex >= 0 && pageIndex < pageCount else { return }
        if let cached = cachedThumbnail(for: pageIndex) {
            if pageIndex < thumbnailSlots.count && thumbnailSlots[pageIndex].image == nil {
                thumbnailSlots[pageIndex].image = cached
            }
            return
        }
        if let page = document?.page(at: pageIndex) {
            let rot = ((page.rotation % 360) + 360) % 360
            if let ready = pageCache?.sidebarImage(pageIndex: pageIndex, rotation: rot) {
                let cost = max(1, Int(ready.size.width * ready.size.height) * 4)
                thumbnailCache.setObject(ready, forKey: thumbnailCacheKey(for: pageIndex), cost: cost)
                if pageIndex < thumbnailSlots.count {
                    thumbnailSlots[pageIndex].image = ready
                }
                return
            }
        }
        pageCache?.requestPriorityPreview(pageIndex: pageIndex)
    }

    private func computeTargetFullLongEdgePx(in pdfView: AssetPDFView?) -> Int {
        guard let pdfView, pdfView.bounds.width > 40, pdfView.bounds.height > 40 else { return 1600 }
        let backing = pdfView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let fitLongPt = max(
            pdfView.bounds.width - AssetPDFView.fitPageHorizontalPadding,
            pdfView.bounds.height - AssetPDFView.fitPageVerticalPadding
        )
        // Add ~15% headroom above Fit Page so gentle zoom-ins and crisp Retina edges stay on the fast cache.
        let desired = Int((fitLongPt * backing * 1.15).rounded())
        return max(PDFPageCache.minFullLongEdgePx, min(PDFPageCache.maxFullLongEdgePx, desired))
    }

    func setSidebarVisible(_ visible: Bool, animated: Bool) {
        guard isSidebarVisible != visible else { return }
        sidebarSettleTask?.cancel()
        sidebarSettleTask = nil

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Keep PDFKit's tile scale locked during the 180ms slide (avoiding 20+ tile rebuilds)
            // while GPU-scaling `documentView.layer` on every frame so Single & Two Pages glide
            // seamlessly into their new fitted size, then atomically swap to crisp tiles at settle.
            if let pdfView {
                beginSidebarScaleAnimation(in: pdfView)
            }
            suppressFitScaleUntil = CFAbsoluteTimeGetCurrent() + 0.21
            withAnimation(.easeOut(duration: 0.18)) {
                isSidebarVisible = visible
            }
            sidebarSettleTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(210))
                guard let self, !Task.isCancelled, let pdfView = self.pdfView else { return }
                self.finishSidebarScaleAnimation(in: pdfView)
            }
        } else {
            cancelSidebarScaleAnimation()
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                isSidebarVisible = visible
            }
        }
    }

    func beginSidebarScaleAnimation(in pdfView: AssetPDFView) {
        guard isFittedToPage, document != nil, pdfView.scaleFactor > 0.05 else { return }
        if sidebarScaleLockedFactor == nil {
            sidebarScaleLockedFactor = pdfView.scaleFactor
            sidebarScaleAnchorAtTop = currentPageIndex == 0
                || (pageLayout.isTwoUp && !displaysAsBook && currentPageIndex == 1)
            pdfView.beginSidebarCurtain(anchorAtTop: sidebarScaleAnchorAtTop)
        }
        suppressFitScaleUntil = CFAbsoluteTimeGetCurrent() + 0.21
    }

    func cancelSidebarScaleAnimation() {
        sidebarSettleTask?.cancel()
        sidebarSettleTask = nil
        suppressFitScaleUntil = 0
        sidebarScaleLockedFactor = nil
        pdfView?.clearLiveSidebarScale()
    }

    func finishSidebarScaleAnimation(in pdfView: AssetPDFView) {
        sidebarSettleTask?.cancel()
        sidebarSettleTask = nil
        suppressFitScaleUntil = 0
        let wasLocked = sidebarScaleLockedFactor != nil
        let anchorAtTop = sidebarScaleAnchorAtTop
        sidebarScaleLockedFactor = nil

        guard pdfView.bounds.width > 40, pdfView.bounds.height > 40,
              let fit = fitPageScale(in: pdfView) else {
            pdfView.clearLiveSidebarScale()
            return
        }
        baseScaleFactor = fit
        guard isFittedToPage, abs(pdfView.scaleFactor - fit) > 0.002 else {
            if isFittedToPage {
                centerDocumentHorizontally(in: pdfView)
            } else {
                reportCurrentRelativeZoomIfChanged(in: pdfView)
            }
            pdfView.clearLiveSidebarScale()
            return
        }

        performStableTransition(
            in: pdfView,
            minHoldMilliseconds: 50,
            preferFastRotationReuse: false,
            installCurtain: wasLocked
        ) {
            pdfView.endSidebarCurtainKeepingCover()
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = fit
            }
            pdfView.layoutDocumentView()
            if anchorAtTop {
                scrollToTopOfFirstPage(in: pdfView)
            }
            centerDocumentHorizontally(in: pdfView)
        }
    }

    func toggleSidebar() {
        isViewModeMenuOpen = false
        hasUserToggledSidebar = true
        setSidebarVisible(!isSidebarVisible, animated: true)
    }

    func reset() {
        loadTask?.cancel(); loadTask = nil
        firstPageReadyTask?.cancel(); firstPageReadyTask = nil
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        thumbnailBumpTask?.cancel(); thumbnailBumpTask = nil
        sourceDataUpgradeTask?.cancel(); sourceDataUpgradeTask = nil
        searchTask?.cancel(); searchTask = nil
        sidebarSettleTask?.cancel(); sidebarSettleTask = nil
        pageCache?.cancel(); pageCache = nil
        thumbnailSlots.removeAll(keepingCapacity: false)
        pdfView?.detachPageCache()
        suppressFitScaleUntil = 0
        sidebarScaleLockedFactor = nil
        liveZoomDragStartFactor = nil
        pdfView?.clearLiveSidebarScale()
        pdfView?.clearLiveZoomScale()
        clearDocumentState()
        documentURL = nil
        assetID = nil
        isLoading = false
        loadFailed = false
        isLockedDocument = false
        isSidebarVisible = false
        hasUserToggledSidebar = false
    }

    private func clearDocumentState() {
        if let prevID = assetID {
            activePreloadCache?.releaseDocument(assetID: prevID, readerID: readerID, wasMutated: hasRotatedPage)
        }
        activePreloadCache = nil
        firstPageReadyTask?.cancel(); firstPageReadyTask = nil
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        thumbnailBumpTask?.cancel(); thumbnailBumpTask = nil
        sourceDataUpgradeTask?.cancel(); sourceDataUpgradeTask = nil
        pageCache?.cancel(); pageCache = nil
        thumbnailSlots.removeAll(keepingCapacity: false)
        isFirstPageReady = false
        thumbnailCache.removeAllObjects()
        performProgrammaticZoom {
            pdfView?.clearDisplayModeCover()
            pdfView?.clearScrollPreviews()
            pdfView?.detachPageCache()
            pdfView?.highlightedSelections = nil
            pdfView?.clearSelection()
            pdfView?.autoScales = false
            pdfView?.document = nil
        }
        document = nil
        currentPageIndex = 0
        pageCount = 0
        isSearchVisible = false
        searchQuery = ""
        searchMatches = []
        currentMatchIndex = 0
        hasTextSelection = false
        isViewModeMenuOpen = false
        isPageJumpEditing = false
        documentTitle = nil
        documentAuthor = nil
        currentPageSizePoints = .zero
        outlineItems = []
        baseScaleFactor = 1.0
        isFittedToPage = true
        hasRotatedPage = false
        pendingInitialScrollToTop = false
        lastReportedRelativeZoom = 1.0
    }

    // MARK: Navigation & Rotation

    func goToPage(_ index: Int) {
        guard let document, pageCount > 0 else { return }
        let clamped = max(0, min(pageCount - 1, index))
        guard let page = document.page(at: clamped) else { return }
        currentPageIndex = clamped
        currentPageSizePoints = Self.rotatedPageSize(for: page)
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()
        pdfView?.clearDisplayModeCover()
        pdfView?.go(to: page)
    }

    func goToOutlineItem(_ item: PDFOutlineItem) {
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()
        pdfView?.clearDisplayModeCover()
        if let destination = item.destination, let pdfView {
            pdfView.go(to: destination)
            if let page = destination.page, let document {
                let idx = document.index(for: page)
                if idx != NSNotFound && idx >= 0 && idx < pageCount {
                    currentPageIndex = idx
                    currentPageSizePoints = Self.rotatedPageSize(for: page)
                }
            }
        } else if let index = item.pageIndex {
            goToPage(index)
        }
    }

    func nextPage() {
        guard pageCount > 0 else { return }
        goToPage(currentPageIndex + 1)
    }

    func previousPage() {
        guard pageCount > 0 else { return }
        goToPage(currentPageIndex - 1)
    }

    /// Apple Preview-style Left/Right arrow navigation inside a self-contained PDF:
    /// returns `false` when zoomed wider than the viewport so PDFView pans horizontally instead,
    /// otherwise turns one page (or one spread in Two Pages mode) and clamps cleanly at ends.
    @discardableResult
    func stepPage(by delta: Int) -> Bool {
        guard delta != 0, let pdfView, pageCount > 0 else { return true }
        if let docView = pdfView.documentView,
           let clip = docView.enclosingScrollView?.contentView,
           docView.frame.width > clip.bounds.width + 1.0 {
            return false
        }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()
        pdfView.clearDisplayModeCover()
        if delta > 0 {
            if pdfView.canGoToNextPage {
                pdfView.goToNextPage(nil)
                handlePageChanged(in: pdfView)
            }
        } else {
            if pdfView.canGoToPreviousPage {
                pdfView.goToPreviousPage(nil)
                handlePageChanged(in: pdfView)
            }
        }
        return true
    }

    func rotateCurrentPage(by degrees: Int) {
        guard let pdfView,
              let page = pdfView.currentPage ?? document?.page(at: currentPageIndex) else { return }
        let pageIdx = document.map { $0.index(for: page) } ?? currentPageIndex
        let onFirstSpread = pageIdx == 0 || (pageLayout.isTwoUp && !displaysAsBook && pageIdx == 1)

        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()

        performStableTransition(
            in: pdfView,
            preferredPages: [page],
            minHoldMilliseconds: 60,
            preferFastRotationReuse: true
        ) {
            page.rotation = ((page.rotation + degrees) % 360 + 360) % 360
            hasRotatedPage = true
            currentPageSizePoints = Self.rotatedPageSize(for: page)

            refreshBaseScaleIfAutoScaling()
            pdfView.layoutDocumentView()
            if onFirstSpread {
                scrollToTopOfFirstPage(in: pdfView)
            } else {
                clearScrollTopInset(in: pdfView)
                pdfView.go(to: page)
            }
            centerDocumentHorizontally(in: pdfView)
        }

        // Invalidate background page cache for this rotated page so cached bitmaps & edge strips
        // regenerate at the new orientation, and update its sidebar thumbnail immediately.
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        if pageIdx >= 0 && pageIdx < pageCount {
            pageCache?.invalidatePage(pageIdx, newRotation: page.rotation)
            if let rotatedThumb = Self.renderPageToWhitePaper(page, maxPixelSize: PDFPreloadCache.sidebarThumbPixelWidth) {
                let cost = max(1, Int(rotatedThumb.size.width * rotatedThumb.size.height) * 4)
                thumbnailCache.setObject(rotatedThumb, forKey: thumbnailCacheKey(for: pageIdx), cost: cost)
                if pageIdx < thumbnailSlots.count {
                    thumbnailSlots[pageIdx].image = rotatedThumb
                }
            }
        }
        // Detach only if this reader owned the warm shared PDFDocument so other windows and future
        // opens stay unrotated while preserving active source bytes.
        if let assetID {
            (activePreloadCache ?? PDFPreloadCache.shared).markReaderMutated(assetID: assetID, readerID: readerID)
        }
        thumbnailRevision &+= 1
    }

    // MARK: Zoom

    func zoomToFitPage() {
        guard let pdfView, document != nil else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()
        isFittedToPage = true
        let fit = fitPageScale(in: pdfView)
        let shouldCurtain = pdfView.window != nil && pdfView.bounds.width > 40
            && fit.map({ abs(pdfView.scaleFactor - $0) > 0.004 }) == true
        performStableTransition(in: pdfView, minHoldMilliseconds: 50, installCurtain: shouldCurtain) {
            performProgrammaticZoom {
                pdfView.autoScales = false
                if let fit {
                    baseScaleFactor = fit
                    pdfView.scaleFactor = fit
                }
            }
            pdfView.layoutDocumentView()
            if currentPageIndex == 0 || (pageLayout.isTwoUp && !displaysAsBook && currentPageIndex == 1) {
                scrollToTopOfFirstPage(in: pdfView)
            }
            centerDocumentHorizontally(in: pdfView)
        }
        lastReportedRelativeZoom = 1.0
        onRelativeZoomChanged?(1.0)
    }

    func zoomToFitWidth() {
        guard let pdfView,
              let page = pdfView.currentPage ?? document?.page(at: currentPageIndex) else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()
        if let fit = fitPageScale(in: pdfView) { baseScaleFactor = fit }
        let pageWidth = max(1, Self.rotatedPageSize(for: page).width)
        let targetContentW = pageLayout.isTwoUp ? (pageWidth * 2 + 32) : pageWidth
        let visibleWidth = max(120, pdfView.bounds.width - AssetPDFView.fitPageHorizontalPadding)
        let targetScale = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, visibleWidth / targetContentW))
        isFittedToPage = false
        let shouldCurtain = pdfView.window != nil && pdfView.bounds.width > 40
            && abs(pdfView.scaleFactor - targetScale) > 0.004
        performStableTransition(in: pdfView, minHoldMilliseconds: 50, installCurtain: shouldCurtain) {
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = targetScale
            }
            pdfView.layoutDocumentView()
        }
        let relative = max(0.5, min(12.0, Double(targetScale / max(0.05, baseScaleFactor))))
        lastReportedRelativeZoom = relative
        onRelativeZoomChanged?(relative)
    }

    /// Starts a GPU-gliding zoom-slider drag without rebuilding PDFKit tiles mid-drag (matching
    /// trackpad pinch and eliminating mid-drag tile/edge strobing).
    func beginLiveZoomDrag() {
        guard let pdfView, document != nil, pdfView.scaleFactor > 0.05 else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        if isFittedToPage || baseScaleFactor <= 0.05, let fit = fitPageScale(in: pdfView) {
            baseScaleFactor = fit
        }
        if liveZoomDragStartFactor == nil {
            liveZoomDragStartFactor = pdfView.scaleFactor
            pdfView.beginZoomCurtain()
        }
    }

    func updateLiveZoomDrag(relativeScale scale: Double) {
        guard let pdfView, document != nil else { return }
        if liveZoomDragStartFactor == nil {
            beginLiveZoomDrag()
        }
        guard let startFactor = liveZoomDragStartFactor, startFactor > 0.05 else { return }
        let clamped = max(0.25, min(12.0, scale))
        let targetScale: CGFloat = abs(clamped - 1.0) < 0.0005
            ? (fitPageScale(in: pdfView) ?? baseScaleFactor)
            : max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, baseScaleFactor * CGFloat(clamped)))
        let ratio = targetScale / startFactor
        pdfView.applyLiveZoomScale(ratio: ratio)
        lastReportedRelativeZoom = clamped
    }

    func finishLiveZoomDrag(finalRelativeScale scale: Double) {
        guard let pdfView, document != nil else {
            liveZoomDragStartFactor = nil
            return
        }
        let wasDragging = liveZoomDragStartFactor != nil
        liveZoomDragStartFactor = nil

        if isFittedToPage || baseScaleFactor <= 0.05, let fit = fitPageScale(in: pdfView) {
            baseScaleFactor = fit
        }
        let isFit = abs(scale - 1.0) < 0.0005
        let clamped = isFit ? 1.0 : max(0.25, min(12.0, scale))
        let targetScale: CGFloat
        if isFit {
            let fit = fitPageScale(in: pdfView) ?? baseScaleFactor
            baseScaleFactor = fit
            targetScale = fit
            isFittedToPage = true
        } else {
            isFittedToPage = false
            targetScale = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, baseScaleFactor * CGFloat(clamped)))
        }
        lastReportedRelativeZoom = clamped

        guard abs(pdfView.scaleFactor - targetScale) > 0.0002 else {
            pdfView.clearLiveZoomScale()
            return
        }

        let shouldCurtain = wasDragging || (pdfView.window != nil && pdfView.bounds.width > 40)
        let onFirstSpread = currentPageIndex == 0 || (pageLayout.isTwoUp && !displaysAsBook && currentPageIndex == 1)
        performStableTransition(in: pdfView, minHoldMilliseconds: 50, installCurtain: shouldCurtain) {
            pdfView.endZoomCurtainKeepingCover()
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = targetScale
            }
            pdfView.layoutDocumentView()
            if isFit && onFirstSpread {
                scrollToTopOfFirstPage(in: pdfView)
                centerDocumentHorizontally(in: pdfView)
            }
        }
    }

    func cancelLiveZoomDrag() {
        liveZoomDragStartFactor = nil
        pdfView?.clearLiveZoomScale()
    }

    func setRelativeZoom(_ scale: Double) {
        if liveZoomDragStartFactor != nil {
            updateLiveZoomDrag(relativeScale: scale)
            return
        }
        guard let pdfView, document != nil else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        if isFittedToPage || baseScaleFactor <= 0.05, let fit = fitPageScale(in: pdfView) {
            baseScaleFactor = fit
        }
        let isFit = abs(scale - 1.0) < 0.0005
        let clamped = isFit ? 1.0 : max(0.25, min(12.0, scale))
        let target: CGFloat
        if isFit {
            isFittedToPage = true
            let fit = fitPageScale(in: pdfView) ?? baseScaleFactor
            baseScaleFactor = fit
            target = fit
        } else {
            isFittedToPage = false
            target = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, baseScaleFactor * CGFloat(clamped)))
        }
        guard abs(pdfView.scaleFactor - target) > 0.0002 else {
            lastReportedRelativeZoom = clamped
            return
        }
        let shouldCurtain = pdfView.window != nil && pdfView.bounds.width > 40
        performStableTransition(in: pdfView, minHoldMilliseconds: 50, installCurtain: shouldCurtain) {
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = target
            }
            pdfView.layoutDocumentView()
        }
        lastReportedRelativeZoom = clamped
    }

    // MARK: Search

    func openSearch() {
        isViewModeMenuOpen = false
        isSearchVisible = true
        searchFocusTrigger &+= 1
    }

    func closeSearch() {
        searchTask?.cancel(); searchTask = nil
        isSearchVisible = false
        searchMatches = []
        currentMatchIndex = 0
        pdfView?.highlightedSelections = nil
        focusPDFViewIfNeeded()
    }

    func updateSearchQuery(_ query: String) {
        searchQuery = query
        searchTask?.cancel(); searchTask = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let document else {
            searchMatches = []
            currentMatchIndex = 0
            pdfView?.highlightedSelections = nil
            return
        }
        let expectedAssetID = assetID
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, self.assetID == expectedAssetID else { return }

            var matches: [PDFSelection] = []
            var cursor: PDFSelection?
            let highlightColor = NSColor(StudioTheme.accentOffline).withAlphaComponent(0.32)
            var chunkStart = CFAbsoluteTimeGetCurrent()

            while matches.count < 1000 {
                guard !Task.isCancelled, self.assetID == expectedAssetID else { return }
                guard let next = document.findString(trimmed, fromSelection: cursor, withOptions: [.caseInsensitive]) else {
                    break
                }
                if let prev = cursor, Self.isSameSelection(prev, next, in: document) { break }
                next.color = highlightColor
                matches.append(next)
                cursor = next
                if CFAbsoluteTimeGetCurrent() - chunkStart >= 0.012 {
                    await Task.yield()
                    chunkStart = CFAbsoluteTimeGetCurrent()
                }
            }
            guard !Task.isCancelled, self.assetID == expectedAssetID, self.searchQuery == query else { return }
            self.searchMatches = matches
            self.currentMatchIndex = 0
            self.pdfView?.highlightedSelections = matches.isEmpty ? nil : matches
            if let first = matches.first {
                self.pdfView?.setCurrentSelection(first, animate: true)
                self.pdfView?.go(to: first)
            } else {
                self.pdfView?.clearSelection()
            }
        }
    }

    func stepSearchMatch(by delta: Int) {
        guard !searchMatches.isEmpty else { return }
        let count = searchMatches.count
        currentMatchIndex = ((currentMatchIndex + delta) % count + count) % count
        let match = searchMatches[currentMatchIndex]
        pdfView?.setCurrentSelection(match, animate: true)
        pdfView?.go(to: match)
    }

    // MARK: Actions & Input Focus

    func copySelectedText() -> Bool {
        guard let selected = pdfView?.currentSelection?.string, !selected.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected, forType: .string)
        return true
    }

    func openInPreview() {
        guard let documentURL else { return }
        NSWorkspace.shared.open(documentURL)
    }

    func printDocument() {
        guard let pdfView, document != nil else { return }
        let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        pdfView.print(with: printInfo, autoRotate: true)
    }

    func isPDFInputFocused() -> Bool {
        if isPageJumpEditing { return true }
        return (pdfView?.window ?? NSApp.keyWindow)?.firstResponder is NSTextView
    }

    static var pageJumpAnimation: Animation? {
        StudioMotion.easeOut(duration: 0.18)
    }

    func setPageJumpEditing(_ editing: Bool) {
        guard isPageJumpEditing != editing else { return }
        withAnimation(Self.pageJumpAnimation) {
            isPageJumpEditing = editing
        }
        if !editing {
            focusPDFViewIfNeeded()
        }
    }

    func focusPDFViewIfNeeded() {
        guard let pdfView, let window = pdfView.window else { return }
        if window.firstResponder !== pdfView {
            window.makeFirstResponder(pdfView)
        }
    }

    /// Snapshot of the current PDF page's live on-screen rectangle (global top-down window coords) and
    /// white-paper image for HeroZoom close. Returns `nil` when zoomed in, rotated, in Two Pages mode,
    /// or scrolled partway off a page so close falls back cleanly to a gentle fade (matching photos).
    func heroCloseSnapshot(
        fallbackCover: NSImage?,
        stageFrame: CGRect?,
        pageSizeFallback: CGSize?
    ) -> (rect: CGRect, image: NSImage)? {
        guard !pageLayout.isTwoUp, !hasRotatedPage, isFittedToPage else { return nil }

        if let pdfView, let document, let page = pdfView.currentPage ?? document.page(at: currentPageIndex) {
            let pageRect = pdfView.convert(page.bounds(for: .cropBox), from: page)
            // If the user scrolled partway down a page in Continuous mode, fade out instead of flying a cropped page.
            guard pageRect.width > 10, pageRect.height > 10,
                  pageRect.minX >= -2, pageRect.maxX <= pdfView.bounds.width + 2,
                  pageRect.minY >= -2, pageRect.maxY <= pdfView.bounds.height + 2 else {
                return nil
            }
            let globalRect: CGRect
            if let content = pdfView.window?.contentView {
                let r = pdfView.convert(pageRect, to: nil)
                globalRect = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
            } else if let stage = stageFrame {
                globalRect = CGRect(
                    x: stage.minX + pageRect.minX,
                    y: stage.minY + (pdfView.bounds.height - pageRect.maxY),
                    width: pageRect.width,
                    height: pageRect.height
                )
            } else {
                return nil
            }
            let pageIdx = document.index(for: page)
            let backing = pdfView.window?.backingScaleFactor ?? 2.0
            let maxPx = min(2200, max(1200, max(globalRect.width, globalRect.height) * backing))

            // Prefer the full-Retina page already rendered in PDFPageCache (0ms RAM hit), then a truly
            // crisp cover (never an 80px micro-thumbnail), then a direct Retina white-paper render.
            let cachedFull: NSImage? = {
                guard let hit = pageCache?.bestPreviewImage(pageIndex: pageIdx, rotation: page.rotation),
                      hit.isFull || CGFloat(max(hit.image.width, hit.image.height)) >= maxPx * 0.85 else {
                    return nil
                }
                return NSImage(cgImage: hit.image, size: NSSize(width: hit.image.width, height: hit.image.height))
            }()
            let crispCover: NSImage? = {
                guard pageIdx == 0, let cover = fallbackCover else { return nil }
                let px: CGFloat
                if let cg = cover.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    px = CGFloat(max(cg.width, cg.height))
                } else {
                    px = max(cover.size.width, cover.size.height)
                }
                return px >= max(1000, maxPx * 0.75) ? cover : nil
            }()
            let image: NSImage? = cachedFull
                ?? crispCover
                ?? Self.renderPageToWhitePaper(page, maxPixelSize: maxPx)
                ?? fallbackCover
            guard let image else { return nil }
            return (globalRect, image)
        }

        // Closing while a slow NAS PDF is still loading: shrink the on-screen cover placeholder back to the card.
        if document == nil, !loadFailed, let stage = stageFrame, let cover = fallbackCover {
            let rect = HeroZoom.pdfFittedRect(in: stage, pageSize: pageSizeFallback ?? cover.size)
            return (rect, cover)
        }
        return nil
    }

    nonisolated static func renderPageToWhitePaper(_ page: PDFPage, maxPixelSize: CGFloat) -> NSImage? {
        PDFPageRenderer.renderImage(page: page, maxPixelSize: maxPixelSize)
    }

    // MARK: Coordinator & Thumbnail Bridges

    fileprivate func handlePageChanged(in pdfView: AssetPDFView) {
        guard let document, let page = pdfView.currentPage else { return }
        let index = document.index(for: page)
        if index != NSNotFound && index >= 0 && index < pageCount {
            if currentPageIndex != index { currentPageIndex = index }
            currentPageSizePoints = Self.rotatedPageSize(for: page)
            pageCache?.updateFocus(
                pageIndex: index,
                targetFullLongEdgePx: computeTargetFullLongEdgePx(in: pdfView)
            )
        }
    }

    private func reportCurrentRelativeZoomIfChanged(in pdfView: AssetPDFView) {
        guard !isProgrammaticZoomUpdate,
              let document,
              pdfView.document === document,
              baseScaleFactor > 0.05 else { return }
        let relative = max(0.5, min(12.0, Double(pdfView.scaleFactor / baseScaleFactor)))
        if abs(relative - lastReportedRelativeZoom) > 0.002 {
            lastReportedRelativeZoom = relative
            onRelativeZoomChanged?(relative)
        }
    }

    func handleScaleChanged(in pdfView: AssetPDFView) {
        guard !isProgrammaticZoomUpdate,
              let document,
              pdfView.document === document else { return }
        if baseScaleFactor <= 0.05, let fit = fitPageScale(in: pdfView) { baseScaleFactor = fit }
        let relative = max(0.5, min(12.0, Double(pdfView.scaleFactor / max(0.05, baseScaleFactor))))
        // Never silently re-enter Fit Page from a manual trackpad pinch near 100% (e.g. 99.4% or 100.8%),
        // or the next layout pass snaps scaleFactor back behind the user's back while the toolbar stays stale.
        isFittedToPage = false
        if abs(relative - lastReportedRelativeZoom) > 0.002 {
            lastReportedRelativeZoom = relative
            onRelativeZoomChanged?(relative)
        }
    }

    fileprivate func handleSelectionChanged(in pdfView: AssetPDFView) {
        let hasText = !(pdfView.currentSelection?.string?.isEmpty ?? true)
        if hasTextSelection != hasText { hasTextSelection = hasText }
    }

    fileprivate func prepareNewlyAttachedDocument(in pdfView: AssetPDFView) {
        isFittedToPage = true
        pendingInitialScrollToTop = true
        isFirstPageReady = false
        if let doc = document {
            if let pageCache {
                pdfView.attachPageCache(pageCache, for: doc)
            } else {
                pdfView.updatePageIndexMap(for: doc)
            }
        }
        pdfView.beginProgrammaticTransition()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        performProgrammaticZoom {
            pdfView.autoScales = false
            if let fit = fitPageScale(in: pdfView) {
                baseScaleFactor = fit
                pdfView.scaleFactor = fit
                pdfView.layoutDocumentView()
                scrollToTopOfFirstPage(in: pdfView)
                centerDocumentHorizontally(in: pdfView)
                pendingInitialScrollToTop = false
            }
        }
        pdfView.layoutSubtreeIfNeeded()
        pdfView.layer?.layoutIfNeeded()
        CATransaction.commit()
        pdfView.endProgrammaticTransition()
        pageCache?.updateFocus(
            pageIndex: currentPageIndex,
            targetFullLongEdgePx: computeTargetFullLongEdgePx(in: pdfView)
        )
        handlePageChanged(in: pdfView)
        scheduleFirstPageReadyCheck(in: pdfView)
    }

    private func scheduleFirstPageReadyCheck(in pdfView: AssetPDFView) {
        firstPageReadyTask?.cancel()
        let expectedID = assetID
        firstPageReadyTask = Task { @MainActor [weak self, weak pdfView] in
            // Wait for PDFKit to materialize & rasterize every visible page's initial tiles
            // (with zero running sublayer animations) before lifting the HeroZoom cover.
            try? await Task.sleep(for: .milliseconds(25))
            var consecutiveReady = 0
            for _ in 0..<30 {
                guard let self, !Task.isCancelled, self.assetID == expectedID else { return }
                if let pdfView, pdfView.areVisiblePageLayersReady(), !pdfView.hasRunningPageAnimations() {
                    consecutiveReady += 1
                    if consecutiveReady >= 2 {
                        self.isFirstPageReady = true
                        return
                    }
                } else {
                    consecutiveReady = 0
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            if let self, !Task.isCancelled, self.assetID == expectedID {
                self.isFirstPageReady = true
            }
        }
    }

    func handleLayoutScaleUpdate(in pdfView: AssetPDFView) {
        guard pdfView.bounds.width > 40, pdfView.bounds.height > 40,
              let fit = fitPageScale(in: pdfView) else { return }
        if CFAbsoluteTimeGetCurrent() < suppressFitScaleUntil {
            if isFittedToPage, let locked = sidebarScaleLockedFactor, locked > 0.05 {
                let ratio = fit / locked
                pdfView.applyLiveSidebarScale(ratio: ratio, anchorAtTop: sidebarScaleAnchorAtTop)
            }
            return
        }
        baseScaleFactor = fit
        if isFittedToPage && abs(pdfView.scaleFactor - fit) > 0.002 {
            pdfView.beginProgrammaticTransition()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = fit
            }
            pdfView.layer?.layoutIfNeeded()
            CATransaction.commit()
            pdfView.endProgrammaticTransition()
        } else if !isFittedToPage {
            reportCurrentRelativeZoomIfChanged(in: pdfView)
        }
        pageCache?.updateFocus(
            pageIndex: currentPageIndex,
            targetFullLongEdgePx: computeTargetFullLongEdgePx(in: pdfView)
        )
        if pendingInitialScrollToTop {
            pendingInitialScrollToTop = false
            pdfView.beginProgrammaticTransition()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollToTopOfFirstPage(in: pdfView)
            centerDocumentHorizontally(in: pdfView)
            pdfView.layer?.layoutIfNeeded()
            CATransaction.commit()
            pdfView.endProgrammaticTransition()
        }
    }

    private func scrollToTopOfFirstPage(in pdfView: AssetPDFView) {
        guard let first = document?.page(at: 0) else { return }
        clearScrollTopInset(in: pdfView)
        if continuousScroll {
            // Preview-style: land at the very top of the document in one synchronous step, so Page 1
            // sits under PDFKit's own small page-break margin with nothing to scroll into above it.
            if let docView = pdfView.documentView {
                let visible = docView.visibleRect
                let topY = docView.isFlipped ? docView.bounds.minY : docView.bounds.maxY - visible.height
                docView.scroll(NSPoint(x: visible.origin.x, y: topY))
            }
        } else {
            if pdfView.currentPage !== first {
                pdfView.go(to: first)
            }
            pdfView.layoutDocumentView()
        }
        currentPageIndex = 0
        currentPageSizePoints = Self.rotatedPageSize(for: first)
    }

    private func firstPageScreenMinX(in pdfView: AssetPDFView) -> CGFloat? {
        guard let first = document?.page(at: 0) else { return nil }
        return pdfView.convert(first.bounds(for: .cropBox), from: first).minX
    }

    /// When zoomed in / Fit Width the document scrolls sideways, and each mode lands on a different
    /// horizontal offset; scroll once so Page 1 keeps the exact screen X it had before the toggle.
    private func keepFirstPageScreenX(_ before: CGFloat?, in pdfView: AssetPDFView) {
        guard let before, let after = firstPageScreenMinX(in: pdfView),
              abs(after - before) > 0.25,
              let scrollView = pdfView.documentView?.enclosingScrollView else { return }
        let clip = scrollView.contentView
        // Convert points, not a size: NSView size conversion drops the sign.
        let dx = clip.convert(NSPoint(x: after, y: 0), from: pdfView).x
            - clip.convert(NSPoint(x: before, y: 0), from: pdfView).x
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x + dx, y: clip.bounds.origin.y))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Continuous Scroll uses no extra top inset (owner chose Apple Preview's behavior). An older
    /// centering inset left a large scrollable blank area above the cover and flashed black on toggle.
    fileprivate func clearScrollTopInset(in pdfView: AssetPDFView) {
        guard let scrollView = pdfView.documentView?.enclosingScrollView else { return }
        if scrollView.automaticallyAdjustsContentInsets { scrollView.automaticallyAdjustsContentInsets = false }
        if scrollView.scrollerStyle != .overlay { scrollView.scrollerStyle = .overlay }
        if !scrollView.autohidesScrollers { scrollView.autohidesScrollers = true }
        let insets = scrollView.contentInsets
        if insets.top != 0 || insets.left != 0 || insets.bottom != 0 || insets.right != 0 {
            scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        }
    }

    fileprivate func shouldApplyExternalZoom(_ zoomScale: Double) -> Bool {
        guard !isDraggingLiveZoom else { return false }
        return abs(zoomScale - lastReportedRelativeZoom) > 0.002
    }

    /// Centers the document horizontally inside `pdfView` after a Single Page ↔ Two Pages layout switch
    /// so neither the 2-page spread nor the returning single page ever gets stuck off-center.
    private func centerDocumentHorizontally(in pdfView: AssetPDFView) {
        guard let docView = pdfView.documentView,
              let scrollView = docView.enclosingScrollView else { return }
        let clip = scrollView.contentView
        let docFrame = docView.frame
        let targetX: CGFloat = docFrame.width <= clip.bounds.width
            ? docFrame.minX + (docFrame.width - clip.bounds.width) * 0.5
            : docFrame.minX + (docFrame.width - clip.bounds.width) * 0.5
        if abs(clip.bounds.origin.x - targetX) > 0.25 {
            clip.scroll(to: NSPoint(x: targetX, y: clip.bounds.origin.y))
            scrollView.reflectScrolledClipView(clip)
        }
    }

    /// Single structural choke point for every discontinuous PDF layout change (rotation, Continuous
    /// Scroll, Single ↔ Two Pages, book mode, sidebar settle, Fit Page / Fit Width):
    /// 1. Runs the mutation inside `CATransaction.setDisableActions(true)`.
    /// 2. Forces BOTH AppKit (`layoutSubtreeIfNeeded`) and Core Animation (`layer?.layoutIfNeeded`)
    ///    layout synchronously while actions are disabled, eliminating PDFKit's 250ms deferred implicit
    ///    bounds/position animations on `PDFPageLayer`'s clipping & shadow sublayers.
    /// 3. Installs/reconciles our app-owned opaque darkroom curtain (`transitionCurtainLayer`) above
    ///    `PDFView` covering every intersecting visible page at read-only `PDFPageLayer` rects.
    /// 4. Schedules generation-gated reconciliation + lift once every visible page has ready tiles
    ///    and zero running animations for two consecutive frames.
    private func performStableTransition(
        in pdfView: AssetPDFView,
        preferredPages: [PDFPage] = [],
        minHoldMilliseconds: Int = 50,
        preferFastRotationReuse: Bool = false,
        installCurtain: Bool = true,
        mutation: () -> Void
    ) {
        pdfView.beginProgrammaticTransition()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mutation()
        pdfView.layoutSubtreeIfNeeded()
        pdfView.layer?.layoutIfNeeded()
        if installCurtain {
            pdfView.installTransitionCurtain(
                preferredPages: preferredPages,
                preferFastRotationReuse: preferFastRotationReuse
            )
        }
        CATransaction.commit()
        pdfView.endProgrammaticTransition()
        if installCurtain {
            pdfView.scheduleDisplayModeCoverRemoval(
                minHoldMilliseconds: minHoldMilliseconds,
                preferredPages: preferredPages,
                preferFastRotationReuse: preferFastRotationReuse
            )
        }
    }

    fileprivate func applyDisplaySettingsIfNeeded() {
        guard let pdfView else { return }
        let anchorIndex = currentPageIndex
        let anchorPage = pdfView.currentPage ?? document?.page(at: anchorIndex)
        let onFirstSpread = anchorIndex == 0 || (pageLayout.isTwoUp && !displaysAsBook && anchorIndex == 1)

        let needsModeChange = pdfView.displayMode != effectivePDFDisplayMode
        let needsBookChange = pdfView.displaysAsBook != displaysAsBook
        guard needsModeChange || needsBookChange else { return }

        let wasTwoUp = (pdfView.displayMode == .twoUp || pdfView.displayMode == .twoUpContinuous)
        let isOnlyContinuousToggle = (wasTwoUp == pageLayout.isTwoUp) && !needsBookChange
        let firstPageXBefore = (isOnlyContinuousToggle && onFirstSpread) ? firstPageScreenMinX(in: pdfView) : nil

        cancelSidebarScaleAnimation()
        cancelLiveZoomDrag()

        performStableTransition(
            in: pdfView,
            preferredPages: anchorPage.map { [$0] } ?? [],
            minHoldMilliseconds: 50
        ) {
            // When shrinking into Two Pages at Fit Page, apply the smaller fit scale BEFORE changing displayMode
            // so the 2-page spread is never transiently wider than the viewport (prevents bottom-left horizontal scroller flash).
            let targetFit = fitPageScale(in: pdfView)
            if !isOnlyContinuousToggle, isFittedToPage, let fit = targetFit, fit < pdfView.scaleFactor - 0.002 {
                baseScaleFactor = fit
                performProgrammaticZoom {
                    pdfView.autoScales = false
                    pdfView.scaleFactor = fit
                }
            }

            if needsModeChange {
                pdfView.displayMode = effectivePDFDisplayMode
            }
            if needsBookChange {
                pdfView.displaysAsBook = displaysAsBook
            }

            refreshBaseScaleIfAutoScaling()
            pdfView.layoutDocumentView()
            if onFirstSpread {
                scrollToTopOfFirstPage(in: pdfView)
                if isOnlyContinuousToggle && !isFittedToPage {
                    keepFirstPageScreenX(firstPageXBefore, in: pdfView)
                } else {
                    centerDocumentHorizontally(in: pdfView)
                }
            } else {
                clearScrollTopInset(in: pdfView)
                if let anchorPage {
                    pdfView.go(to: anchorPage)
                }
                if !isOnlyContinuousToggle || isFittedToPage {
                    centerDocumentHorizontally(in: pdfView)
                }
            }
        }
    }

    fileprivate func refreshBaseScaleIfAutoScaling() {
        guard let pdfView, pdfView.bounds.width > 40, pdfView.bounds.height > 40,
              let fit = fitPageScale(in: pdfView) else { return }
        baseScaleFactor = fit
        if isFittedToPage, abs(pdfView.scaleFactor - fit) > 0.002 {
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = fit
            }
        }
    }

    fileprivate func cachedThumbnail(for pageIndex: Int) -> NSImage? {
        thumbnailCache.object(forKey: thumbnailCacheKey(for: pageIndex))
    }

    func hasCachedThumbnail(for pageIndex: Int) -> Bool {
        cachedThumbnail(for: pageIndex) != nil
    }

    fileprivate func pageAspectRatio(for pageIndex: Int) -> CGFloat {
        let size = Self.rotatedPageSize(for: document?.page(at: pageIndex))
        guard size.width > 1, size.height > 1 else { return 0.77 }
        return max(0.35, min(2.4, size.width / size.height))
    }

    /// Computes whole-page fit scale (like Apple Preview) with balanced darkroom breathing room
    /// around the page (`40pt` vertical so Page 1 sits centered and Page 2 stays cleanly below the
    /// fold at Fit Page; `48pt` horizontal since PDFs omit the folder navigation chevrons).
    private func fitPageScale(in pdfView: AssetPDFView) -> CGFloat? {
        guard pdfView.bounds.width > 40, pdfView.bounds.height > 40,
              let page = pdfView.currentPage ?? document?.page(at: currentPageIndex) ?? document?.page(at: 0) else {
            return nil
        }
        let pageSize = Self.rotatedPageSize(for: page)
        guard pageSize.width > 1, pageSize.height > 1 else { return nil }
        let padH: CGFloat = AssetPDFView.fitPageHorizontalPadding
        let padV: CGFloat = AssetPDFView.fitPageVerticalPadding
        let availW = max(120, pdfView.bounds.width - padH)
        let availH = max(120, pdfView.bounds.height - padV)
        let contentW = pageLayout.isTwoUp ? (pageSize.width * 2 + 32) : pageSize.width
        let scale = min(availW / contentW, availH / pageSize.height)
        guard scale.isFinite, scale > 0.05 else { return nil }
        return max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, scale))
    }

    private func thumbnailCacheKey(for pageIndex: Int) -> NSString {
        let rot = document?.page(at: pageIndex)?.rotation ?? 0
        return "\(assetID ?? ""):\(pageIndex):\(rot)" as NSString
    }

    private func performProgrammaticZoom(_ block: () -> Void) {
        isProgrammaticZoomUpdate = true
        defer { isProgrammaticZoomUpdate = false }
        block()
    }

    // MARK: Static Helpers

    nonisolated static func rotatedPageSize(for page: PDFPage?) -> CGSize {
        PDFPageRenderer.rotatedPageSize(for: page)
    }

    static func trimmedAttribute(_ doc: PDFDocument, key: PDFDocumentAttribute) -> String? {
        let attrs = doc.documentAttributes
        let raw = (attrs?[key] as? String) ?? (attrs?[key.rawValue] as? String)
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    static func flattenOutline(_ root: PDFOutline?, in doc: PDFDocument) -> [PDFOutlineItem] {
        guard let root else { return [] }
        var items: [PDFOutlineItem] = []
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(root)]

        func walk(parent: PDFOutline, depth: Int, prefix: String) {
            guard depth <= 4, items.count < 1500 else { return }
            for idx in 0..<parent.numberOfChildren {
                guard items.count < 1500, let child = parent.child(at: idx) else { continue }
                guard visited.insert(ObjectIdentifier(child)).inserted else { continue }
                let path = prefix.isEmpty ? "\(idx)" : "\(prefix).\(idx)"
                let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let dest = child.destination ?? (child.action as? PDFActionGoTo)?.destination
                let pageIndex: Int? = dest?.page.flatMap { page in
                    let i = doc.index(for: page)
                    return (i != NSNotFound && i >= 0 && i < doc.pageCount) ? i : nil
                }
                if !label.isEmpty {
                    items.append(PDFOutlineItem(id: path, label: label, depth: depth, pageIndex: pageIndex, destination: dest))
                    walk(parent: child, depth: depth + 1, prefix: path)
                } else {
                    walk(parent: child, depth: depth, prefix: path)
                }
            }
        }
        walk(parent: root, depth: 0, prefix: "")
        return items
    }

    private static func isSameSelection(_ a: PDFSelection, _ b: PDFSelection, in doc: PDFDocument) -> Bool {
        guard let pageA = a.pages.first, let pageB = b.pages.first,
              doc.index(for: pageA) == doc.index(for: pageB) else { return false }
        let rA = a.bounds(for: pageA), rB = b.bounds(for: pageB)
        return abs(rA.minX - rB.minX) < 0.5 && abs(rA.minY - rB.minY) < 0.5
            && abs(rA.width - rB.width) < 0.5 && abs(rA.height - rB.height) < 0.5
    }
}

// MARK: - AppKit PDFView Subclass & Representable

@MainActor
final class AssetPDFView: PDFView {
    /// Shared Fit-Page stage padding used by both `PDFReaderController.fitPageScale` and
    /// `HeroZoom.pdfFittedRect` so opening/closing PDFs always land at 0.0px alignment.
    nonisolated static let fitPageHorizontalPadding: CGFloat = 48
    nonisolated static let fitPageVerticalPadding: CGFloat = 40

    var onStepPage: ((Int) -> Bool)?
    var onEscape: (() -> Void)?
    var isSearchOpen: (() -> Bool)?
    var onCloseSearch: (() -> Void)?
    var onLayoutScaleUpdated: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureStudioDark()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureStudioDark()
    }

    private func configureStudioDark() {
        wantsLayer = true
        backgroundColor = NSColor(StudioTheme.bgDarkroom)
        displayDirection = .vertical
        displaysPageBreaks = true
        pageBreakMargins = Self.pageBreakMargins(for: displayMode)
        interpolationQuality = .high
        autoScales = false
        minScaleFactor = 0.05
        maxScaleFactor = 20.0
    }

    // MARK: Thread-Safe Background Cache Bridge & Fast Single-Pass Drawing

    private struct DrawCacheState: @unchecked Sendable {
        var pageCache: PDFPageCache?
        var pageIndices: [ObjectIdentifier: Int] = [:]
        var cachedDrawCount: Int = 0
        var vectorDrawCount: Int = 0
        var cachedStripDrawCount: Int = 0
    }

    nonisolated private let drawStateLock = OSAllocatedUnfairLock<DrawCacheState>(initialState: DrawCacheState())

    func attachPageCache(_ cache: PDFPageCache, for document: PDFDocument) {
        var map: [ObjectIdentifier: Int] = [:]
        map.reserveCapacity(document.pageCount)
        for i in 0..<document.pageCount {
            if let page = document.page(at: i) {
                map[ObjectIdentifier(page)] = i
            }
        }
        let immutableMap = map
        drawStateLock.withLock { state in
            state.pageCache = cache
            state.pageIndices = immutableMap
            state.cachedDrawCount = 0
            state.vectorDrawCount = 0
            state.cachedStripDrawCount = 0
        }
        if let clip = documentView?.enclosingScrollView?.contentView {
            observeClipBounds(clip)
        }
    }

    func updatePageIndexMap(for document: PDFDocument) {
        var map: [ObjectIdentifier: Int] = [:]
        map.reserveCapacity(document.pageCount)
        for i in 0..<document.pageCount {
            if let page = document.page(at: i) {
                map[ObjectIdentifier(page)] = i
            }
        }
        let immutableMap = map
        drawStateLock.withLock { state in
            state.pageIndices = immutableMap
        }
    }

    func detachPageCache() {
        drawStateLock.withLock { state in
            state.pageCache = nil
            state.pageIndices.removeAll(keepingCapacity: false)
        }
    }

    /// Read-only draw path counters for offline verification tests.
    var drawCountersForTesting: (cached: Int, vector: Int, cachedStrips: Int) {
        drawStateLock.withLock { ($0.cachedDrawCount, $0.vectorDrawCount, $0.cachedStripDrawCount) }
    }

    /// Fast single-pass tile drawing + clamp-to-edge padding inside Apple's public `PDFView.draw(_:to:)`:
    /// 1. Printing always uses native live vector `page.draw`.
    /// 2. At normal reading scales (where `PDFPageCache` holds a Display P3 bitmap with native pixel
    ///    density in BOTH dimensions and no interactive form annotations), blits the pre-rendered page
    ///    in <1ms (~16x faster) and draws pre-sliced 1px edge strips into PDFKit's hidden 2px white
    ///    tile padding (zero redundant `page.draw` calls).
    /// 3. When zoomed in past cached density (or on interactive forms / cold pages), runs a single live
    ///    vector `page.draw` for razor-sharp text and applies cached 1px edge strips (~3.5x faster),
    ///    falling back to an on-demand 1px edge sample only while Page 0 is still cold.
    nonisolated override func draw(_ page: PDFPage, to context: CGContext) {
        if Thread.isMainThread {
            let isPrinting = MainActor.assumeIsolated { NSPrintOperation.current != nil }
            if isPrinting {
                page.draw(with: .cropBox, to: context)
                return
            }
        }

        let t = context.ctm
        guard abs(t.b) < 1e-4, abs(t.c) < 1e-4, t.a > 0.05, t.d > 0.05 else {
            page.draw(with: .cropBox, to: context)
            return
        }

        let effSize = PDFPageRenderer.rotatedPageSize(for: page)
        guard effSize.width > 1, effSize.height > 1 else {
            page.draw(with: .cropBox, to: context)
            return
        }

        let pagePxW = effSize.width * t.a
        let pagePxH = effSize.height * t.d
        let clipPx = context.boundingBoxOfClipPath.applying(t)
        let inv = t.inverted()
        let rotation = ((page.rotation % 360) + 360) % 360

        let pageKey = ObjectIdentifier(page)
        let (cache, pageIndex) = drawStateLock.withLock { ($0.pageCache, $0.pageIndices[pageKey]) }
        let lookup = pageIndex.flatMap {
            cache?.lookupForDraw(
                pageIndex: $0,
                rotation: rotation,
                requiredPixelWidth: pagePxW,
                requiredPixelHeight: pagePxH
            )
        }

        if let cachedImage = lookup?.image {
            context.saveGState()
            context.interpolationQuality = .high
            context.draw(cachedImage, in: CGRect(origin: .zero, size: effSize))
            context.restoreGState()
            drawStateLock.withLock { $0.cachedDrawCount &+= 1 }
            if let strips = lookup?.strips {
                Self.drawCachedEdgeStrips(
                    strips, into: context, inv: inv, tx: t.tx, ty: t.ty,
                    pagePxW: pagePxW, pagePxH: pagePxH, clipPx: clipPx
                )
                drawStateLock.withLock { $0.cachedStripDrawCount &+= 1 }
            }
            return
        }

        // Sharp live vector path (zoomed in close, interactive annotations, or cold page).
        page.draw(with: .cropBox, to: context)
        drawStateLock.withLock { $0.vectorDrawCount &+= 1 }

        if let strips = lookup?.strips {
            Self.drawCachedEdgeStrips(
                strips, into: context, inv: inv, tx: t.tx, ty: t.ty,
                pagePxW: pagePxW, pagePxH: pagePxH, clipPx: clipPx
            )
            drawStateLock.withLock { $0.cachedStripDrawCount &+= 1 }
            return
        }

        // Cold-cache fallback (before background worker finishes the very first page).
        Self.drawColdEdgePadding(
            for: page, into: context, t: t, inv: inv,
            pagePxW: pagePxW, pagePxH: pagePxH, clipPx: clipPx
        )
    }

    nonisolated private static func drawCachedEdgeStrips(
        _ strips: PDFPageEdgeStrips,
        into context: CGContext,
        inv: CGAffineTransform,
        tx: CGFloat,
        ty: CGFloat,
        pagePxW: CGFloat,
        pagePxH: CGFloat,
        clipPx: CGRect
    ) {
        let pageLeft = tx
        let pageRight = tx + pagePxW
        let pageBot = ty
        let pageTop = ty + pagePxH

        let touchLeft = pageLeft >= clipPx.minX - 2 && pageLeft <= clipPx.maxX + 2
        let touchRight = pageRight >= clipPx.minX - 2 && pageRight <= clipPx.maxX + 2
        let touchBot = pageBot >= clipPx.minY - 2 && pageBot <= clipPx.maxY + 2
        let touchTop = pageTop >= clipPx.minY - 2 && pageTop <= clipPx.maxY + 2
        guard touchLeft || touchRight || touchBot || touchTop else { return }

        context.saveGState()
        context.concatenate(inv)
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        if touchLeft {
            context.draw(strips.left, in: CGRect(x: pageLeft - 2.0, y: pageBot, width: 2.0, height: pagePxH))
        }
        if touchRight {
            context.draw(strips.right, in: CGRect(x: pageRight, y: pageBot, width: 2.0, height: pagePxH))
        }
        if touchBot {
            context.draw(strips.bottom, in: CGRect(x: pageLeft - 2.0, y: pageBot - 2.0, width: pagePxW + 4.0, height: 2.0))
        }
        if touchTop {
            context.draw(strips.top, in: CGRect(x: pageLeft - 2.0, y: pageTop, width: pagePxW + 4.0, height: 2.0))
        }
        context.restoreGState()
    }

    nonisolated private static func drawColdEdgePadding(
        for page: PDFPage,
        into context: CGContext,
        t: CGAffineTransform,
        inv: CGAffineTransform,
        pagePxW: CGFloat,
        pagePxH: CGFloat,
        clipPx: CGRect
    ) {
        let cs = PDFPageRenderer.colorSpace

        // Left & right hidden tile padding (extends 2px vertically at top/bottom to cover corners too).
        let yStart = max(0.0, floor(clipPx.minY - t.ty))
        let yEnd = min(ceil(pagePxH), ceil(clipPx.maxY - t.ty))
        let stripH = Int(yEnd - yStart)
        if stripH >= 1 && stripH <= 2400 {
            let pageLeftInTile = t.tx
            let pageRightInTile = t.tx + pagePxW
            for isRight in [false, true] {
                let edgeInTile = isRight ? pageRightInTile : pageLeftInTile
                if edgeInTile < clipPx.minX - 2 || edgeInTile > clipPx.maxX + 2 { continue }
                guard let b = CGContext(
                    data: nil, width: 1, height: stripH, bitsPerComponent: 8, bytesPerRow: 4,
                    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { continue }
                b.setFillColor(
                    CGColor(colorSpace: cs, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
                )
                b.fill(CGRect(x: 0, y: 0, width: 1, height: stripH))
                b.interpolationQuality = .high
                b.setShouldAntialias(true)
                let samplePxX = isRight ? max(0.0, floor(pagePxW) - 1.0) : 0.0
                b.translateBy(x: -samplePxX, y: -yStart)
                b.scaleBy(x: t.a, y: t.d)
                page.draw(with: .cropBox, to: b)
                guard let stripImg = b.makeImage() else { continue }

                context.saveGState()
                context.concatenate(inv)
                context.interpolationQuality = .none
                context.setShouldAntialias(false)
                let padRect = isRight
                    ? CGRect(x: pageRightInTile, y: t.ty + yStart, width: 2.0, height: CGFloat(stripH))
                    : CGRect(x: pageLeftInTile - 2.0, y: t.ty + yStart, width: 2.0, height: CGFloat(stripH))
                context.draw(stripImg, in: padRect)
                context.restoreGState()
            }
        }

        // Bottom & top hidden tile padding.
        let xStart = max(0.0, floor(clipPx.minX - t.tx))
        let xEnd = min(ceil(pagePxW), ceil(clipPx.maxX - t.tx))
        let stripW = Int(xEnd - xStart)
        if stripW >= 1 && stripW <= 2400 {
            let pageBotInTile = t.ty
            let pageTopInTile = t.ty + pagePxH
            for isTop in [false, true] {
                let edgeInTile = isTop ? pageTopInTile : pageBotInTile
                if edgeInTile < clipPx.minY - 2 || edgeInTile > clipPx.maxY + 2 { continue }
                guard let b = CGContext(
                    data: nil, width: stripW, height: 1, bitsPerComponent: 8, bytesPerRow: stripW * 4,
                    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { continue }
                b.setFillColor(
                    CGColor(colorSpace: cs, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
                )
                b.fill(CGRect(x: 0, y: 0, width: stripW, height: 1))
                b.interpolationQuality = .high
                b.setShouldAntialias(true)
                let samplePxY = isTop ? max(0.0, floor(pagePxH) - 1.0) : 0.0
                b.translateBy(x: -xStart, y: -samplePxY)
                b.scaleBy(x: t.a, y: t.d)
                page.draw(with: .cropBox, to: b)
                guard let stripImg = b.makeImage() else { continue }

                context.saveGState()
                context.concatenate(inv)
                context.interpolationQuality = .none
                context.setShouldAntialias(false)
                let padLeft = xStart == 0 ? (t.tx - 2.0) : (t.tx + xStart)
                let padWidth = CGFloat(stripW) + (xStart == 0 ? 2.0 : 0.0) + (xEnd >= ceil(pagePxW) ? 2.0 : 0.0)
                let padRect = isTop
                    ? CGRect(x: padLeft, y: pageTopInTile, width: padWidth, height: 2.0)
                    : CGRect(x: padLeft, y: pageBotInTile - 2.0, width: padWidth, height: 2.0)
                context.draw(stripImg, in: padRect)
                context.restoreGState()
            }
        }
    }

    // MARK: App-Owned Opaque Darkroom Transition Curtain
    //
    // Discontinuous PDFView changes (rotation, displayMode, scale commits, sidebar settle) make PDFKit
    // invalidate & re-rasterize `PDFPageLayerTile`s asynchronously on `PDFTilePool`, exposing white
    // paper (`z = -900`) and 1,026px white tile surrounds. Rather than parenting covers inside PDFKit's
    // private `PDFPageLayer` tree, `AssetPDFView` owns ONE opaque darkroom curtain mounted directly on
    // its own root layer (`z = 1000`, `frame = bounds`). Each visible page's Display P3 bitmap is placed
    // at its read-only settled `PDFPageLayer` rect (after forcing `layer?.layoutIfNeeded()` with
    // actions disabled), reconciled across frames for all intersecting pages (1–6), and lifted only
    // once every visible page has ready tiles and zero running animations for two consecutive frames.

    private struct CachedPageSnapshot {
        let image: CGImage
        let rotation: Int
    }

    private struct CurtainPageEntry {
        let pageIndex: Int
        let layer: CALayer
        let alignedToPageLayer: Bool
    }

    private struct SidebarCurtainItem {
        let pageIndex: Int
        let layer: CALayer
        let baseRect: CGRect
    }

    private var transitionCurtainLayer: CALayer?
    private var curtainPageEntries: [Int: CurtainPageEntry] = [:]
    private var transitionCoverTask: Task<Void, Never>?
    private var transitionGeneration: UInt64 = 0
    private(set) var isShowingTransitionCover: Bool = false

    /// Live GPU scale ratio applied to curtain page artwork while the PDF sidebar slides open/closed.
    private(set) var liveSidebarScaleRatio: CGFloat = 1.0
    private var sidebarCurtainItems: [SidebarCurtainItem] = []
    private var sidebarStartPivot: CGPoint = .zero
    private var isSidebarCurtainActive: Bool = false
    /// Live GPU scale ratio applied to curtain page artwork while dragging the zoom slider.
    private(set) var liveZoomScaleRatio: CGFloat = 1.0
    private var zoomCurtainItems: [SidebarCurtainItem] = []
    private var zoomStartPivot: CGPoint = .zero
    private var zoomDocLeftBaseX: CGFloat = 0
    private var zoomDocRightBaseX: CGFloat = 0
    private var zoomDocTopBaseY: CGFloat = 0
    private var zoomDocBottomBaseY: CGFloat = 0
    private(set) var isLiveZoomCurtainActive: Bool = false
    private var savedHasHorizontalScroller: Bool?
    private var programmaticTransitionDepth: Int = 0

    /// Non-interactive live scroll fallback layer (`z = 900`, below `transitionCurtainLayer` at 1000)
    /// that glides pre-rendered page artwork in lockstep with scrolling whenever a fast jump exposes
    /// a page whose native PDFKit tiles haven't populated yet, peeling off milliseconds later once ready.
    private var scrollPreviewLayer: CALayer?
    private var scrollPreviewEntries: [Int: CALayer] = [:]
    private var scrollPreviewPollTask: Task<Void, Never>?
    private var lastScrollFocusPage: Int = 0
    var activeScrollPreviewPageIndices: Set<Int> { Set(scrollPreviewEntries.keys) }

    func beginProgrammaticTransition() {
        programmaticTransitionDepth += 1
    }

    func endProgrammaticTransition() {
        programmaticTransitionDepth = max(0, programmaticTransitionDepth - 1)
    }

    /// Bounded Display P3 page snapshot cache (up to 16 pages) so toggles, sidebar slides, and rapid
    /// rotations reuse artwork in <1ms (0ms with GPU rotation transform on consecutive Rotate clicks).
    private var cachedPageSnapshots: [ObjectIdentifier: CachedPageSnapshot] = [:]
    private var cachedSnapshotOrder: [ObjectIdentifier] = []
    private weak var cachedSnapshotDocument: PDFDocument?

    /// Test-inspection hooks for `TestMain` (read-only).
    private(set) var transitionCoverSnapshot: CGImage?
    var curtainLayerForTesting: CALayer? { transitionCurtainLayer }
    var transitionCoverFrames: [CGRect] {
        curtainPageEntries.keys.sorted().compactMap { key in
            guard let entry = curtainPageEntries[key], entry.layer.superlayer != nil else { return nil }
            return entry.layer.frame
        }
    }
    /// True when the opaque full-viewport curtain is mounted directly on `AssetPDFView.layer` (never
    /// parented inside PDFKit's private `PDFPageLayer` tree) and covers `bounds`.
    var isCurtainOpaqueViewportCovering: Bool {
        guard isShowingTransitionCover,
              let root = layer,
              let curtain = transitionCurtainLayer,
              curtain.superlayer === root,
              !curtain.isHidden else { return false }
        return abs(curtain.frame.width - bounds.width) <= 0.5
            && abs(curtain.frame.height - bounds.height) <= 0.5
    }
    /// True when every active curtain page layer matched a read-only settled `PDFPageLayer` rect (0.00pt delta).
    var allCurtainPagesAlignedToPageLayers: Bool {
        !curtainPageEntries.isEmpty && curtainPageEntries.values.allSatisfy(\.alignedToPageLayer)
    }

    private func ensureTransitionCurtainLayer() -> CALayer? {
        guard let root = layer else { return nil }
        if let existing = transitionCurtainLayer {
            if existing.superlayer !== root { root.addSublayer(existing) }
            return existing
        }
        let curtain = CALayer()
        curtain.zPosition = 1000
        curtain.masksToBounds = true
        curtain.backgroundColor = NSColor(StudioTheme.bgDarkroom).cgColor
        curtain.isHidden = true
        curtain.frame = bounds
        curtain.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "hidden": NSNull(), "opacity": NSNull(), "backgroundColor": NSNull(),
            "sublayers": NSNull(), "transform": NSNull()
        ]
        root.addSublayer(curtain)
        transitionCurtainLayer = curtain
        return curtain
    }

    private func makeCurtainPageLayer() -> CALayer {
        let l = CALayer()
        l.masksToBounds = true
        l.contentsGravity = .resize
        l.minificationFilter = .trilinear
        l.magnificationFilter = .linear
        l.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        l.actions = [
            "contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "frame": NSNull(), "hidden": NSNull(), "opacity": NSNull(),
            "transform": NSNull()
        ]
        return l
    }

    /// Cached ObjC class pointers for zero-allocation 120fps layer inspection (~5x faster than `String(describing:)`).
    private static let pdfPageLayerClass: AnyClass? = NSClassFromString("PDFPageLayer")
    private static let pdfPageLayerTileClass: AnyClass? = NSClassFromString("PDFPageLayerTile")

    @inline(__always)
    private static func isPDFPageLayer(_ layer: CALayer) -> Bool {
        if let cls = pdfPageLayerClass { return layer.isKind(of: cls) }
        return String(describing: type(of: layer)) == "PDFPageLayer"
    }

    @inline(__always)
    private static func isPDFTileLayer(_ layer: CALayer) -> Bool {
        if let cls = pdfPageLayerTileClass { return layer.isKind(of: cls) }
        return String(describing: type(of: layer)).contains("Tile")
    }

    /// Read-only discovery of PDFKit's `PDFPageLayer`s (never mutates or adds sublayers to them).
    private func findPDFPageLayers() -> [CALayer] {
        guard let root = layer else { return [] }
        let curtain = transitionCurtainLayer
        let scrollHost = scrollPreviewLayer
        var out: [CALayer] = []
        out.reserveCapacity(8)
        func walk(_ l: CALayer) {
            if l === curtain || l === scrollHost { return }
            if Self.isPDFPageLayer(l) {
                out.append(l)
                return
            }
            if let subs = l.sublayers {
                for sub in subs { walk(sub) }
            }
        }
        walk(root)
        return out
    }

    private func matchingPageLayer(for pageRect: CGRect, in pageLayers: [CALayer]) -> (layer: CALayer, rect: CGRect)? {
        guard let root = layer else { return nil }
        var best: (CALayer, CGRect)?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for candidate in pageLayers {
            let f = root.convert(candidate.bounds, from: candidate)
            let dist = abs(f.minX - pageRect.minX) + abs(f.minY - pageRect.minY)
                + abs(f.width - pageRect.width) + abs(f.height - pageRect.height)
            if dist < 4.0 && dist < bestDist {
                bestDist = dist
                best = (candidate, f)
            }
        }
        return best
    }

    /// Collects every page whose rect intersects the viewport (plus `neighborPadding` extra pages around
    /// the visible index range when pre-capturing for a sidebar slide so incoming pages never flash white).
    private func collectIntersectingPages(
        preferredPages: [PDFPage] = [],
        neighborPadding: Int = 0
    ) -> [(index: Int, page: PDFPage, approxRect: CGRect)] {
        guard let doc = document, doc.pageCount > 0 else { return [] }
        let searchBounds = neighborPadding > 0
            ? bounds.insetBy(dx: -bounds.width * 0.6, dy: -bounds.height * 0.8)
            : bounds.insetBy(dx: -2, dy: -2)

        var seedIndices = Set<Int>()
        for page in visiblePages {
            let idx = doc.index(for: page)
            if idx != NSNotFound && idx >= 0 && idx < doc.pageCount { seedIndices.insert(idx) }
        }
        for page in preferredPages {
            let idx = doc.index(for: page)
            if idx != NSNotFound && idx >= 0 && idx < doc.pageCount { seedIndices.insert(idx) }
        }
        if seedIndices.isEmpty, let cur = currentPage {
            let idx = doc.index(for: cur)
            if idx != NSNotFound && idx >= 0 && idx < doc.pageCount { seedIndices.insert(idx) }
        }
        guard let minSeed = seedIndices.min(), let maxSeed = seedIndices.max() else { return [] }

        let scanMargin = max(2, neighborPadding)
        let lo = max(0, minSeed - scanMargin)
        let hi = min(doc.pageCount - 1, maxSeed + scanMargin)
        var results: [(Int, PDFPage, CGRect)] = []
        for idx in lo...hi {
            guard let page = doc.page(at: idx) else { continue }
            let rect = convert(page.bounds(for: .cropBox), from: page)
            guard rect.width > 2, rect.height > 2 else { continue }
            if rect.intersects(searchBounds) || (neighborPadding > 0 && idx >= max(0, minSeed - neighborPadding) && idx <= min(doc.pageCount - 1, maxSeed + neighborPadding)) {
                results.append((idx, page, rect))
            }
        }
        return results
    }

    private func curtainBitmap(
        for page: PDFPage,
        targetPixelWidth: Int,
        targetPixelHeight: Int,
        preferFastRotationReuse: Bool
    ) -> (image: CGImage, rotationDelta: Int)? {
        if cachedSnapshotDocument !== document {
            cachedPageSnapshots.removeAll(keepingCapacity: false)
            cachedSnapshotOrder.removeAll(keepingCapacity: false)
            cachedSnapshotDocument = document
        }
        let key = ObjectIdentifier(page)
        let currentRot = ((page.rotation % 360) + 360) % 360
        let targetMax = max(1, min(2400, max(targetPixelWidth, targetPixelHeight)))

        // 0ms fast path #1: reuse full-res image already rendered by the isolated background page cache
        // (eliminates ~55ms synchronous main-thread renders on zoom-slider grab & sidebar toggles).
        let (bgCache, pageIdx) = drawStateLock.withLock { ($0.pageCache, $0.pageIndices[key]) }
        if let bgCache, let pageIdx,
           let bgHit = bgCache.bestPreviewImage(pageIndex: pageIdx, rotation: currentRot) {
            let bgMax = max(bgHit.image.width, bgHit.image.height)
            if bgHit.isFull && bgMax >= Int(Double(targetMax) * 0.72) {
                return (bgHit.image, 0)
            }
        }

        if let cached = cachedPageSnapshots[key] {
            let delta = ((currentRot - cached.rotation) % 360 + 360) % 360
            let effW = (delta == 90 || delta == 270) ? cached.image.height : cached.image.width
            let effH = (delta == 90 || delta == 270) ? cached.image.width : cached.image.height
            if delta == 0 {
                let cachedMax = max(effW, effH)
                // Require an exact-resolution match (±2px) so zoom releases never stretch an older-scale
                // curtain bitmap across a scale change while same-scale toggles still hit RAM in 0ms.
                if abs(cachedMax - targetMax) <= 2 {
                    return (cached.image, 0)
                }
            } else if preferFastRotationReuse {
                let targetMin = max(1, min(targetPixelWidth, targetPixelHeight))
                if min(effW, effH) >= Int(Double(targetMin) * 0.55) {
                    return (cached.image, delta)
                }
            }
        }

        guard let img = PDFPageRenderer.renderCGImage(
            page: page,
            pixelWidth: targetPixelWidth,
            pixelHeight: targetPixelHeight
        ) else { return nil }

        cachedPageSnapshots[key] = CachedPageSnapshot(image: img, rotation: currentRot)
        cachedSnapshotOrder.removeAll { $0 == key }
        cachedSnapshotOrder.append(key)
        while cachedSnapshotOrder.count > 16 {
            let evicted = cachedSnapshotOrder.removeFirst()
            if evicted != key { cachedPageSnapshots.removeValue(forKey: evicted) }
        }
        return (img, 0)
    }

    private func configureCurtainPageLayer(
        _ pageLayer: CALayer,
        image: CGImage,
        rotationDelta: Int,
        rect: CGRect,
        backing: CGFloat,
        isFlipped: Bool
    ) {
        pageLayer.contentsScale = backing
        pageLayer.contents = image
        pageLayer.position = CGPoint(x: rect.midX, y: rect.midY)
        if rotationDelta == 90 || rotationDelta == 270 {
            pageLayer.bounds = CGRect(x: 0, y: 0, width: rect.height, height: rect.width)
        } else {
            pageLayer.bounds = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
        }
        if rotationDelta == 0 {
            pageLayer.transform = CATransform3DIdentity
        } else {
            let sign: CGFloat = isFlipped ? 1.0 : -1.0
            let angle = sign * CGFloat(rotationDelta) * .pi / 180.0
            pageLayer.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        }
    }

    /// Installs or reconciles the opaque darkroom curtain to cover EVERY intersecting visible page at
    /// its read-only settled `PDFPageLayer` rect (0.00px alignment, zero private-layer parenting).
    func installTransitionCurtain(
        preferredPages: [PDFPage] = [],
        preferFastRotationReuse: Bool = false
    ) {
        guard bounds.width > 10, bounds.height > 10,
              let curtain = ensureTransitionCurtainLayer() else { return }
        clearScrollPreviews()
        let targets = collectIntersectingPages(preferredPages: preferredPages, neighborPadding: 0)
        guard !targets.isEmpty else { return }

        let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pageLayers = findPDFPageLayers()
        let isFlipped = curtain.isGeometryFlipped

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtain.frame = bounds
        var nextEntries: [Int: CurtainPageEntry] = [:]
        var firstSnapshot: CGImage?

        for target in targets {
            let matched = matchingPageLayer(for: target.approxRect, in: pageLayers)
            let rect = matched?.rect ?? target.approxRect
            let aligned = matched != nil
            guard rect.width > 2, rect.height > 2 else { continue }

            let pw = max(1, Int((rect.width * backing).rounded()))
            let ph = max(1, Int((rect.height * backing).rounded()))
            guard let snap = curtainBitmap(
                for: target.page,
                targetPixelWidth: pw,
                targetPixelHeight: ph,
                preferFastRotationReuse: preferFastRotationReuse
            ) else { continue }

            let sublayer = curtainPageEntries[target.index]?.layer ?? makeCurtainPageLayer()
            if sublayer.superlayer !== curtain { curtain.addSublayer(sublayer) }
            configureCurtainPageLayer(
                sublayer,
                image: snap.image,
                rotationDelta: snap.rotationDelta,
                rect: rect,
                backing: backing,
                isFlipped: isFlipped
            )
            nextEntries[target.index] = CurtainPageEntry(
                pageIndex: target.index,
                layer: sublayer,
                alignedToPageLayer: aligned
            )
            if firstSnapshot == nil { firstSnapshot = snap.image }
        }

        guard !nextEntries.isEmpty else {
            CATransaction.commit()
            return
        }

        for (oldIdx, oldEntry) in curtainPageEntries where nextEntries[oldIdx] == nil {
            oldEntry.layer.contents = nil
            oldEntry.layer.removeFromSuperlayer()
        }
        curtainPageEntries = nextEntries
        curtain.isHidden = false
        CATransaction.commit()

        transitionCoverSnapshot = firstSnapshot
        isShowingTransitionCover = true
    }

    // MARK: Sidebar Slide Curtain (Smooth GPU scaling without PDFKit tile-edge bleed or white strips)

    func beginSidebarCurtain(anchorAtTop: Bool) {
        guard bounds.width > 10, bounds.height > 10,
              let curtain = ensureTransitionCurtainLayer() else { return }

        let targets = collectIntersectingPages(preferredPages: [], neighborPadding: 2)
        guard !targets.isEmpty else { return }

        let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pageLayers = findPDFPageLayers()
        let isFlipped = curtain.isGeometryFlipped
        let pivot = CGPoint(x: bounds.width * 0.5, y: anchorAtTop ? bounds.height : bounds.height * 0.5)

        let bgCache = drawStateLock.withLock { $0.pageCache }
        var rendered: [(index: Int, rect: CGRect, aligned: Bool, image: CGImage, rotationDelta: Int)] = []
        for target in targets {
            let matched = matchingPageLayer(for: target.approxRect, in: pageLayers)
            let rect = matched?.rect ?? target.approxRect
            guard rect.width > 2, rect.height > 2 else { continue }
            let isOnScreen = rect.intersects(bounds.insetBy(dx: -2, dy: -2))
            let rot = ((target.page.rotation % 360) + 360) % 360
            if !isOnScreen {
                if let bg = bgCache?.bestPreviewImage(pageIndex: target.index, rotation: rot) {
                    rendered.append((target.index, rect, matched != nil, bg.image, 0))
                }
                continue
            }
            let pw = max(1, Int((rect.width * backing).rounded()))
            let ph = max(1, Int((rect.height * backing).rounded()))
            guard let snap = curtainBitmap(
                for: target.page,
                targetPixelWidth: pw,
                targetPixelHeight: ph,
                preferFastRotationReuse: false
            ) else { continue }
            rendered.append((target.index, rect, matched != nil, snap.image, snap.rotationDelta))
        }
        guard !rendered.isEmpty else { return }

        transitionCoverTask?.cancel()
        transitionCoverTask = nil
        transitionGeneration &+= 1
        clearScrollPreviews()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtain.frame = bounds
        if let scrollView = documentView?.enclosingScrollView, savedHasHorizontalScroller == nil {
            savedHasHorizontalScroller = scrollView.hasHorizontalScroller
            scrollView.hasHorizontalScroller = false
        }
        var items: [SidebarCurtainItem] = []
        var nextEntries: [Int: CurtainPageEntry] = [:]
        for entry in rendered {
            let sublayer = curtainPageEntries[entry.index]?.layer ?? makeCurtainPageLayer()
            if sublayer.superlayer !== curtain { curtain.addSublayer(sublayer) }
            configureCurtainPageLayer(
                sublayer,
                image: entry.image,
                rotationDelta: entry.rotationDelta,
                rect: entry.rect,
                backing: backing,
                isFlipped: isFlipped
            )
            items.append(SidebarCurtainItem(pageIndex: entry.index, layer: sublayer, baseRect: entry.rect))
            nextEntries[entry.index] = CurtainPageEntry(
                pageIndex: entry.index,
                layer: sublayer,
                alignedToPageLayer: entry.aligned
            )
        }

        for (oldIdx, oldEntry) in curtainPageEntries where nextEntries[oldIdx] == nil {
            oldEntry.layer.contents = nil
            oldEntry.layer.removeFromSuperlayer()
        }
        curtainPageEntries = nextEntries
        sidebarCurtainItems = items
        sidebarStartPivot = pivot
        isSidebarCurtainActive = true
        curtain.isHidden = false
        isShowingTransitionCover = true
        transitionCoverSnapshot = rendered.first?.image
        CATransaction.commit()
    }

    /// Smoothly GPU-scales the curtain's captured page artwork (including ±2 incoming neighbors) on
    /// every frame of the sidebar slide animation without touching `PDFView.scaleFactor` or
    /// `documentView.layer.transform` — eliminating tile stutter, edge brightening, and white strips.
    func applyLiveSidebarScale(ratio: CGFloat, anchorAtTop: Bool) {
        guard ratio.isFinite, ratio > 0.25, ratio < 4.0 else { return }
        if !isSidebarCurtainActive {
            beginSidebarCurtain(anchorAtTop: anchorAtTop)
        }
        guard let curtain = transitionCurtainLayer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtain.frame = bounds
        let livePivot = CGPoint(x: bounds.width * 0.5, y: anchorAtTop ? bounds.height : bounds.height * 0.5)
        for item in sidebarCurtainItems {
            let scaledW = item.baseRect.width * ratio
            let scaledH = item.baseRect.height * ratio
            let dx = (item.baseRect.midX - sidebarStartPivot.x) * ratio
            let dy = (item.baseRect.midY - sidebarStartPivot.y) * ratio
            item.layer.position = CGPoint(x: livePivot.x + dx, y: livePivot.y + dy)
            item.layer.bounds = CGRect(x: 0, y: 0, width: scaledW, height: scaledH)
        }
        liveSidebarScaleRatio = ratio
        CATransaction.commit()
    }

    /// Ends the live sidebar scaling phase while keeping the curtain visible for the atomic settle swap.
    func endSidebarCurtainKeepingCover() {
        if let saved = savedHasHorizontalScroller,
           let scrollView = documentView?.enclosingScrollView {
            scrollView.hasHorizontalScroller = saved
        }
        savedHasHorizontalScroller = nil
        sidebarCurtainItems.removeAll()
        isSidebarCurtainActive = false
        liveSidebarScaleRatio = 1.0
    }

    func clearLiveSidebarScale() {
        let wasActive = isSidebarCurtainActive || liveSidebarScaleRatio != 1.0 || savedHasHorizontalScroller != nil
        guard wasActive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let saved = savedHasHorizontalScroller,
           let scrollView = documentView?.enclosingScrollView {
            scrollView.hasHorizontalScroller = saved
        }
        savedHasHorizontalScroller = nil
        sidebarCurtainItems.removeAll()
        isSidebarCurtainActive = false
        liveSidebarScaleRatio = 1.0
        CATransaction.commit()
        clearDisplayModeCover()
    }

    // MARK: Zoom-Slider Curtain Glide (GPU scale mid-drag, crisp settle on release)

    func beginZoomCurtain() {
        guard bounds.width > 10, bounds.height > 10,
              let curtain = ensureTransitionCurtainLayer() else { return }

        let targets = collectIntersectingPages(preferredPages: [], neighborPadding: 2)
        guard !targets.isEmpty else { return }

        let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pageLayers = findPDFPageLayers()
        let isFlipped = curtain.isGeometryFlipped
        let pivot = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)

        let bgCache = drawStateLock.withLock { $0.pageCache }
        var rendered: [(index: Int, rect: CGRect, aligned: Bool, image: CGImage, rotationDelta: Int)] = []
        for target in targets {
            let matched = matchingPageLayer(for: target.approxRect, in: pageLayers)
            let rect = matched?.rect ?? target.approxRect
            guard rect.width > 2, rect.height > 2 else { continue }
            let isOnScreen = rect.intersects(bounds.insetBy(dx: -2, dy: -2))
            let rot = ((target.page.rotation % 360) + 360) % 360
            if !isOnScreen {
                // Never block the main thread synchronously rendering off-screen neighbors on gesture start;
                // reuse whatever the background cache already warmed (0ms).
                if let bg = bgCache?.bestPreviewImage(pageIndex: target.index, rotation: rot) {
                    rendered.append((target.index, rect, matched != nil, bg.image, 0))
                }
                continue
            }
            let pw = max(1, Int((rect.width * backing).rounded()))
            let ph = max(1, Int((rect.height * backing).rounded()))
            guard let snap = curtainBitmap(
                for: target.page,
                targetPixelWidth: pw,
                targetPixelHeight: ph,
                preferFastRotationReuse: false
            ) else { continue }
            rendered.append((target.index, rect, matched != nil, snap.image, snap.rotationDelta))
        }
        guard !rendered.isEmpty else { return }

        transitionCoverTask?.cancel()
        transitionCoverTask = nil
        transitionGeneration &+= 1
        clearScrollPreviews()

        if let docView = documentView {
            let leftLocal = NSPoint(x: docView.bounds.minX, y: 0)
            let rightLocal = NSPoint(x: docView.bounds.maxX, y: 0)
            let topLocal = NSPoint(x: 0, y: docView.isFlipped ? docView.bounds.minY : docView.bounds.maxY)
            let botLocal = NSPoint(x: 0, y: docView.isFlipped ? docView.bounds.maxY : docView.bounds.minY)
            zoomDocLeftBaseX = convert(leftLocal, from: docView).x
            zoomDocRightBaseX = convert(rightLocal, from: docView).x
            zoomDocTopBaseY = convert(topLocal, from: docView).y
            zoomDocBottomBaseY = convert(botLocal, from: docView).y
        } else {
            zoomDocLeftBaseX = 0
            zoomDocRightBaseX = bounds.width
            zoomDocTopBaseY = bounds.height
            zoomDocBottomBaseY = 0
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtain.frame = bounds
        var items: [SidebarCurtainItem] = []
        var nextEntries: [Int: CurtainPageEntry] = [:]
        for entry in rendered {
            let sublayer = curtainPageEntries[entry.index]?.layer ?? makeCurtainPageLayer()
            if sublayer.superlayer !== curtain { curtain.addSublayer(sublayer) }
            configureCurtainPageLayer(
                sublayer,
                image: entry.image,
                rotationDelta: entry.rotationDelta,
                rect: entry.rect,
                backing: backing,
                isFlipped: isFlipped
            )
            items.append(SidebarCurtainItem(pageIndex: entry.index, layer: sublayer, baseRect: entry.rect))
            nextEntries[entry.index] = CurtainPageEntry(
                pageIndex: entry.index,
                layer: sublayer,
                alignedToPageLayer: entry.aligned
            )
        }
        for (oldIdx, oldEntry) in curtainPageEntries where nextEntries[oldIdx] == nil {
            oldEntry.layer.contents = nil
            oldEntry.layer.removeFromSuperlayer()
        }
        curtainPageEntries = nextEntries
        zoomCurtainItems = items
        zoomStartPivot = pivot
        isLiveZoomCurtainActive = true
        liveZoomScaleRatio = 1.0
        curtain.isHidden = false
        isShowingTransitionCover = true
        transitionCoverSnapshot = rendered.first?.image
        CATransaction.commit()
    }

    /// Scales captured curtain artwork smoothly on the GPU around the viewport center, clamping BOTH
    /// horizontal and vertical document bounds to match PDFKit's settled layout (so zooming out after
    /// panning sideways centers cleanly without a sideways snap, and full 50%–1200% drags stay live).
    func applyLiveZoomScale(ratio: CGFloat) {
        guard ratio.isFinite, ratio > 0.02, ratio < 40.0 else { return }
        if !isLiveZoomCurtainActive {
            beginZoomCurtain()
        }
        guard isLiveZoomCurtainActive, let curtain = transitionCurtainLayer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        curtain.frame = bounds
        let livePivot = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)

        let scaledDocLeftX = livePivot.x + (zoomDocLeftBaseX - zoomStartPivot.x) * ratio
        let scaledDocRightX = livePivot.x + (zoomDocRightBaseX - zoomStartPivot.x) * ratio
        let scaledDocW = scaledDocRightX - scaledDocLeftX
        let clampX: CGFloat
        if scaledDocW <= bounds.width {
            clampX = bounds.width * 0.5 - (scaledDocLeftX + scaledDocRightX) * 0.5
        } else if scaledDocLeftX > 0 {
            clampX = -scaledDocLeftX
        } else if scaledDocRightX < bounds.width {
            clampX = bounds.width - scaledDocRightX
        } else {
            clampX = 0
        }

        let scaledDocTopY = livePivot.y + (zoomDocTopBaseY - zoomStartPivot.y) * ratio
        let scaledDocBottomY = livePivot.y + (zoomDocBottomBaseY - zoomStartPivot.y) * ratio
        let clampY: CGFloat
        if scaledDocTopY < bounds.height {
            clampY = bounds.height - scaledDocTopY
        } else if scaledDocBottomY > 0 {
            clampY = -min(scaledDocBottomY, scaledDocTopY - bounds.height)
        } else {
            clampY = 0
        }

        for item in zoomCurtainItems {
            let scaledW = item.baseRect.width * ratio
            let scaledH = item.baseRect.height * ratio
            let dx = (item.baseRect.midX - zoomStartPivot.x) * ratio + clampX
            let dy = (item.baseRect.midY - zoomStartPivot.y) * ratio + clampY
            item.layer.position = CGPoint(x: livePivot.x + dx, y: livePivot.y + dy)
            item.layer.bounds = CGRect(x: 0, y: 0, width: scaledW, height: scaledH)
        }
        liveZoomScaleRatio = ratio
        CATransaction.commit()
    }

    func endZoomCurtainKeepingCover() {
        zoomCurtainItems.removeAll()
        isLiveZoomCurtainActive = false
        liveZoomScaleRatio = 1.0
    }

    func clearLiveZoomScale() {
        guard isLiveZoomCurtainActive || liveZoomScaleRatio != 1.0 else { return }
        zoomCurtainItems.removeAll()
        isLiveZoomCurtainActive = false
        liveZoomScaleRatio = 1.0
        clearDisplayModeCover()
    }

    // MARK: Generic Animation & Per-Visible-Page Readiness Checks

    /// True if ANY `PDFPageLayer` or descendant inside PDFKit's page subtree currently has running
    /// Core Animation animations (ignoring unrelated scrollbar or curtain layers).
    func hasRunningPageAnimations() -> Bool {
        let pageLayers = findPDFPageLayers()
        func anyAnimating(_ l: CALayer) -> Bool {
            if let keys = l.animationKeys(), !keys.isEmpty { return true }
            for sub in l.sublayers ?? [] {
                if anyAnimating(sub) { return true }
            }
            return false
        }
        return pageLayers.contains { anyAnimating($0) }
    }

    /// True only when EVERY visible intersecting page has a materialized `PDFPageLayer` whose tiles
    /// are all populated (`tileCount > 0 && readyTiles == tileCount`). Prevents an already-ready
    /// neighboring page from lifting the curtain while another visible page is still blank white.
    func areVisiblePageLayersReady(preferredPages: [PDFPage] = []) -> Bool {
        let targets = collectIntersectingPages(preferredPages: preferredPages, neighborPadding: 0)
        guard !targets.isEmpty else { return false }
        let pageLayers = findPDFPageLayers()
        guard !pageLayers.isEmpty else { return false }

        for target in targets {
            guard let matched = matchingPageLayer(for: target.approxRect, in: pageLayers) else {
                return false
            }
            var totalTiles = 0
            var readyTiles = 0
            func walkTiles(_ l: CALayer) {
                if Self.isPDFTileLayer(l) {
                    totalTiles += 1
                    if l.contents != nil { readyTiles += 1 }
                }
                if let subs = l.sublayers {
                    for sub in subs { walkTiles(sub) }
                }
            }
            walkTiles(matched.layer)
            if totalTiles == 0 || readyTiles < totalTiles {
                return false
            }
        }
        return true
    }

    func hasReadyPDFTiles() -> Bool {
        areVisiblePageLayersReady()
    }

    func scheduleDisplayModeCoverRemoval(
        minHoldMilliseconds: Int = 50,
        preferredPages: [PDFPage] = [],
        preferFastRotationReuse: Bool = false
    ) {
        guard isShowingTransitionCover else { return }
        transitionCoverTask?.cancel()
        transitionGeneration &+= 1
        let expectedGen = transitionGeneration
        let minHoldSec = Double(max(40, minHoldMilliseconds)) / 1000.0
        let startTime = CFAbsoluteTimeGetCurrent()

        transitionCoverTask = Task { @MainActor [weak self] in
            var consecutiveReady = 0
            for _ in 0..<38 {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, !Task.isCancelled, self.transitionGeneration == expectedGen else { return }
                guard !self.isSidebarCurtainActive && !self.isLiveZoomCurtainActive else { return }

                // Reconcile visible pages & settled PDFPageLayer rects each frame so late-materialized
                // pages (e.g. pages 3–4 in Two Pages Continuous) are always covered at 0.00px alignment.
                self.installTransitionCurtain(
                    preferredPages: preferredPages,
                    preferFastRotationReuse: preferFastRotationReuse
                )

                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                if elapsed >= minHoldSec,
                   !self.hasRunningPageAnimations(),
                   self.areVisiblePageLayersReady(preferredPages: preferredPages) {
                    consecutiveReady += 1
                    if consecutiveReady >= 2 {
                        self.clearDisplayModeCover()
                        return
                    }
                } else {
                    consecutiveReady = 0
                }
            }
            if let self, !Task.isCancelled, self.transitionGeneration == expectedGen {
                self.clearDisplayModeCover()
            }
        }
    }

    func clearDisplayModeCover() {
        transitionCoverTask?.cancel()
        transitionCoverTask = nil
        transitionGeneration &+= 1
        guard isShowingTransitionCover || !curtainPageEntries.isEmpty || transitionCoverSnapshot != nil else { return }
        isShowingTransitionCover = false
        transitionCoverSnapshot = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        transitionCurtainLayer?.isHidden = true
        for entry in curtainPageEntries.values {
            entry.layer.contents = nil
            entry.layer.removeFromSuperlayer()
        }
        curtainPageEntries.removeAll()
        CATransaction.commit()
    }

    // MARK: Live Scroll Page Previews (Zero-Blank Fast Scroll Protection)

    private func ensureScrollPreviewLayer() -> CALayer? {
        guard let root = layer else { return nil }
        if let existing = scrollPreviewLayer {
            if existing.superlayer !== root { root.addSublayer(existing) }
            return existing
        }
        let host = CALayer()
        host.zPosition = 900
        host.masksToBounds = true
        host.backgroundColor = nil
        host.frame = bounds
        host.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "hidden": NSNull(), "opacity": NSNull(), "sublayers": NSNull()
        ]
        root.addSublayer(host)
        scrollPreviewLayer = host
        return host
    }

    private func isPageLayerTilesReady(_ pageLayer: CALayer) -> Bool {
        var totalTiles = 0
        var readyTiles = 0
        func walk(_ l: CALayer) {
            if Self.isPDFTileLayer(l) {
                totalTiles += 1
                if l.contents != nil { readyTiles += 1 }
            }
            if let subs = l.sublayers {
                for sub in subs { walk(sub) }
            }
        }
        walk(pageLayer)
        return totalTiles > 0 && readyTiles >= totalTiles
    }

    /// Synchronously places or repositions lightweight pre-rendered page artwork over any visible
    /// page whose native PDFKit tiles are not yet populated, gliding in lockstep with every scroll
    /// frame and peeling off milliseconds later once native tiles finish.
    /// Steady-state ready frames perform ZERO CATransactions and ZERO heap-allocating reflections.
    func syncScrollPreviews() {
        guard bounds.width > 10, bounds.height > 10,
              !isShowingTransitionCover,
              let doc = document else {
            if !scrollPreviewEntries.isEmpty { clearScrollPreviews() }
            return
        }

        let cache = drawStateLock.withLock { $0.pageCache }
        // Fast path on 120fps scroll ticks: use PDFKit's already-computed `visiblePages` directly
        // instead of scanning neighbor indices on every pixel scrolled.
        let visible = visiblePages
        var targets: [(index: Int, page: PDFPage, approxRect: CGRect)] = []
        targets.reserveCapacity(max(2, visible.count))
        for page in visible {
            let idx = doc.index(for: page)
            guard idx != NSNotFound && idx >= 0 && idx < doc.pageCount else { continue }
            let rect = convert(page.bounds(for: .cropBox), from: page)
            guard rect.width > 2, rect.height > 2 else { continue }
            targets.append((idx, page, rect))
        }
        if targets.isEmpty {
            targets = collectIntersectingPages(preferredPages: [], neighborPadding: 0)
        }

        if let firstIdx = targets.first?.index, let cache, firstIdx != lastScrollFocusPage {
            let dir = firstIdx > lastScrollFocusPage ? 1 : -1
            lastScrollFocusPage = firstIdx
            cache.updateFocus(pageIndex: firstIdx, scrollDirection: dir)
        }
        guard !targets.isEmpty, let cache else {
            if !scrollPreviewEntries.isEmpty { clearScrollPreviews() }
            return
        }

        let pageLayers = findPDFPageLayers()
        let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        var needed: [(index: Int, rect: CGRect, image: CGImage)] = []
        var neededIndices = Set<Int>()

        for target in targets {
            let matched = matchingPageLayer(for: target.approxRect, in: pageLayers)
            if let matched, isPageLayerTilesReady(matched.layer) {
                continue
            }
            let rot = ((target.page.rotation % 360) + 360) % 360
            guard let hit = cache.bestPreviewImage(pageIndex: target.index, rotation: rot) else {
                continue
            }
            let rect = matched?.rect ?? target.approxRect
            guard rect.width > 2, rect.height > 2 else { continue }
            needed.append((target.index, rect, hit.image))
            neededIndices.insert(target.index)
        }

        // Fast steady-state exit: all visible pages have ready native tiles & no active previews -> 0 CATransactions!
        if needed.isEmpty && scrollPreviewEntries.isEmpty {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let host = scrollPreviewLayer { host.frame = bounds }

        for item in needed {
            guard let host = ensureScrollPreviewLayer() else { continue }
            host.frame = bounds
            let sublayer = scrollPreviewEntries[item.index] ?? makeCurtainPageLayer()
            if sublayer.superlayer !== host { host.addSublayer(sublayer) }
            configureCurtainPageLayer(
                sublayer,
                image: item.image,
                rotationDelta: 0,
                rect: item.rect,
                backing: backing,
                isFlipped: host.isGeometryFlipped
            )
            scrollPreviewEntries[item.index] = sublayer
        }

        for (idx, layer) in scrollPreviewEntries where !neededIndices.contains(idx) {
            layer.contents = nil
            layer.removeFromSuperlayer()
            scrollPreviewEntries.removeValue(forKey: idx)
        }
        CATransaction.commit()

        if scrollPreviewEntries.isEmpty {
            scrollPreviewPollTask?.cancel()
            scrollPreviewPollTask = nil
        } else {
            scheduleScrollPreviewCleanupPoll()
        }
    }

    func handleBackgroundPageReady(pageIndex: Int) {
        guard !isShowingTransitionCover, document != nil else { return }
        // If this newly cached page is currently on screen and still waiting for native PDFKit tiles,
        // paint its preview immediately; otherwise no-op with zero work.
        let targets = collectIntersectingPages(preferredPages: [], neighborPadding: 0)
        if targets.contains(where: { $0.index == pageIndex }) {
            syncScrollPreviews()
        }
    }

    private func scheduleScrollPreviewCleanupPoll() {
        guard scrollPreviewPollTask == nil else { return }
        scrollPreviewPollTask = Task { @MainActor [weak self] in
            for _ in 0..<90 {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, !Task.isCancelled else { return }
                if self.isShowingTransitionCover {
                    self.clearScrollPreviews()
                    return
                }
                if self.scrollPreviewEntries.isEmpty {
                    self.scrollPreviewPollTask = nil
                    return
                }
                self.syncScrollPreviews()
            }
            if let self, !Task.isCancelled {
                self.clearScrollPreviews()
            }
        }
    }

    func clearScrollPreviews() {
        scrollPreviewPollTask?.cancel()
        scrollPreviewPollTask = nil
        guard !scrollPreviewEntries.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in scrollPreviewEntries.values {
            layer.contents = nil
            layer.removeFromSuperlayer()
        }
        scrollPreviewEntries.removeAll()
        CATransaction.commit()
    }

    /// Immediately yields to user scrolling or trackpad pinching so the document never scrolls
    /// unseen underneath a stale transition cover after a zoom commit.
    func interruptCoverForUserScroll() {
        guard isShowingTransitionCover, !isSidebarCurtainActive, !isLiveZoomCurtainActive else { return }
        clearDisplayModeCover()
    }

    // MARK: Same Page 1 position in every display mode
    //
    // Toggling Continuous Scroll must not move Page 1 at all (owner rule). PDFKit lays pages out
    // differently per mode: Single Page / Two Pages pad each page with *twice* the top/bottom
    // `pageBreakMargins` (40pt above Page 1 vs 20pt in Continuous) and center a page that is shorter
    // than the view. So non-continuous modes get half the top/bottom margins (left/right already line
    // up) and a document shorter than the view is pinned to the top in every mode, which puts Page 1
    // exactly where Continuous does. Balanced `top: 20, bottom: 16` with `padV: 40` centers Page 1
    // visually at Fit Page and keeps Page 2 cleanly below the fold (no awkward sliver at the bottom).

    nonisolated static let continuousPageBreakMargins = NSEdgeInsets(top: 18, left: 16, bottom: 18, right: 16)

    static func isContinuous(_ mode: PDFDisplayMode) -> Bool {
        mode == .singlePageContinuous || mode == .twoUpContinuous
    }

    static func pageBreakMargins(for mode: PDFDisplayMode) -> NSEdgeInsets {
        let m = continuousPageBreakMargins
        return isContinuous(mode)
            ? m
            : NSEdgeInsets(top: m.top / 2, left: m.left, bottom: m.bottom / 2, right: m.right)
    }

    override var displayMode: PDFDisplayMode {
        willSet {
            let target = Self.pageBreakMargins(for: newValue)
            let current = pageBreakMargins
            if current.top != target.top || current.left != target.left
                || current.bottom != target.bottom || current.right != target.right {
                pageBreakMargins = target
            }
        }
        didSet { pinShortDocumentToTop() }
    }

    private weak var observedClipView: NSClipView?
    private var isPinningTop = false

    /// PDFKit centers a document shorter than the view (Single Page / Two Pages when zoomed out, or a
    /// short PDF in Continuous); pin it to the top instead so Page 1 lands at the same spot in every
    /// mode. Vertical scrolling is impossible in that state, so this never fights the user.
    func pinShortDocumentToTop() {
        guard !isPinningTop,
              let docView = documentView,
              let scrollView = docView.enclosingScrollView else { return }
        let clip = scrollView.contentView
        observeClipBounds(clip)
        let docFrame = docView.frame
        guard docFrame.height < clip.bounds.height - 0.5 else { return }
        let targetY = clip.isFlipped ? docFrame.minY : docFrame.maxY - clip.bounds.height
        guard abs(clip.bounds.origin.y - targetY) > 0.25 else { return }
        isPinningTop = true
        defer { isPinningTop = false }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clip)
    }

    private func observeClipBounds(_ clip: NSClipView) {
        guard observedClipView !== clip else { return }
        if let old = observedClipView {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: old)
        }
        observedClipView = clip
        clip.postsBoundsChangedNotifications = true
        // PDFKit re-centers synchronously inside its own relayouts (zoom, resize); re-pin in the same turn.
        // Selector-based observers are dropped automatically when this view deallocates.
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification, object: clip
        )
    }

    @objc private func clipBoundsDidChange(_ note: Notification) {
        pinShortDocumentToTop()
        if programmaticTransitionDepth == 0 {
            interruptCoverForUserScroll()
            syncScrollPreviews()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        interruptCoverForUserScroll()
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        interruptCoverForUserScroll()
        super.magnify(with: event)
    }

    override func layout() {
        super.layout()
        pinShortDocumentToTop()
        if transitionCurtainLayer != nil || scrollPreviewLayer != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            transitionCurtainLayer?.frame = bounds
            scrollPreviewLayer?.frame = bounds
            CATransaction.commit()
        }
        onLayoutScaleUpdated?()
    }

    override func keyDown(with event: NSEvent) {
        let semanticMods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if event.keyCode == 53 && semanticMods.isEmpty {
            if isSearchOpen?() == true {
                onCloseSearch?()
                return
            }
            if let onEscape {
                onEscape()
                return
            }
        }

        // Self-contained PDF reader: unmodified Left / Right turn pages (or pan horizontally when zoomed),
        // unless an NSTextView field editor inside a PDF form currently owns input.
        if semanticMods.isEmpty && !(window?.firstResponder is NSTextView) {
            if event.keyCode == 123, onStepPage?(-1) == true { return }
            if event.keyCode == 124, onStepPage?(1) == true { return }
        }

        // Up / Down / Page Up / Page Down / Home / End navigate PDF pages natively.
        super.keyDown(with: event)
    }
}

struct PDFViewRepresentable: NSViewRepresentable {
    let controller: PDFReaderController
    let zoomScale: Double
    let onStepPage: (Int) -> Bool
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeNSView(context: Context) -> AssetPDFView {
        let view = AssetPDFView()
        view.displayMode = controller.effectivePDFDisplayMode
        view.displaysAsBook = controller.displaysAsBook
        view.onStepPage = onStepPage
        view.onEscape = onEscape
        view.isSearchOpen = { [weak controller] in controller?.isSearchVisible ?? false }
        view.onCloseSearch = { [weak controller] in controller?.closeSearch() }
        view.onLayoutScaleUpdated = { [weak controller, weak view] in
            guard let controller, let view else { return }
            controller.handleLayoutScaleUpdate(in: view)
        }
        controller.pdfView = view
        context.coordinator.attach(to: view)

        if let doc = controller.document {
            view.document = doc
            context.coordinator.lastDocumentID = ObjectIdentifier(doc)
            controller.prepareNewlyAttachedDocument(in: view)
            DispatchQueue.main.async { [weak controller] in
                guard let controller, !controller.isSearchVisible, !controller.isPageJumpEditing else { return }
                controller.focusPDFViewIfNeeded()
            }
        }
        context.coordinator.lastAppliedZoom = zoomScale
        return view
    }

    func updateNSView(_ pdfView: AssetPDFView, context: Context) {
        context.coordinator.controller = controller
        if controller.pdfView !== pdfView { controller.pdfView = pdfView }
        pdfView.onStepPage = onStepPage
        pdfView.onEscape = onEscape

        let currentDocID = controller.document.map(ObjectIdentifier.init)
        if context.coordinator.lastDocumentID != currentDocID {
            context.coordinator.lastDocumentID = currentDocID
            pdfView.highlightedSelections = nil
            pdfView.clearSelection()
            pdfView.document = controller.document
            pdfView.displayMode = controller.effectivePDFDisplayMode
            pdfView.displaysAsBook = controller.displaysAsBook
            controller.prepareNewlyAttachedDocument(in: pdfView)
            context.coordinator.lastAppliedZoom = 1.0
            DispatchQueue.main.async { [weak controller] in
                guard let controller, !controller.isSearchVisible, !controller.isPageJumpEditing else { return }
                controller.focusPDFViewIfNeeded()
            }
        } else {
            controller.applyDisplaySettingsIfNeeded()
        }

        if abs(zoomScale - context.coordinator.lastAppliedZoom) > 0.002 {
            context.coordinator.lastAppliedZoom = zoomScale
            if controller.shouldApplyExternalZoom(zoomScale) {
                controller.setRelativeZoom(zoomScale)
            }
        }
    }

    static func dismantleNSView(_ nsView: AssetPDFView, coordinator: Coordinator) {
        coordinator.detach()
        nsView.clearLiveSidebarScale()
        nsView.clearLiveZoomScale()
        nsView.clearDisplayModeCover()
        nsView.clearScrollPreviews()
        nsView.detachPageCache()
        nsView.onStepPage = nil
        nsView.onEscape = nil
        nsView.isSearchOpen = nil
        nsView.onCloseSearch = nil
        nsView.onLayoutScaleUpdated = nil
        if coordinator.controller?.pdfView === nsView {
            coordinator.controller?.pdfView = nil
        }
    }

    @MainActor
    final class Coordinator {
        weak var controller: PDFReaderController?
        var lastDocumentID: ObjectIdentifier?
        var lastAppliedZoom: Double = 1.0
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        init(controller: PDFReaderController) { self.controller = controller }

        func attach(to pdfView: AssetPDFView) {
            removeObservers()
            observe(.PDFViewPageChanged, on: pdfView) { [weak self] view in
                self?.controller?.handlePageChanged(in: view)
            }
            observe(.PDFViewScaleChanged, on: pdfView) { [weak self] view in
                self?.controller?.handleScaleChanged(in: view)
            }
            observe(.PDFViewSelectionChanged, on: pdfView) { [weak self] view in
                self?.controller?.handleSelectionChanged(in: view)
            }
        }

        private func observe(
            _ name: Notification.Name,
            on pdfView: AssetPDFView,
            handler: @escaping @MainActor (AssetPDFView) -> Void
        ) {
            let token = NotificationCenter.default.addObserver(forName: name, object: pdfView, queue: .main) { [weak pdfView] _ in
                MainActor.assumeIsolated {
                    guard let pdfView else { return }
                    handler(pdfView)
                }
            }
            observers.append(token)
        }

        func detach() {
            removeObservers()
        }

        private func removeObservers() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
        }

        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
    }
}

// MARK: - Main Stage & Sidebar

struct LightboxPDFStageView: View {
    @Bindable var controller: PDFReaderController
    let zoomScale: Double
    let isChromeless: Bool
    var coverImage: NSImage? = nil
    var fallbackPageSize: CGSize? = nil
    var showDelayedSpinner: Bool = false
    var onStepPage: (Int) -> Bool = { _ in true }
    var onEscape: () -> Void = {}

    var body: some View {
        ZStack(alignment: .top) {
            StudioTheme.bgDarkroom

            if controller.document != nil {
                PDFViewRepresentable(
                    controller: controller,
                    zoomScale: zoomScale,
                    onStepPage: onStepPage,
                    onEscape: onEscape
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Hold the exact Page-1 cover over a darkroom mask while the PDF loads AND until PDFKit
            // finishes rasterizing Page 1's initial tiles so HeroZoom lands with zero black flash and
            // zero white-paper edge sliver peeking from PDFView underneath.
            if !controller.loadFailed, !controller.isFirstPageReady, let cover = coverImage {
                ZStack {
                    StudioTheme.bgDarkroom
                    GeometryReader { geo in
                        let rect = HeroZoom.pdfFittedRect(
                            in: CGRect(origin: .zero, size: geo.size),
                            pageSize: fallbackPageSize ?? cover.size
                        )
                        Image(nsImage: cover)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: rect.width, height: rect.height)
                            .clipped()
                            .position(x: rect.midX, y: rect.midY)
                    }
                }
                .allowsHitTesting(false)
            }

            if controller.isLoading && (coverImage == nil || showDelayedSpinner) && controller.document == nil {
                ProgressView()
                    .controlSize(.small)
                    .tint(StudioTheme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if controller.loadFailed {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.fill")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(StudioTheme.textMuted)
                    Text(controller.isLockedDocument ? "This PDF is password-protected" : "Unable to open this PDF")
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                    PDFPrimaryActionButton(title: "Open in Preview") {
                        controller.openInPreview()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                if !isChromeless && controller.isSearchVisible {
                    LightboxPDFSearchBar(controller: controller)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .transition(
                            StudioMotion.shouldReduceMotion
                                ? .opacity
                                : .opacity
                                    .combined(with: .offset(y: -4))
                                    .combined(with: .scale(scale: 0.97, anchor: .top))
                        )
                }
            }
            .animation(
                StudioMotion.opacityOrEaseOut(duration: 0.15),
                value: !isChromeless && controller.isSearchVisible
            )
            .zIndex(4)
        }
    }
}

private struct PDFPrimaryActionButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    StudioTheme.textPrimary.opacity(isHovered ? 0.88 : 1.0),
                    in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

struct PDFSidebarView: View {
    @Bindable var controller: PDFReaderController
    let library: LibraryStore
    var deferThumbRender: Bool = false
    @ViewState private var sidebarScrollTask: Task<Void, Never>?

    var body: some View {
        let sidebarWidth = min(280, max(210, library.sidebarWidth))
        return VStack(spacing: 0) {
            // Clear the 48pt top chrome (traffic lights + pinned sidebar toggle), matching SidebarView
            // and aligning the 1px hairline pixel-for-pixel with `LightboxView.topBar` at y = 47...48.
            Color.clear
                .frame(height: 48)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
                }

            // Match Apple Preview: only show the Pages / Contents switcher when the PDF has bookmarks.
            if controller.hasOutline {
                HStack(spacing: 2) {
                    ForEach(PDFSidebarTab.allCases) { tab in
                        PDFSidebarTabButton(
                            title: tab.label,
                            isSelected: controller.sidebarTab == tab
                        ) {
                            controller.sidebarTab = tab
                        }
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgCanvas)
                        .overlay(RoundedRectangle(cornerRadius: StudioTheme.radiusControl).stroke(StudioTheme.borderHairline, lineWidth: 1))
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
            }

            switch controller.sidebarTab {
            case .thumbnails:
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(0..<controller.pageCount, id: \.self) { index in
                                PDFThumbnailRow(
                                    controller: controller,
                                    slot: controller.thumbnailSlot(for: index),
                                    pageIndex: index,
                                    isCurrent: controller.currentPageIndex == index,
                                    deferRender: deferThumbRender
                                )
                                .id(index)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: controller.currentPageIndex) { _, newIndex in
                        // Debounce sidebar auto-scroll so flick-scrolling past 40 pages queues 1 smooth
                        // scroll at settle instead of 40 overlapping SwiftUI animations.
                        sidebarScrollTask?.cancel()
                        sidebarScrollTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(70))
                            guard !Task.isCancelled else { return }
                            if StudioMotion.shouldReduceMotion {
                                proxy.scrollTo(newIndex, anchor: .center)
                            } else {
                                withAnimation(StudioMotion.easeOut(duration: 0.14)) {
                                    proxy.scrollTo(newIndex, anchor: .center)
                                }
                            }
                        }
                    }
                    .onDisappear {
                        sidebarScrollTask?.cancel()
                        sidebarScrollTask = nil
                    }
                }
            case .outline:
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(controller.outlineItems) { item in
                            PDFOutlineRow(item: item, isCurrent: item.pageIndex == controller.currentPageIndex) {
                                controller.goToOutlineItem(item)
                            }
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(width: sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(StudioTheme.bgSidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.borderHairline).frame(width: 1) }
    }
}

private struct PDFSidebarTabButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(11, weight: isSelected ? .medium : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .foregroundStyle(isSelected || isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: StudioTheme.controlHeight - 4)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isSelected ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct PDFThumbnailRow: View {
    let controller: PDFReaderController
    let slot: PDFThumbnailSlot?
    let pageIndex: Int
    let isCurrent: Bool
    var deferRender: Bool = false

    @ViewState private var isHovered: Bool = false

    private let thumbWidth: CGFloat = 150

    var body: some View {
        let thumbHeight = max(60, min(250, round(thumbWidth / controller.pageAspectRatio(for: pageIndex))))
        let image = slot?.image ?? controller.cachedThumbnail(for: pageIndex)

        Button { controller.goToPage(pageIndex) } label: {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4).fill(StudioTheme.bgSurface)
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: thumbWidth, height: thumbHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .frame(width: thumbWidth, height: thumbHeight)
                .overlay(
                    RoundedRectangle(cornerRadius: 4).stroke(
                        isCurrent ? StudioTheme.accentFocus : (isHovered ? StudioTheme.borderStrong : StudioTheme.borderHairline),
                        lineWidth: isCurrent ? 2 : 1
                    )
                )

                Text("\(pageIndex + 1)")
                    .font(StudioTheme.mono(10.5, weight: isCurrent ? .medium : .regular))
                    .monospacedDigit()
                    .foregroundStyle(isCurrent ? StudioTheme.textPrimary : StudioTheme.textMuted)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .task(id: "\(controller.assetID ?? ""):\(pageIndex)|\(deferRender)") {
            guard !deferRender, image == nil else { return }
            controller.requestSidebarThumbnail(for: pageIndex)
        }
    }
}

private struct PDFOutlineRow: View {
    let item: PDFOutlineItem
    let isCurrent: Bool
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(item.label)
                    .font(StudioTheme.ui(12, weight: isCurrent ? .medium : .regular))
                    .foregroundStyle(isCurrent || isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let pageIndex = item.pageIndex {
                    Text("\(pageIndex + 1)")
                        .font(StudioTheme.mono(10.5))
                        .monospacedDigit()
                        .foregroundStyle(StudioTheme.textMuted)
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(1)
                }
            }
            .padding(.leading, 8 + CGFloat(min(item.depth, 6)) * 12)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isCurrent ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.label)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Floating Search Bar

struct LightboxPDFSearchBar: View {
    @Bindable var controller: PDFReaderController
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let queryBinding = Binding<String>(
            get: { controller.searchQuery },
            set: { controller.updateSearchQuery($0) }
        )
        let hasQuery = !controller.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMatches = !controller.searchMatches.isEmpty

        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(StudioTheme.textMuted)

            TextField("Find in PDF…", text: queryBinding)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textPrimary)
                .frame(minWidth: 88, idealWidth: 196, maxWidth: 196)
                .focused($isSearchFocused)
                .onSubmit { controller.stepSearchMatch(by: 1) }
                .onKeyPress(.escape) {
                    controller.closeSearch()
                    return .handled
                }
                .onKeyPress(keys: [.return], phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    controller.stepSearchMatch(by: -1)
                    return .handled
                }

            if hasQuery {
                Text(hasMatches ? "\(controller.currentMatchIndex + 1) / \(controller.searchMatches.count)" : "0 / 0")
                    .font(StudioTheme.mono(11))
                    .monospacedDigit()
                    .foregroundStyle(hasMatches ? StudioTheme.textSecondary : StudioTheme.textMuted)
                    .fixedSize()
            }

            Rectangle().fill(StudioTheme.borderHairline).frame(width: 1, height: 14)

            HStack(spacing: 2) {
                searchIconButton("chevron.up", disabled: !hasMatches) { controller.stepSearchMatch(by: -1) }
                searchIconButton("chevron.down", disabled: !hasMatches) { controller.stepSearchMatch(by: 1) }
                searchIconButton("xmark", disabled: false) { controller.closeSearch() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                .fill(StudioTheme.bgSurface)
                .overlay(RoundedRectangle(cornerRadius: StudioTheme.radiusMenu).stroke(StudioTheme.borderStrong, lineWidth: 1))
                .shadow(color: .black.opacity(0.24), radius: 8, y: 3)
        )
        .onAppear { isSearchFocused = true }
        .onChange(of: controller.searchFocusTrigger) { _, _ in isSearchFocused = true }
    }

    private func searchIconButton(_ systemName: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        PDFSearchIconButton(systemName: systemName, disabled: disabled, action: action)
    }
}

private struct PDFSearchIconButton: View {
    let systemName: String
    let disabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(
                    disabled
                        ? StudioTheme.textMuted.opacity(0.6)
                        : (isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                )
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(!disabled && isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(disabled)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Top Bar Controls & View Mode Dropdown

struct LightboxPDFTopControls: View {
    @Bindable var controller: PDFReaderController

    var body: some View {
        HStack(spacing: 8) {
            if controller.pageCount > 0 {
                PDFPageJumpPill(controller: controller)
            }

            StudioToolbarIconButton(isActive: controller.isSearchVisible) {
                controller.isSearchVisible ? controller.closeSearch() : controller.openSearch()
            } icon: {
                Image(systemName: "magnifyingglass").font(.system(size: 12.5, weight: .regular))
            }
            .studioTooltip("Find in PDF", shortcut: "⌘F", alignment: .trailing)

            StudioToolbarIconButton(isActive: false) {
                controller.rotateCurrentPage(by: 90)
            } icon: {
                Image(systemName: "rotate.right").font(.system(size: 12.5, weight: .regular))
            }
            .disabled(controller.document == nil)
            .opacity(controller.document == nil ? 0.45 : 1)
            .studioTooltip("Rotate Page", alignment: .trailing)

            StudioToolbarIconButton(isActive: controller.isViewModeMenuOpen) {
                withAnimation(StudioDropdownMotion.animation) { controller.isViewModeMenuOpen.toggle() }
            } icon: {
                Image(systemName: controller.pageLayout.iconName).font(.system(size: 12.5, weight: .regular))
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { controller.viewModeFrameBox.frame = $0 }
            .studioTooltip("PDF View Options", alignment: .trailing, isSuppressed: controller.isViewModeMenuOpen)
        }
    }
}

private struct PDFPageJumpPill: View {
    @Bindable var controller: PDFReaderController
    @ViewState private var inputText: String = ""
    @ViewState private var hasReceivedFocus: Bool = false
    @ViewState private var isHovered: Bool = false
    @FocusState private var isFieldFocused: Bool

    private var extraExpandWidth: CGFloat {
        let currentDigits = max(1, String(controller.currentPageIndex + 1).count)
        let maxDigits = max(2, String(controller.pageCount).count)
        let digitRoom = CGFloat(max(0, maxDigits - currentDigits)) * 7.0
        return max(18, digitRoom + 14)
    }

    private var fieldOverlayWidth: CGFloat {
        let currentDigits = max(1, String(controller.currentPageIndex + 1).count)
        return CGFloat(currentDigits) * 7.0 + extraExpandWidth + 2
    }

    var body: some View {
        let isEditing = controller.isPageJumpEditing
        let strokeColor: Color = isEditing ? StudioTheme.borderStrong : StudioTheme.borderHairline
        let fillColor: Color = (!isEditing && isHovered) ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface

        HStack(spacing: 2) {
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: isEditing ? extraExpandWidth : 0, height: 1)

                Text("\(controller.currentPageIndex + 1)")
                    .font(StudioTheme.mono(11))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .padding(.trailing, 2)
                    .opacity(isEditing ? 0 : 1)
                    .transaction { $0.animation = nil }
            }
            .overlay(alignment: .trailing) {
                if isEditing {
                    TextField("", text: $inputText)
                        .textFieldStyle(.plain)
                        .font(StudioTheme.mono(11))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .multilineTextAlignment(.trailing)
                        .frame(width: fieldOverlayWidth, alignment: .trailing)
                        .focused($isFieldFocused)
                        .onSubmit { commitPageJump() }
                        .onKeyPress(.escape) {
                            cancelPageJump()
                            return .handled
                        }
                        .onAppear {
                            hasReceivedFocus = false
                            inputText = "\(controller.currentPageIndex + 1)"
                            DispatchQueue.main.async { isFieldFocused = true }
                        }
                        .onChange(of: inputText) { _, newValue in
                            let maxLen = max(5, String(controller.pageCount).count)
                            let filtered = String(newValue.filter { $0.isASCII && $0.isNumber }.prefix(maxLen))
                            if filtered != newValue {
                                inputText = filtered
                            }
                        }
                        .onChange(of: isFieldFocused) { _, focused in
                            if focused { hasReceivedFocus = true } else if hasReceivedFocus { cancelPageJump() }
                        }
                        .transaction { $0.animation = nil }
                }
            }

            Text("/ \(controller.pageCount)")
                .font(StudioTheme.mono(11))
                .monospacedDigit()
                .foregroundStyle(isEditing ? StudioTheme.textMuted : (isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary))
                .fixedSize()
                .transaction { $0.animation = nil }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(fillColor)
                .overlay(RoundedRectangle(cornerRadius: StudioTheme.radiusControl).stroke(strokeColor, lineWidth: 1))
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isEditing else { return }
            controller.setPageJumpEditing(true)
        }
        .onHover { isHovered = $0 }
        .studioTooltip("Jump to Page", alignment: .trailing, isSuppressed: controller.isPageJumpEditing)
        .animation(PDFReaderController.pageJumpAnimation, value: isEditing)
    }

    private func commitPageJump() {
        if let target = Int(inputText.trimmingCharacters(in: .whitespacesAndNewlines)) {
            controller.goToPage(target - 1)
        }
        cancelPageJump()
    }

    private func cancelPageJump() {
        hasReceivedFocus = false
        isFieldFocused = false
        controller.setPageJumpEditing(false)
    }
}

struct LightboxPDFViewModeOverlay: View {
    @Bindable var controller: PDFReaderController

    var body: some View {
        StudioDropdownOverlay(
            isOpen: controller.isViewModeMenuOpen,
            alignment: .trailing,
            menuWidth: 214,
            frameBox: controller.viewModeFrameBox,
            onDismiss: { controller.isViewModeMenuOpen = false }
        ) {
            ForEach(PDFReaderPageLayout.allCases) { layout in
                StudioDropdownRow(title: layout.label, icon: layout.iconName, isSelected: controller.pageLayout == layout) {
                    controller.pageLayout = layout
                }
            }

            dropdownDivider

            PDFMenuSwitchRow(title: "Continuous Scroll", icon: "rectangle.split.1x2", isOn: $controller.continuousScroll)

            dropdownDivider

            StudioDropdownRow(title: "Fit Page", icon: "viewfinder", isSelected: false) {
                closeMenu()
                controller.zoomToFitPage()
            }

            StudioDropdownRow(title: "Fit Width", icon: "arrow.left.and.right", isSelected: false) {
                closeMenu()
                controller.zoomToFitWidth()
            }

            dropdownDivider

            StudioDropdownRow(title: "Open in Preview", icon: "arrow.up.forward.app", isSelected: false) {
                closeMenu()
                controller.openInPreview()
            }

            StudioDropdownRow(title: "Print…", icon: "printer", isSelected: false) {
                closeMenu()
                controller.printDocument()
            }
        }
    }

    private var dropdownDivider: some View {
        Rectangle()
            .fill(StudioTheme.borderHairline)
            .frame(height: 1)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
    }

    private func closeMenu() {
        withAnimation(StudioDropdownMotion.animation) {
            controller.isViewModeMenuOpen = false
        }
    }
}

private struct PDFMenuSwitchRow: View {
    let title: String
    let icon: String
    @Binding var isOn: Bool
    @ViewState private var isHovered = false

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(isHovered || isOn ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .frame(width: 16, alignment: .center)
                Text(title)
                    .font(StudioTheme.ui(12.5, weight: .regular))
                    .foregroundStyle(isHovered || isOn ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Spacer(minLength: 8)
                Toggle("", isOn: $isOn)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.mini)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, StudioTheme.menuRowPadding)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
