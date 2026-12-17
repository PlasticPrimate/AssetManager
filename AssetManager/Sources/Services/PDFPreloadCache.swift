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
    /// Immutable source bytes for the active document (when <= 128 MiB) so NAS/disk I/O never
    /// stalls scrolling and `PDFPageCache` can build an isolated background `PDFDocument(data:)`
    /// sharing the same bytes with <1 MiB overhead. Cleared on background LRU entries.
    var sourceData: Data?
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
        sourceData: Data? = nil,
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
        self.sourceData = sourceData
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
    /// Reference-counted active reader checkouts per `assetID` so multiple windows opening the same
    /// PDF never share one mutable `PDFDocument` and active document bytes stay alive across windows.
    private var activeReadersByAssetID: [String: Set<UUID>] = [:]
    private var warmDocumentOwnerByAssetID: [String: UUID] = [:]
    private var activeSourceDataByAssetID: [String: Data] = [:]

    /// Count of actual `PDFDocument(url:)` parses performed (exposed for deterministic coalescing tests).
    private(set) var parseCount: Int = 0

    init(maxEntries: Int = 3) {
        self.maxEntries = max(1, maxEntries)
    }

    var cachedCount: Int { entries.count }

    func activeReaderCount(for assetID: String) -> Int {
        activeReadersByAssetID[assetID]?.count ?? 0
    }

    func activeSourceData(for assetID: String) -> Data? {
        activeSourceDataByAssetID[assetID] ?? entries[assetID]?.sourceData
    }

    /// Checks out a `PDFDocument` for an active reader window:
    /// - The first reader claims the warm `entry.document` at 0ms.
    /// - Any concurrent reader opening the same PDF receives its own distinct `PDFDocument` built
    ///   from shared immutable bytes (or URL), failing closed (`nil`) if reopening fails rather than
    ///   sharing another window's mutable `PDFDocument`.
    func checkoutDocument(for entry: PDFPreloadedEntry, readerID: UUID) -> PDFDocument? {
        let id = entry.assetID
        if warmDocumentOwnerByAssetID[id] == nil || warmDocumentOwnerByAssetID[id] == readerID {
            activeReadersByAssetID[id, default: []].insert(readerID)
            if let data = entry.sourceData {
                activeSourceDataByAssetID[id] = data
            }
            warmDocumentOwnerByAssetID[id] = readerID
            return entry.document
        }
        let bytes = activeSourceDataByAssetID[id] ?? entry.sourceData
        if let bytes, let fresh = PDFDocument(data: bytes) {
            activeReadersByAssetID[id, default: []].insert(readerID)
            activeSourceDataByAssetID[id] = bytes
            return fresh
        }
        if let fresh = PDFDocument(url: entry.url) {
            activeReadersByAssetID[id, default: []].insert(readerID)
            return fresh
        }
        return nil
    }

    /// Upgrades immutable source bytes for an active PDF while keeping all other active windows'
    /// bytes intact (trimming only idle background LRU entries).
    func updateActiveSourceData(_ data: Data, for assetID: String) {
        if activeReadersByAssetID[assetID]?.isEmpty == false {
            activeSourceDataByAssetID[assetID] = data
        }
        entries[assetID]?.sourceData = data
        trimSourceDataExcept(assetID: assetID)
    }

    /// Detaches a mutated warm `PDFDocument` (e.g. rotated in-memory) so future opens start fresh
    /// and unrotated, without disturbing any other active window's `PDFDocument` or `sourceData`.
    func markReaderMutated(assetID: String, readerID: UUID) {
        guard warmDocumentOwnerByAssetID[assetID] == readerID else { return }
        warmDocumentOwnerByAssetID.removeValue(forKey: assetID)
        remove(assetID: assetID)
    }

    /// Releases a reader's checkout when closing a PDF or switching documents.
    func releaseDocument(assetID: String, readerID: UUID, wasMutated: Bool) {
        if warmDocumentOwnerByAssetID[assetID] == readerID {
            warmDocumentOwnerByAssetID.removeValue(forKey: assetID)
            if wasMutated {
                remove(assetID: assetID)
            }
        }
        activeReadersByAssetID[assetID]?.remove(readerID)
        if activeReadersByAssetID[assetID]?.isEmpty == true {
            activeReadersByAssetID.removeValue(forKey: assetID)
            activeSourceDataByAssetID.removeValue(forKey: assetID)
            entries[assetID]?.sourceData = nil
        }
    }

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
    /// When `loadBytesIntoMemory` is true (active reader open), files up to `PDFPageCache.maxActiveFileBytes`
    /// (128 MiB) are read once into immutable `Data` so scrolling never stalls on NAS/disk reads.
    func loadDocument(
        url: URL,
        assetID: String,
        dateModified: Date? = nil,
        priority: TaskPriority = .userInitiated,
        loadBytesIntoMemory: Bool = false
    ) async -> PDFDocumentLoadOutcome {
        if let hit = syncEntry(for: assetID, url: url, dateModified: dateModified) {
            if loadBytesIntoMemory {
                trimSourceDataExcept(assetID: assetID)
            }
            return .ready(hit)
        }
        if let inflight = inFlightLoads[assetID],
           inflight.url == url,
           Self.datesMatch(inflight.dateModified, dateModified) {
            return await inflight.task.value
        }

        let task = Task<PDFDocumentLoadOutcome, Never>(priority: priority) { [weak self] in
            let maxBytes = PDFPageCache.maxActiveFileBytes
            let parsed = await Task.detached(priority: priority) { () -> (doc: SendablePDFBox<PDFDocument?>, data: Data?) in
                if loadBytesIntoMemory,
                   let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                   size > 0, size <= maxBytes,
                   let data = try? Data(contentsOf: url),
                   let doc = PDFDocument(data: data) {
                    return (SendablePDFBox(value: doc), data)
                }
                return (SendablePDFBox(value: PDFDocument(url: url)), nil)
            }.value
            guard let self else { return .failed }
            self.parseCount += 1
            guard let doc = parsed.doc.value else { return .failed }
            if doc.isLocked { return .locked }
            guard doc.pageCount > 0 else { return .failed }

            let entry = PDFPreloadedEntry(
                assetID: assetID,
                url: url,
                dateModified: dateModified,
                document: doc,
                sourceData: parsed.data,
                title: PDFReaderController.trimmedAttribute(doc, key: .titleAttribute),
                author: PDFReaderController.trimmedAttribute(doc, key: .authorAttribute),
                firstPageSizePoints: PDFReaderController.rotatedPageSize(for: doc.page(at: 0)),
                outlineItems: PDFReaderController.flattenOutline(doc.outlineRoot, in: doc)
            )
            if loadBytesIntoMemory {
                self.trimSourceDataExcept(assetID: assetID)
            }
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

    /// Releases raw `sourceData` on idle cached entries while preserving bytes for every active
    /// PDF currently open in any window.
    func trimSourceDataExcept(assetID activeID: String?) {
        for (id, entry) in entries where id != activeID && (activeReadersByAssetID[id]?.isEmpty ?? true) {
            entry.sourceData = nil
        }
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
            url: url, assetID: assetID, dateModified: dateModified, priority: priority, loadBytesIntoMemory: false
        ) else { return nil }
        guard !Task.isCancelled else { return entry }
        if sidebarThumbCount > 0, entry.pageCount > 1 {
            await warmSidebarThumbnails(for: entry, count: sidebarThumbCount)
        }
        return entry
    }

    /// Serially renders the first `count` sidebar thumbnails off-main using an ISOLATED worker
    /// `PDFDocument` (never touching `entry.document` from background threads per Apple's CGPDFDocument
    /// thread-safety requirement).
    func warmSidebarThumbnails(
        for entry: PDFPreloadedEntry,
        count: Int = PDFPreloadCache.defaultSidebarWarmCount,
        onRendered: ((Int, NSImage) -> Void)? = nil
    ) async {
        let limit = min(count, entry.pageCount)
        guard limit > 0 else { return }
        var missing: [Int] = []
        for index in 0..<limit {
            if let existing = entry.thumbnails[index] {
                onRendered?(index, existing)
            } else {
                missing.append(index)
            }
        }
        guard !missing.isEmpty else { return }

        let url = entry.url
        let sourceData = entry.sourceData
        let pixelWidth = Self.sidebarThumbPixelWidth

        let renderedPairs = await Task.detached(priority: .utility) { () -> [(Int, SendableImage)] in
            guard let workerDoc = sourceData.flatMap({ PDFDocument(data: $0) }) ?? PDFDocument(url: url) else {
                return []
            }
            var out: [(Int, SendableImage)] = []
            for idx in missing {
                if Task.isCancelled { break }
                autoreleasepool {
                    if let page = workerDoc.page(at: idx),
                       let img = PDFReaderController.renderPageToWhitePaper(page, maxPixelSize: pixelWidth) {
                        out.append((idx, SendableImage(nsImage: img)))
                    }
                }
            }
            return out
        }.value

        guard !Task.isCancelled else { return }
        for (idx, wrapped) in renderedPairs {
            entry.thumbnails[idx] = wrapped.nsImage
            onRendered?(idx, wrapped.nsImage)
        }
    }

    func storeThumbnail(_ image: NSImage, for assetID: String, pageIndex: Int) {
        // Only retain the initial visible sidebar slice in the preload dictionary so scrolling
        // through 200-page PDFs never grows an uncapped thumbnail map; deeper pages stay bounded
        // inside PDFReaderController's cost-capped NSCache and PDFPageCache's 32 MiB preview budget.
        guard pageIndex >= 0 && pageIndex < Self.defaultSidebarWarmCount else { return }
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
        activeReadersByAssetID.removeAll()
        warmDocumentOwnerByAssetID.removeAll()
        activeSourceDataByAssetID.removeAll()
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
