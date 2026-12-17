import AppKit
import PDFKit
import SwiftUI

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

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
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

    @ObservationIgnored let viewModeFrameBox = StudioDropdownFrameBox()
    @ObservationIgnored var onRelativeZoomChanged: ((Double) -> Void)?
    @ObservationIgnored weak var pdfView: AssetPDFView?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var firstPageReadyTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarWarmTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarSettleTask: Task<Void, Never>?
    @ObservationIgnored private var suppressFitScaleUntil: CFAbsoluteTime = 0
    @ObservationIgnored private var sidebarScaleLockedFactor: CGFloat?
    @ObservationIgnored private var sidebarScaleAnchorAtTop: Bool = true
    @ObservationIgnored private var baseScaleFactor: CGFloat = 1.0
    @ObservationIgnored private var isFittedToPage: Bool = true
    @ObservationIgnored private(set) var hasRotatedPage: Bool = false
    @ObservationIgnored private var pendingInitialScrollToTop: Bool = false
    @ObservationIgnored private var isProgrammaticZoomUpdate: Bool = false
    @ObservationIgnored private var lastReportedRelativeZoom: Double = 1.0
    @ObservationIgnored private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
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
                url: url, assetID: assetID, dateModified: dateModified, priority: .userInitiated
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
        self.document = entry.document
        self.pageCount = entry.pageCount
        self.currentPageIndex = 0
        self.documentTitle = entry.title
        self.documentAuthor = entry.author
        self.currentPageSizePoints = entry.firstPageSizePoints
        self.outlineItems = entry.outlineItems
        if self.sidebarTab == .outline && self.outlineItems.isEmpty { self.sidebarTab = .thumbnails }
        for (pageIndex, thumb) in entry.thumbnails {
            self.thumbnailCache.setObject(thumb, forKey: self.thumbnailCacheKey(for: pageIndex))
        }
        if !self.hasUserToggledSidebar {
            let shouldShow = entry.pageCount > 1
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

        // Warm any not-yet-rendered visible sidebar thumbnails serially off-main (even during HeroZoom)
        // so the sidebar appears populated instead of popping thumbnails in one by one after landing.
        if entry.pageCount > 1 {
            let expectedID = entry.assetID
            sidebarWarmTask?.cancel()
            sidebarWarmTask = Task { [weak self] in
                await preloadCache.warmSidebarThumbnails(for: entry, count: PDFPreloadCache.defaultSidebarWarmCount) { [weak self] idx, img in
                    guard let self, self.assetID == expectedID else { return }
                    self.thumbnailCache.setObject(img, forKey: self.thumbnailCacheKey(for: idx))
                }
                guard let self, !Task.isCancelled, self.assetID == expectedID else { return }
                self.thumbnailRevision &+= 1
            }
        }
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
            pdfView.clearLiveSidebarScale()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pdfView.clearLiveSidebarScale()
        performProgrammaticZoom {
            pdfView.autoScales = false
            pdfView.scaleFactor = fit
        }
        pdfView.layoutDocumentView()
        if anchorAtTop {
            scrollToTopOfFirstPage(in: pdfView)
        }
        centerDocumentHorizontally(in: pdfView)
        if wasLocked {
            pdfView.installDisplayModeCover(for: activeCoverPages(in: pdfView))
        }
        CATransaction.commit()
        if wasLocked {
            pdfView.scheduleDisplayModeCoverRemoval()
        }
    }

    func toggleSidebar() {
        hasUserToggledSidebar = true
        setSidebarVisible(!isSidebarVisible, animated: true)
    }

    func reset() {
        loadTask?.cancel(); loadTask = nil
        firstPageReadyTask?.cancel(); firstPageReadyTask = nil
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        searchTask?.cancel(); searchTask = nil
        sidebarSettleTask?.cancel(); sidebarSettleTask = nil
        suppressFitScaleUntil = 0
        sidebarScaleLockedFactor = nil
        pdfView?.clearLiveSidebarScale()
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
        firstPageReadyTask?.cancel(); firstPageReadyTask = nil
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        isFirstPageReady = false
        thumbnailCache.removeAllObjects()
        performProgrammaticZoom {
            pdfView?.clearDisplayModeCover()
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
        pdfView?.clearDisplayModeCover()
        pdfView?.go(to: page)
    }

    func goToOutlineItem(_ item: PDFOutlineItem) {
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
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

    func rotateCurrentPage(by degrees: Int) {
        guard let pdfView,
              let page = pdfView.currentPage ?? document?.page(at: currentPageIndex) else { return }
        let pageIdx = document.map { $0.index(for: page) } ?? currentPageIndex
        let onFirstSpread = pageIdx == 0 || (pageLayout.isTwoUp && !displaysAsBook && pageIdx == 1)

        cancelSidebarScaleAnimation()
        pdfView.clearDisplayModeCover()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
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
        pdfView.layoutSubtreeIfNeeded()
        // Zero-offset PDFPageLayer cover hides PDFKit's blank white region while landscape/rotated tiles redraw.
        pdfView.installDisplayModeCover(for: activeCoverPages(in: pdfView, fallback: page))
        CATransaction.commit()
        pdfView.scheduleDisplayModeCoverRemoval(minHoldMilliseconds: 120)

        // Update only the rotated page's sidebar thumbnail synchronously (~3ms) so the sidebar snaps cleanly
        // to the new orientation in 1 frame without stretching the old angle or flashing other pages.
        sidebarWarmTask?.cancel(); sidebarWarmTask = nil
        if pageIdx >= 0 && pageIdx < pageCount,
           let rotatedThumb = Self.renderPageToWhitePaper(page, maxPixelSize: PDFPreloadCache.sidebarThumbPixelWidth) {
            thumbnailCache.setObject(rotatedThumb, forKey: thumbnailCacheKey(for: pageIdx))
        }
        // Evict mutated in-memory PDFDocument from preload cache so re-opening starts fresh/unrotated.
        if let assetID { PDFPreloadCache.shared.remove(assetID: assetID) }
        thumbnailRevision &+= 1
    }

    // MARK: Zoom

    func zoomToFitPage() {
        guard let pdfView, document != nil else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        pdfView.clearDisplayModeCover()
        isFittedToPage = true
        performProgrammaticZoom {
            pdfView.autoScales = false
            if let fit = fitPageScale(in: pdfView) {
                baseScaleFactor = fit
                pdfView.scaleFactor = fit
            }
        }
        lastReportedRelativeZoom = 1.0
        onRelativeZoomChanged?(1.0)
    }

    func zoomToFitWidth() {
        guard let pdfView,
              let page = pdfView.currentPage ?? document?.page(at: currentPageIndex) else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        pdfView.clearDisplayModeCover()
        if let fit = fitPageScale(in: pdfView) { baseScaleFactor = fit }
        let pageWidth = max(1, Self.rotatedPageSize(for: page).width)
        let targetContentW = pageLayout.isTwoUp ? (pageWidth * 2 + 24) : pageWidth
        let visibleWidth = max(120, pdfView.bounds.width - 48)
        let targetScale = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, visibleWidth / targetContentW))
        isFittedToPage = false
        performProgrammaticZoom {
            pdfView.autoScales = false
            pdfView.scaleFactor = targetScale
        }
        let relative = max(0.5, min(12.0, Double(targetScale / max(0.05, baseScaleFactor))))
        lastReportedRelativeZoom = relative
        onRelativeZoomChanged?(relative)
    }

    func setRelativeZoom(_ scale: Double) {
        guard let pdfView, document != nil else { return }
        if !isFirstPageReady { isFirstPageReady = true }
        cancelSidebarScaleAnimation()
        pdfView.clearDisplayModeCover()
        if isFittedToPage || baseScaleFactor <= 0.05, let fit = fitPageScale(in: pdfView) {
            baseScaleFactor = fit
        }
        if abs(scale - 1.0) < 0.005 {
            isFittedToPage = true
            let target = fitPageScale(in: pdfView) ?? baseScaleFactor
            baseScaleFactor = target
            guard abs(pdfView.scaleFactor - target) > 0.004 else {
                lastReportedRelativeZoom = 1.0
                return
            }
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = target
            }
            lastReportedRelativeZoom = 1.0
        } else {
            let clamped = max(0.25, min(12.0, scale))
            isFittedToPage = false
            let target = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, baseScaleFactor * CGFloat(clamped)))
            guard abs(pdfView.scaleFactor - target) > 0.004 else {
                lastReportedRelativeZoom = clamped
                return
            }
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = target
            }
            lastReportedRelativeZoom = clamped
        }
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
        return NSApp.keyWindow?.firstResponder is NSTextView
    }

    static var pageJumpAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .easeInOut(duration: 0.20)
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
            let maxPx = min(1400, max(560, max(globalRect.width, globalRect.height) * backing))
            let image: NSImage? = (pageIdx == 0 ? fallbackCover : nil)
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
        let size = rotatedPageSize(for: page)
        guard maxPixelSize.isFinite, maxPixelSize > 0,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let scale = maxPixelSize / max(size.width, size.height)
        let dstW = max(1, Int((size.width * scale).rounded()))
        let dstH = max(1, Int((size.height * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: dstW, height: dstH, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: dstW, height: dstH))
        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(dstW) / size.width, y: CGFloat(dstH) / size.height)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: dstW, height: dstH))
    }

    // MARK: Coordinator & Thumbnail Bridges

    fileprivate func handlePageChanged(in pdfView: AssetPDFView) {
        guard let document, let page = pdfView.currentPage else { return }
        let index = document.index(for: page)
        if index != NSNotFound && index >= 0 && index < pageCount {
            if currentPageIndex != index { currentPageIndex = index }
            currentPageSizePoints = Self.rotatedPageSize(for: page)
        }
    }

    fileprivate func handleScaleChanged(in pdfView: AssetPDFView) {
        guard !isProgrammaticZoomUpdate,
              let document,
              pdfView.document === document else { return }
        if baseScaleFactor <= 0.05, let fit = fitPageScale(in: pdfView) { baseScaleFactor = fit }
        let relative = max(0.5, min(12.0, Double(pdfView.scaleFactor / max(0.05, baseScaleFactor))))
        isFittedToPage = abs(relative - 1.0) < 0.01
        if abs(relative - lastReportedRelativeZoom) > 0.005 {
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
        performProgrammaticZoom {
            pdfView.autoScales = false
            if let fit = fitPageScale(in: pdfView) {
                baseScaleFactor = fit
                pdfView.scaleFactor = fit
                scrollToTopOfFirstPage(in: pdfView)
                pendingInitialScrollToTop = false
            }
        }
        handlePageChanged(in: pdfView)
        scheduleFirstPageReadyCheck(in: pdfView)
    }

    private func scheduleFirstPageReadyCheck(in pdfView: AssetPDFView) {
        firstPageReadyTask?.cancel()
        let expectedID = assetID
        firstPageReadyTask = Task { @MainActor [weak self, weak pdfView] in
            // Let PDFView finish laying out & rasterizing Page 1 tiles before lifting the cover placeholder.
            try? await Task.sleep(for: .milliseconds(25))
            for _ in 0..<25 {
                guard let self, !Task.isCancelled, self.assetID == expectedID else { return }
                if pdfView?.hasReadyPDFTiles() == true {
                    self.isFirstPageReady = true
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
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
            performProgrammaticZoom {
                pdfView.autoScales = false
                pdfView.scaleFactor = fit
            }
        }
        if pendingInitialScrollToTop {
            pendingInitialScrollToTop = false
            scrollToTopOfFirstPage(in: pdfView)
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
        abs(zoomScale - lastReportedRelativeZoom) > 0.005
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

        // Always clear any prior cover or live sidebar transform before re-laying out.
        cancelSidebarScaleAnimation()
        pdfView.clearDisplayModeCover()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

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
            if isOnlyContinuousToggle {
                keepFirstPageScreenX(firstPageXBefore, in: pdfView)
            } else {
                centerDocumentHorizontally(in: pdfView)
            }
        } else {
            clearScrollTopInset(in: pdfView)
            if let anchorPage {
                pdfView.go(to: anchorPage)
            }
            if !isOnlyContinuousToggle {
                centerDocumentHorizontally(in: pdfView)
            }
        }

        // Install pixel-exact Display P3 cover layer(s) AT THE FINAL NEW PAGE RECTS inside the exact same
        // CATransaction: prevents white tile flashes on BOTH Continuous Scroll AND Single <-> Two Pages
        // with zero double-cover overlap and zero white edge slivers.
        pdfView.installDisplayModeCover(for: activeCoverPages(in: pdfView, fallback: anchorPage))
        CATransaction.commit()
        pdfView.scheduleDisplayModeCoverRemoval()
    }

    private func activeCoverPages(in pdfView: AssetPDFView, fallback: PDFPage? = nil) -> [PDFPage] {
        var pages: [PDFPage] = []
        let primary = pdfView.currentPage ?? fallback
        if let primary { pages.append(primary) }
        if pageLayout.isTwoUp, let document, let primary {
            let idx = document.index(for: primary)
            if idx != NSNotFound {
                let partnerIdx: Int? = {
                    if displaysAsBook {
                        if idx == 0 { return nil }
                        return idx % 2 == 1 ? idx + 1 : idx - 1
                    } else {
                        return idx % 2 == 0 ? idx + 1 : idx - 1
                    }
                }()
                if let pIdx = partnerIdx, pIdx >= 0, pIdx < document.pageCount,
                   let partner = document.page(at: pIdx), partner !== primary {
                    pages.append(partner)
                }
            }
        }
        return pages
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

    fileprivate func renderAndCacheThumbnailAsync(for pageIndex: Int, pixelWidth: CGFloat = 300) async -> NSImage? {
        let key = thumbnailCacheKey(for: pageIndex)
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        guard let page = document?.page(at: pageIndex) else { return nil }
        let boxedPage = UncheckedSendableBox(value: page)
        let rendered = await Task.detached(priority: .utility) {
            Self.renderPageToWhitePaper(boxedPage.value, maxPixelSize: pixelWidth).map(SendableImage.init)
        }.value?.nsImage
        guard let rendered else { return nil }
        thumbnailCache.setObject(rendered, forKey: key)
        if let assetID {
            PDFPreloadCache.shared.storeThumbnail(rendered, for: assetID, pageIndex: pageIndex)
        }
        return rendered
    }

    /// Computes whole-page fit scale (like Apple Preview) with balanced darkroom breathing room
    /// around the page (`40pt` vertical so Page 1 sits centered and Page 2 stays cleanly below the
    /// fold at Fit Page) and `128pt` horizontal clearance for the left/right navigation chevrons.
    private func fitPageScale(in pdfView: AssetPDFView) -> CGFloat? {
        guard pdfView.bounds.width > 40, pdfView.bounds.height > 40,
              let page = pdfView.currentPage ?? document?.page(at: currentPageIndex) ?? document?.page(at: 0) else {
            return nil
        }
        let pageSize = Self.rotatedPageSize(for: page)
        guard pageSize.width > 1, pageSize.height > 1 else { return nil }
        let padH: CGFloat = 128
        let padV: CGFloat = 40
        let availW = max(120, pdfView.bounds.width - padH)
        let availH = max(120, pdfView.bounds.height - padV)
        let contentW = pageLayout.isTwoUp ? (pageSize.width * 2 + 24) : pageSize.width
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
        guard let page else { return .zero }
        let box = page.bounds(for: .cropBox)
        return (abs(page.rotation) % 180) != 0
            ? CGSize(width: box.height, height: box.width)
            : CGSize(width: box.width, height: box.height)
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
    var onStepAsset: ((Int) -> Void)?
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

    // MARK: Zero-offset PDFPageLayer freeze-frame covers across displayMode switches
    //
    // Changing `PDFView.displayMode` or `scaleFactor` makes PDFKit tear down `PDFPageLayer` tiles
    // and re-rasterize asynchronously on `PDFTilePool`, exposing `PDFPageLayer`'s blank white paper
    // sublayer (`z = -900`). Placing the cover directly as a child sublayer of `PDFPageLayer` itself
    // (`cover.frame = pageLayer.bounds`, `z = 1000`) locks it to `0.000pt` delta on all 4 edges so
    // the white paper background can never peek out or shift when the cover lifts (only falling back
    // to a root-level cover when PDFKit hasn't created a `PDFPageLayer` yet at 0ms).

    private var transitionCoverLayers: [CALayer] = []
    private var transitionCoverTask: Task<Void, Never>?
    private(set) var isShowingTransitionCover: Bool = false
    /// Live GPU scale ratio applied to `documentView.layer` while the PDF sidebar slides open/closed.
    private(set) var liveSidebarScaleRatio: CGFloat = 1.0
    private var savedHasHorizontalScroller: Bool?

    /// Smoothly GPU-scales `documentView.layer` on every frame of the sidebar slide animation
    /// around the viewport's horizontal center (and top edge when on the first spread) without
    /// changing `PDFView.scaleFactor` mid-flight, eliminating both tile stutter and end-of-slide pops.
    func applyLiveSidebarScale(ratio: CGFloat, anchorAtTop: Bool) {
        guard ratio.isFinite, ratio > 0.25, ratio < 4.0,
              let docView = documentView,
              let docLayer = docView.layer,
              let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        docLayer.transform = CATransform3DIdentity
        if let scrollView = docView.enclosingScrollView {
            if savedHasHorizontalScroller == nil {
                savedHasHorizontalScroller = scrollView.hasHorizontalScroller
                scrollView.hasHorizontalScroller = false
            }
            let clip = scrollView.contentView
            let targetX = docView.frame.minX + (docView.frame.width - clip.bounds.width) * 0.5
            let targetY = anchorAtTop
                ? (clip.isFlipped ? docView.frame.minY : docView.frame.maxY - clip.bounds.height)
                : clip.bounds.origin.y
            clip.scroll(to: NSPoint(x: targetX, y: targetY))
        }
        if abs(ratio - 1.0) > 0.001 {
            let pivotInRoot = CGPoint(x: bounds.width * 0.5, y: anchorAtTop ? bounds.height : bounds.height * 0.5)
            let pivotInDoc = docLayer.convert(pivotInRoot, from: root)
            let ax = docLayer.bounds.origin.x + docLayer.anchorPoint.x * docLayer.bounds.width
            let ay = docLayer.bounds.origin.y + docLayer.anchorPoint.y * docLayer.bounds.height
            let dx = pivotInDoc.x - ax
            let dy = pivotInDoc.y - ay
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, dx, dy, 0)
            t = CATransform3DScale(t, ratio, ratio, 1)
            t = CATransform3DTranslate(t, -dx, -dy, 0)
            docLayer.transform = t
        }
        liveSidebarScaleRatio = ratio
        CATransaction.commit()
    }

    func clearLiveSidebarScale() {
        guard liveSidebarScaleRatio != 1.0 || savedHasHorizontalScroller != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        documentView?.layer?.transform = CATransform3DIdentity
        if let saved = savedHasHorizontalScroller,
           let scrollView = documentView?.enclosingScrollView {
            scrollView.hasHorizontalScroller = saved
        }
        savedHasHorizontalScroller = nil
        liveSidebarScaleRatio = 1.0
        CATransaction.commit()
    }
    /// Small cache of Display P3 Core Graphics page bitmaps so repeated toggles reuse artwork in <1ms.
    private var cachedPageSnapshots: [String: CGImage] = [:]
    private weak var cachedSnapshotDocument: PDFDocument?

    /// Exposes the first active freeze-frame image and its frame in `AssetPDFView` coordinates for `TestMain`.
    private(set) var transitionCoverSnapshot: CGImage?
    var transitionCoverFrames: [CGRect] {
        guard let root = layer else { return [] }
        return transitionCoverLayers.compactMap { cover in
            guard cover.superlayer != nil else { return nil }
            return root.convert(cover.bounds, from: cover)
        }
    }
    /// True when every active cover is mounted directly on a `PDFPageLayer` at `0.000pt` delta (`cover.frame == superlayer.bounds`).
    var allCoversFlushOnPageLayers: Bool {
        !transitionCoverLayers.isEmpty && transitionCoverLayers.allSatisfy { cover in
            guard let parent = cover.superlayer,
                  String(describing: type(of: parent)) == "PDFPageLayer" else { return false }
            return cover.frame == parent.bounds
        }
    }

    private func makeCoverLayer() -> CALayer {
        let l = CALayer()
        l.zPosition = 1000
        l.masksToBounds = true
        l.contentsGravity = .resize
        l.minificationFilter = .trilinear
        l.magnificationFilter = .linear
        l.actions = [
            "contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "frame": NSNull(), "hidden": NSNull(), "opacity": NSNull()
        ]
        return l
    }

    private func findPDFPageLayers() -> [CALayer] {
        guard let root = layer else { return [] }
        var out: [CALayer] = []
        func walk(_ l: CALayer) {
            if transitionCoverLayers.contains(where: { $0 === l }) { return }
            if String(describing: type(of: l)) == "PDFPageLayer" {
                out.append(l)
                return
            }
            for sub in l.sublayers ?? [] { walk(sub) }
        }
        walk(root)
        return out
    }

    private func matchingPageLayer(for pageRect: CGRect, in pageLayers: [CALayer]) -> CALayer? {
        guard let root = layer else { return nil }
        var best: CALayer?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for candidate in pageLayers {
            let f = root.convert(candidate.bounds, from: candidate)
            let dist = abs(f.minX - pageRect.minX) + abs(f.minY - pageRect.minY)
                + abs(f.width - pageRect.width) + abs(f.height - pageRect.height)
            if dist < 4.0 && dist < bestDist {
                bestDist = dist
                best = candidate
            }
        }
        return best
    }

    private func cachedPageBitmap(
        for page: PDFPage,
        targetPixelWidth: Int,
        targetPixelHeight: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        if cachedSnapshotDocument !== document {
            cachedPageSnapshots.removeAll(keepingCapacity: false)
            cachedSnapshotDocument = document
        }
        let maxDim = 2400
        let scaleDown = max(targetPixelWidth, targetPixelHeight) > maxDim
            ? CGFloat(maxDim) / CGFloat(max(targetPixelWidth, targetPixelHeight))
            : 1.0
        let pw = max(1, Int((CGFloat(targetPixelWidth) * scaleDown).rounded()))
        let ph = max(1, Int((CGFloat(targetPixelHeight) * scaleDown).rounded()))
        let csName = (colorSpace.name as String?) ?? "rgb"
        let key = "\(ObjectIdentifier(page).hashValue):\(page.rotation):\(pw)x\(ph):\(csName)"
        if let hit = cachedPageSnapshots[key] { return hit }

        let size = PDFReaderController.rotatedPageSize(for: page)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              let ctx = CGContext(
                data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        ctx.saveGState()
        // Draw edge-to-edge into 0..pw × 0..ph with zero sub-pixel offset.
        ctx.scaleBy(x: CGFloat(pw) / size.width, y: CGFloat(ph) / size.height)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
        guard let img = ctx.makeImage() else { return nil }
        if cachedPageSnapshots.count >= 8 { cachedPageSnapshots.removeAll(keepingCapacity: true) }
        cachedPageSnapshots[key] = img
        return img
    }

    func installDisplayModeCover(for anchorPages: [PDFPage]? = nil) {
        guard bounds.width > 10, bounds.height > 10,
              let root = layer else { return }
        let pages = (anchorPages?.isEmpty == false) ? anchorPages! : visiblePages
        guard !pages.isEmpty else { return }

        let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let colorSpace = window?.colorSpace?.cgColorSpace
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let pageLayers = findPDFPageLayers()

        var newEntries: [(parent: CALayer, cover: CALayer)] = []
        var firstSnapshot: CGImage?
        for page in pages.prefix(2) {
            let pageRect = convert(page.bounds(for: .cropBox), from: page)
            guard pageRect.width > 2, pageRect.height > 2, pageRect.intersects(bounds) else { continue }
            let pw = max(1, Int((pageRect.width * backing).rounded()))
            let ph = max(1, Int((pageRect.height * backing).rounded()))
            guard let img = cachedPageBitmap(
                for: page, targetPixelWidth: pw, targetPixelHeight: ph, colorSpace: colorSpace
            ) else { continue }
            let cover = makeCoverLayer()
            cover.contentsScale = backing
            cover.contents = img
            if let pageLayer = matchingPageLayer(for: pageRect, in: pageLayers) {
                // Direct child of PDFPageLayer: 0.000pt exact alignment with PDFPageLayer's bounds,
                // GPU transform, shadows, and white-paper backing (zero edge shift possible).
                cover.frame = pageLayer.bounds
                newEntries.append((pageLayer, cover))
            } else {
                // Fallback when PDFKit hasn't created a PDFPageLayer yet at 0ms (e.g. Page > 1 Single -> Continuous).
                cover.frame = pageRect
                newEntries.append((root, cover))
            }
            if firstSnapshot == nil { firstSnapshot = img }
        }
        guard !newEntries.isEmpty else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for old in transitionCoverLayers { old.removeFromSuperlayer() }
        for entry in newEntries { entry.parent.addSublayer(entry.cover) }
        CATransaction.commit()
        transitionCoverLayers = newEntries.map(\.cover)
        transitionCoverSnapshot = firstSnapshot
        isShowingTransitionCover = true
    }

    func hasReadyPDFTiles() -> Bool {
        guard let root = layer else { return false }
        var pageCount = 0
        var totalTiles = 0
        var readyTiles = 0
        func walk(_ l: CALayer) {
            if transitionCoverLayers.contains(where: { $0 === l }) { return }
            let name = String(describing: type(of: l))
            if name == "PDFPageLayer" { pageCount += 1 }
            if name.contains("Tile") {
                totalTiles += 1
                if l.contents != nil { readyTiles += 1 }
            }
            for sub in l.sublayers ?? [] { walk(sub) }
        }
        walk(root)
        return pageCount > 0 && totalTiles > 0 && readyTiles == totalTiles
    }

    func scheduleDisplayModeCoverRemoval(minHoldMilliseconds: Int = 50) {
        guard isShowingTransitionCover else { return }
        transitionCoverTask?.cancel()
        transitionCoverTask = Task { @MainActor [weak self] in
            // Wait a few frames first so PDFKit's async relayout/tile swap has begun and settled;
            // the page-only P3 cover is pixel-identical so holding briefly is invisible.
            try? await Task.sleep(for: .milliseconds(max(50, minHoldMilliseconds)))
            for _ in 0..<30 {
                guard let self, !Task.isCancelled else { return }
                if self.hasReadyPDFTiles() {
                    self.clearDisplayModeCover()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            self?.clearDisplayModeCover()
        }
    }

    func clearDisplayModeCover() {
        transitionCoverTask?.cancel()
        transitionCoverTask = nil
        guard isShowingTransitionCover || !transitionCoverLayers.isEmpty || transitionCoverSnapshot != nil else { return }
        isShowingTransitionCover = false
        transitionCoverSnapshot = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for cover in transitionCoverLayers {
            cover.contents = nil
            cover.removeFromSuperlayer()
        }
        transitionCoverLayers.removeAll()
        CATransaction.commit()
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
    }

    override func layout() {
        super.layout()
        pinShortDocumentToTop()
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

        // Unmodified Left / Right switch assets in the folder (not swallowed by PDFView),
        // unless an NSTextView field editor inside a PDF form currently owns input.
        if semanticMods.isEmpty && !(window?.firstResponder is NSTextView) {
            if event.keyCode == 123 { onStepAsset?(-1); return }
            if event.keyCode == 124 { onStepAsset?(1); return }
        }

        // Up / Down / Page Up / Page Down / Home / End navigate PDF pages natively.
        super.keyDown(with: event)
    }
}

struct PDFViewRepresentable: NSViewRepresentable {
    let controller: PDFReaderController
    let zoomScale: Double
    let onStepAsset: (Int) -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeNSView(context: Context) -> AssetPDFView {
        let view = AssetPDFView()
        view.displayMode = controller.effectivePDFDisplayMode
        view.displaysAsBook = controller.displaysAsBook
        view.onStepAsset = onStepAsset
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
        pdfView.onStepAsset = onStepAsset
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
        nsView.clearDisplayModeCover()
        nsView.onStepAsset = nil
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
    var onStepAsset: (Int) -> Void = { _ in }
    var onEscape: () -> Void = {}

    var body: some View {
        ZStack(alignment: .top) {
            StudioTheme.bgDarkroom

            if controller.document != nil {
                PDFViewRepresentable(
                    controller: controller,
                    zoomScale: zoomScale,
                    onStepAsset: onStepAsset,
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
                    Button("Open in Preview") { controller.openInPreview() }
                        .buttonStyle(.plain)
                        .font(StudioTheme.ui(12, weight: .medium))
                        .foregroundStyle(StudioTheme.bgCanvas)
                        .padding(.horizontal, 12)
                        .frame(height: StudioTheme.controlHeight)
                        .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !isChromeless && controller.isSearchVisible {
                LightboxPDFSearchBar(controller: controller)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .offset(y: -6)))
                    .zIndex(4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.14), value: controller.isSearchVisible)
    }
}

struct PDFSidebarView: View {
    @Bindable var controller: PDFReaderController
    let library: LibraryStore
    var deferThumbRender: Bool = false

    @ViewBuilder
    private func sidebarTabButton(_ tab: PDFSidebarTab) -> some View {
        let isSelected = controller.sidebarTab == tab
        Button {
            controller.sidebarTab = tab
        } label: {
            Text(tab.label)
                .font(StudioTheme.ui(11, weight: isSelected ? .medium : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isSelected ? StudioTheme.bgChip : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        let sidebarWidth = min(280, max(210, library.sidebarWidth))
        return VStack(spacing: 0) {
            // Clear the 48pt top chrome (traffic lights + pinned sidebar toggle), matching SidebarView.
            Spacer().frame(height: 48)
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)

            // Match Apple Preview: only show the Pages / Contents switcher when the PDF has bookmarks.
            if controller.hasOutline {
                HStack(spacing: 2) {
                    ForEach(PDFSidebarTab.allCases) { tab in
                        sidebarTabButton(tab)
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
                        withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo(newIndex, anchor: .center) }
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

private struct PDFThumbnailRow: View {
    let controller: PDFReaderController
    let pageIndex: Int
    let isCurrent: Bool
    var deferRender: Bool = false

    @ViewState private var thumbnail: NSImage?
    @ViewState private var isHovered: Bool = false

    private let thumbWidth: CGFloat = 150

    var body: some View {
        let thumbHeight = max(60, min(250, round(thumbWidth / controller.pageAspectRatio(for: pageIndex))))

        Button { controller.goToPage(pageIndex) } label: {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4).fill(StudioTheme.bgSurface)
                    if let image = controller.cachedThumbnail(for: pageIndex) ?? thumbnail {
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
        .task(id: "\(controller.assetID ?? ""):\(pageIndex):\(controller.thumbnailRevision)|\(deferRender)") {
            if let cached = controller.cachedThumbnail(for: pageIndex) {
                thumbnail = cached
                return
            }
            thumbnail = nil
            guard !deferRender else { return }
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled else { return }
            let rendered = await controller.renderAndCacheThumbnailAsync(for: pageIndex, pixelWidth: thumbWidth * 2)
            guard !Task.isCancelled else { return }
            thumbnail = rendered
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
                }
            }
            .padding(.leading, 8 + CGFloat(item.depth) * 12)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isCurrent ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                .frame(width: 196)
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
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(disabled ? StudioTheme.textMuted.opacity(0.5) : StudioTheme.textSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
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
            .studioTooltip("PDF View Options", alignment: .trailing)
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
        .studioTooltip("Jump to Page", alignment: .trailing)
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
