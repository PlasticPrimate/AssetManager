import AppKit
import PDFKit

private struct SendablePDFBox<Value>: @unchecked Sendable {
    let value: Value
}

/// A parsed PDF document plus its first visible sidebar page thumbnails kept warm in RAM so
/// opening a selected PDF, re-opening a recent PDF, or stepping to the next PDF feels instant.
@MainActor
final class PDFPreloadedEntry {
    let assetID: String
    let url: URL
    let dateModified: Date?
    let document: PDFDocument
    let pageCount: Int
    let title: String?
    let author: String?
    let firstPageSizePoints: CGSize
    let outlineItems: [PDFOutlineItem]
    var thumbnails: [Int: NSImage]

    init(
        assetID: String,
        url: URL,
        dateModified: Date?,
        document: PDFDocument,
        title: String?,
        author: String?,
        firstPageSizePoints: CGSize,
        outlineItems: [PDFOutlineItem],
        thumbnails: [Int: NSImage] = [:]
    ) {
        self.assetID = assetID
        self.url = url
        self.dateModified = dateModified
        self.document = document
        self.pageCount = document.pageCount
        self.title = title
        self.author = author
        self.firstPageSizePoints = firstPageSizePoints
        self.outlineItems = outlineItems
        self.thumbnails = thumbnails
    }

    func matches(url: URL, dateModified: Date?) -> Bool {
        guard self.url == url else { return false }
        if let expected = dateModified, let cached = self.dateModified {
            return abs(expected.timeIntervalSinceReferenceDate - cached.timeIntervalSinceReferenceDate) < 0.001
        }
        return true
    }
}

enum PDFDocumentLoadOutcome {
    case ready(PDFPreloadedEntry)
    case locked
    case failed
}

/// Strictly bounded LRU cache (default 3 documents) for intent-based PDF preloading:
/// - Single-clicking a PDF in the grid (immediate on local SSD, 220ms dwell debounce on NAS)
/// - Coalescing in-flight parses so click 2 / Space joins click 1 instead of reading the file twice
/// - Keeping the last few opened PDFs and the next PDF neighbor warm without hammering a NAS
@MainActor
final class PDFPreloadCache {
    static let shared = PDFPreloadCache()

    /// Dwell delay before warming a selected NAS PDF so rapid arrow-keying reads zero files over SMB.
    nonisolated static let nasSelectionDwellMilliseconds: Int = 220
    /// Default number of sidebar thumbnails warmed serially off-main (matches the visible sidebar height).
    nonisolated static let defaultSidebarWarmCount: Int = 8
    /// Sidebar thumbnail pixel width (matches `PDFThumbnailRow`'s 150pt × 2x Retina).
    nonisolated static let sidebarThumbPixelWidth: CGFloat = 300

    let maxEntries: Int
    private var entries: [String: PDFPreloadedEntry] = [:]
    /// Oldest -> newest assetIDs for O(1)-ish bounded LRU eviction (maxEntries is tiny, <= 5).
    private var lruOrder: [String] = []
    private var inFlightLoads: [String: (url: URL, dateModified: Date?, task: Task<PDFDocumentLoadOutcome, Never>)] = [:]
    private var thumbWarmTasks: [String: Task<Void, Never>] = [:]

    /// Count of actual `PDFDocument(url:)` parses performed (exposed for deterministic coalescing tests).
    private(set) var parseCount: Int = 0

    init(maxEntries: Int = 3) {
        self.maxEntries = max(1, maxEntries)
    }

    var cachedCount: Int { entries.count }

    /// Fast 0ms synchronous cache lookup; refreshes LRU recency on hit and evicts stale URL/mtime entries.
    func syncEntry(for assetID: String, url: URL, dateModified: Date? = nil) -> PDFPreloadedEntry? {
        guard let existing = entries[assetID] else { return nil }
        guard existing.matches(url: url, dateModified: dateModified) else {
            remove(assetID: assetID)
            return nil
        }
        touchLRU(assetID)
        return existing
    }

    /// Parses (or joins an in-flight parse of) a PDF off-main and stores it in the bounded LRU cache.
    func loadDocument(
        url: URL,
        assetID: String,
        dateModified: Date? = nil,
        priority: TaskPriority = .userInitiated
    ) async -> PDFDocumentLoadOutcome {
        if let hit = syncEntry(for: assetID, url: url, dateModified: dateModified) {
            return .ready(hit)
        }
        if let inflight = inFlightLoads[assetID],
           inflight.url == url,
           Self.datesMatch(inflight.dateModified, dateModified) {
            return await inflight.task.value
        }

        let task = Task<PDFDocumentLoadOutcome, Never>(priority: priority) { [weak self] in
            let boxed = await Task.detached(priority: priority) {
                SendablePDFBox(value: PDFDocument(url: url))
            }.value
            guard let self else { return .failed }
            self.parseCount += 1
            guard let doc = boxed.value else { return .failed }
            if doc.isLocked { return .locked }
            guard doc.pageCount > 0 else { return .failed }

            let entry = PDFPreloadedEntry(
                assetID: assetID,
                url: url,
                dateModified: dateModified,
                document: doc,
                title: PDFReaderController.trimmedAttribute(doc, key: .titleAttribute),
                author: PDFReaderController.trimmedAttribute(doc, key: .authorAttribute),
                firstPageSizePoints: PDFReaderController.rotatedPageSize(for: doc.page(at: 0)),
                outlineItems: PDFReaderController.flattenOutline(doc.outlineRoot, in: doc)
            )
            self.store(entry)
            return .ready(entry)
        }

        inFlightLoads[assetID] = (url: url, dateModified: dateModified, task: task)
        let outcome = await task.value
        if inFlightLoads[assetID]?.url == url {
            inFlightLoads.removeValue(forKey: assetID)
        }
        return outcome
    }

    /// Quietly warms a PDF document AND its first visible sidebar page thumbnails off-main.
    @discardableResult
    func preload(
        url: URL,
        assetID: String,
        dateModified: Date? = nil,
        sidebarThumbCount: Int = PDFPreloadCache.defaultSidebarWarmCount,
        priority: TaskPriority = .utility
    ) async -> PDFPreloadedEntry? {
        guard !Task.isCancelled else { return nil }
        guard case .ready(let entry) = await loadDocument(
            url: url, assetID: assetID, dateModified: dateModified, priority: priority
        ) else { return nil }
        guard !Task.isCancelled else { return entry }
        if sidebarThumbCount > 0, entry.pageCount > 1 {
            await warmSidebarThumbnails(for: entry, count: sidebarThumbCount)
        }
        return entry
    }

    /// Serially renders the first `count` sidebar thumbnails off-main without blocking UI/HeroZoom.
    func warmSidebarThumbnails(
        for entry: PDFPreloadedEntry,
        count: Int = PDFPreloadCache.defaultSidebarWarmCount,
        onRendered: ((Int, NSImage) -> Void)? = nil
    ) async {
        let limit = min(count, entry.pageCount)
        guard limit > 0 else { return }
        let pixelWidth = Self.sidebarThumbPixelWidth
        for index in 0..<limit {
            if Task.isCancelled { return }
            if let existing = entry.thumbnails[index] {
                onRendered?(index, existing)
                continue
            }
            guard let page = entry.document.page(at: index) else { continue }
            let boxedPage = SendablePDFBox(value: page)
            let rendered = await Task.detached(priority: .utility) {
                PDFReaderController.renderPageToWhitePaper(boxedPage.value, maxPixelSize: pixelWidth)
                    .map(SendableImage.init)
            }.value?.nsImage
            if Task.isCancelled { return }
            if let rendered {
                entry.thumbnails[index] = rendered
                onRendered?(index, rendered)
            }
            await Task.yield()
        }
    }

    func storeThumbnail(_ image: NSImage, for assetID: String, pageIndex: Int) {
        entries[assetID]?.thumbnails[pageIndex] = image
    }

    func invalidateThumbnails(for assetID: String) {
        entries[assetID]?.thumbnails.removeAll(keepingCapacity: false)
    }

    func remove(assetID: String) {
        thumbWarmTasks[assetID]?.cancel()
        thumbWarmTasks.removeValue(forKey: assetID)
        entries.removeValue(forKey: assetID)
        lruOrder.removeAll { $0 == assetID }
    }

    func clearAll() {
        for task in thumbWarmTasks.values { task.cancel() }
        thumbWarmTasks.removeAll()
        inFlightLoads.removeAll()
        entries.removeAll()
        lruOrder.removeAll()
    }

    private func store(_ entry: PDFPreloadedEntry) {
        entries[entry.assetID] = entry
        touchLRU(entry.assetID)
        while lruOrder.count > maxEntries {
            let evicted = lruOrder.removeFirst()
            if evicted != entry.assetID {
                thumbWarmTasks[evicted]?.cancel()
                thumbWarmTasks.removeValue(forKey: evicted)
                entries.removeValue(forKey: evicted)
            }
        }
    }

    private func touchLRU(_ assetID: String) {
        lruOrder.removeAll { $0 == assetID }
        lruOrder.append(assetID)
    }

    private static func datesMatch(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case let (d1?, d2?):
            return abs(d1.timeIntervalSinceReferenceDate - d2.timeIntervalSinceReferenceDate) < 0.001
        case (nil, nil):
            return true
        default:
            return false
        }
    }
}
