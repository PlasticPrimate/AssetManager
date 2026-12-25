import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let assetManagerID = UTType(exportedAs: "com.atelier.assetmanager.asset-id", conformingTo: .utf8PlainText)
    static let librarySidebarItem = UTType(exportedAs: "com.atelier.assetmanager.library-sidebar-item", conformingTo: .utf8PlainText)
}

extension NSPasteboard.PasteboardType {
    static let assetManagerID = NSPasteboard.PasteboardType("com.atelier.assetmanager.asset-id")
}

/// Isolated drag state controller so individual AssetTileViews never re-render when drag hover targets change.
@MainActor
@Observable
final class GridDragController {
    struct LiftedCompanion: Identifiable {
        let id: String
        let image: NSImage?
        /// Home frame in grid layout coordinates (matches `sourceFrame`), so `layoutOrigin + homeLayoutFrame`
        /// stays accurate even if the grid scrolled during the drag.
        let homeLayoutFrame: CGRect
        /// Fanned deck offset relative to the lead card's origin when gathered.
        let stackOffset: CGSize
        /// Fanned deck rotation in degrees when gathered.
        let stackRotation: Double
        /// True for cards beyond the top 4 fanned deck cards: they fly into the stack center and tuck
        /// invisibly under the deck, then emerge and fly back home on release.
        let tucksUnderDeck: Bool
    }

    var draggingID: String?
    /// All asset IDs carried by the active drag (1 for single drag, >1 when dragging a multi-selection).
    var draggedAssetIDs: [String] = []
    var isMultiDrag: Bool { draggedAssetIDs.count > 1 }
    var sourceFrame: CGRect?
    /// Empty-slot outlines for companion cards lifted into a multi-drag stack.
    var companionSourceFrames: [CGRect] = []
    var targetIndex: Int?
    var targetColumn: Int?
    var landingFrame: CGRect?

    // MARK: Atelier-style lifted tile (drawn by the app, not by the system drag image)
    /// The tile hidden in the grid while its lifted copy is carried.
    var hiddenID: String?
    /// All tiles hidden in the grid while lifted (lead card + fanned companions in multi-drag).
    var hiddenIDs: Set<String> = []
    /// Trailing cards that flock from their grid slots into a fanned deck behind the lead card.
    var liftedCompanions: [LiftedCompanion] = []
    var liftImage: NSImage?
    var liftSize: CGSize = .zero
    /// Pointer travel since mouse-down, in SwiftUI points (y down). Changes on every mouse move:
    /// only `LiftedTileLayer` reads it, so nothing else re-renders.
    var dragDelta: CGSize = .zero
    var isOutsideWindow = false
    /// When set, the lifted tile glides here (global coordinates) and straightens out.
    var settleTarget: CGRect?
    /// Lead card's global origin at the moment release/settle begins (anchors companion fan-back).
    var settleStartOrigin: CGPoint?
    /// Global origin of the tile when it was picked up.
    var liftStartOrigin: CGPoint = .zero
    /// Where on the tile it was grabbed (0–1), as a fraction of its size.
    var liftGrabAnchor: UnitPoint = .center
    /// Size of the small file preview macOS shows once the picture leaves the window.
    var compactSize: CGSize = CGSize(width: 112, height: 112)

    /// Ephemeral ghost absorbing into the cursor tip after an accepted sidebar drop (only `DropAbsorbLayer` reads this).
    var dropAbsorbGhost: DropAbsorbGhost? = nil
    @ObservationIgnored var dropAbsorbClearTask: Task<Void, Never>?
    /// Cached global origin of the window-level `LiftedTileLayer` (not observed).
    @ObservationIgnored var windowLayerOrigin: CGPoint = .zero
    /// Live interpolated sidebar-shrink progress (`0...1`) written per frame by `LiftedTileBody`
    /// so mid-shrink sidebar drops and window exits match the exact on-screen card size.
    @ObservationIgnored var liveSidebarProgress: CGFloat = 0
    /// Live lifted lead-card visual state in global coordinates, updated per frame during drag.
    @ObservationIgnored var liveVisualState: DragVisualState?
    /// Snapshot locked at release so `LiftedTileBody` interpolates every settle property cleanly.
    @ObservationIgnored var settleStartState: DragVisualState?
    /// Whether the dragged lead card is selected so its resting focus ring can fade in on touchdown.
    @ObservationIgnored var leadWasSelected: Bool = false

    /// The small "file" preview used outside the window. Shared by the system drag image and the lifted
    /// tile, so the tile can shrink to exactly this before handing over.
    static func compactPreviewSize(tileWidth: CGFloat, aspectRatio: CGFloat) -> CGSize {
        let w = min(124, max(80, tileWidth * 0.48))
        return CGSize(width: w, height: w / max(0.45, min(2.2, aspectRatio)))
    }
    /// Global origin of AssetGalleryLayout, updated on scroll/resize. Not observed.
    @ObservationIgnored var layoutOrigin: CGPoint = .zero
    /// Visible area of the grid (global coordinates), updated on resize. Not observed.
    @ObservationIgnored var gridViewport: CGRect = .zero
    /// While the carried copy glides into its slot it is cut off at the grid's edges, like a real tile.
    var settleClip: CGRect?
    @ObservationIgnored var didCommit = false
    @ObservationIgnored var settleToken = UUID()

    /// Neighbours sliding aside during reorder stay brisk; the released card settling back onto the board
    /// uses `GridMotion.dragSettle` (400ms CSS ease, zero overshoot) so the diagonal lift tilt straightens
    /// seamlessly all the way into touchdown instead of snapping straight mid-air.
    static var reorderMotion: Animation? {
        StudioMotion.shouldReduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)
    }
    /// When the real tile reappears under the carried copy if animation completion hasn't already fired.
    static let settleDuration: Double = 0.52

    var snapshotIDs: [String] = []
    var snapshotRatios: [CGFloat] = []
    @ObservationIgnored var snapshotTrueRatios: [CGFloat] = []
    var snapshotSizes: [CGSize] = []
    var snapshotSeeds: [UInt64] = []
    var snapshotRoles: [Int] = []
    /// Masonry: each picture's column when the drag began. A move changes only the moved picture's.
    var snapshotHints: [Int] = []
    @ObservationIgnored var snapshotMasonryPlan: AssetGalleryLayout.MasonryResizePlan? = nil
    var snapshotFrames: [CGRect] = []
    @ObservationIgnored var snapshotMaxY: CGFloat = 0
    var snapshotColumns: Int = 4
    var snapshotMode: GridViewMode = .masonry
    var snapshotWidth: CGFloat = 1000
    var sourceIndex: Int?

    // MARK: Edge scrolling (like Atelier): near the grid's top/bottom edge the grid scrolls, after a short hold.
    /// Scroll offset and its maximum, kept current by the grid. Not observed.
    @ObservationIgnored var scrollOffsetY: CGFloat = 0
    /// Height of the grid laid out at the settled width (see `GridContent`), used to translate the live
    /// scroll position while the width is still changing.
    @ObservationIgnored var settledContentHeight: CGFloat = 0
    @ObservationIgnored var maxScrollOffsetY: CGFloat = 0
    /// Scrolls the grid to a y offset (set by the grid).
    @ObservationIgnored var scrollToY: ((CGFloat) -> Void)?
    /// Last built settled-coordinate window, used by hysteresis so window resizes never thrash `GridContent`.
    @ObservationIgnored var builtWindow: GridWindow?
    /// Last scroll target applied by `keepTopCard`, so manual user scrolls clear stale `resizeAnchor`.
    @ObservationIgnored var lastResizeScrollY: CGFloat?
    /// Runs a change that re-cuts the grid (Mosaic − and +) and scrolls along with the picture, so it
    /// keeps its height on screen and you never lose sight of it (set by the grid).
    @ObservationIgnored var followPicture: ((String, () -> Void) -> Void)?
    /// Scrolls the grid, without animating, so a picture's whole card shows; returns target scroll Y
    /// if a scroll started, or nil if it already showed (set by the grid).
    @ObservationIgnored var revealPicture: ((String) -> CGFloat?)?
    /// Keeps the top card in place while the grid's width changes (set by the grid):
    /// from width, to width, columns.
    @ObservationIgnored var keepTopCard: ((CGFloat, CGFloat, Int) -> Void)?
    /// Keeps the top card in place across a new layout (set by the grid; called with the old layout the
    /// moment the layout changes, so the scroll starts in the same frame and on the same spring as the
    /// cards' glide).
    @ObservationIgnored var keepTopCardAcrossMode: ((GridViewMode) -> Void)?
    /// A new column count: crossfades to it around the top card (set by the grid). From columns, to
    /// columns, and the change itself, which the grid runs at the right moment.
    @ObservationIgnored var crossfadeColumns: ((Int, Int, () -> Void) -> Void)?

    /// Currently hovered card & Mosaic −/+ step, managed by the single grid interaction overlay
    /// (zero per-card `.onHover` / `.onContinuousHover` tracking areas).
    var hoveredID: String? = nil
    var hoveredStep: Int? = nil
    /// Bumped only when a programmatic scroll (e.g. Mosaic −/+ `followPicture`) moves the viewport
    /// while a card remains hovered, so viewport-hosted `GridHoverOverlay` stays aligned.
    var hoverViewportVersion: Int = 0

    /// Weak-lifecycle registry of the exact `NSImage` currently displayed by each mounted `AssetTileView`,
    /// so dragging or zooming a card always carries its sharpest on-screen pixels even if `ThumbnailCache`'s
    /// 64-slot 1,600px RAM cache already evicted it (restoring the v0.5.120 / commit 208568b guarantee).
    /// Tracks currently mounted `AssetTileView` IDs so `AssetTileView.init` skips redundant
    /// `ThumbnailCache` RAM lookups when SwiftUI re-evaluates `GridContent.body` for already-mounted tiles.
    @ObservationIgnored var mountedTileIDs: Set<String> = []

    @ObservationIgnored var displayedImages: [String: NSImage] = [:]

    func noteDisplayedImage(_ image: NSImage?, for id: String) {
        guard let image else { return }
        if displayedImages[id] == nil && displayedImages.count >= 180 {
            // Drop off-screen entries first so currently mounted visible tiles never lose their image.
            let staleKeys = displayedImages.keys.filter { !mountedTileIDs.contains($0) }
            for key in staleKeys {
                displayedImages.removeValue(forKey: key)
            }
            // If still above the hard ceiling (e.g. >320 simultaneously mounted tiles), trim only excess.
            if displayedImages.count >= 320 {
                let excess = displayedImages.count - 319
                var removed = 0
                for key in displayedImages.keys where key != id {
                    displayedImages.removeValue(forKey: key)
                    removed += 1
                    if removed >= excess { break }
                }
            }
        }
        displayedImages[id] = image
    }

    func clearDisplayedImage(for id: String) {
        displayedImages.removeValue(forKey: id)
    }

    /// Returns the exact image the card is currently displaying on screen (falling back to RAM cache
    /// only if unavailable) so picking up and placing a card never pops or desharpens on handoff.
    func dragImage(for item: AssetItem) -> NSImage? {
        displayedImages[item.id]
            ?? ThumbnailCache.shared.syncPreviewImage(for: item)
            ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)
    }

    /// Returns the sharpest available image for hero-zooming into the Lightbox: prefers whichever is
    /// higher resolution between what the card is visibly showing and `ThumbnailCache`'s RAM cache.
    func bestZoomImage(for item: AssetItem) -> NSImage? {
        let onScreen = displayedImages[item.id]
        let cached = ThumbnailCache.shared.syncPreviewImage(for: item)
        if let onScreen, let cached {
            let onScreenMax = max(onScreen.size.width, onScreen.size.height)
            let cachedMax = max(cached.size.width, cached.size.height)
            return onScreenMax >= cachedMax ? onScreen : cached
        }
        return onScreen ?? cached ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)
    }

    /// Cards hidden in the grid during a rearrange because they fade instead of gliding: a copy pinned
    /// to the screen fades in their place (see GridScroller.glideRearrange). Changes twice per rearrange.
    var glideHidden: Set<String> = []
    /// Until when the current rearrange counts (its glide's length).
    @ObservationIgnored var switchUntil: Date = .distantPast
    /// Cards on screen before or after a rearrange (layout switch or column change), kept built for the
    /// whole glide and decided in the same moment as the change. Further down the page the grid also
    /// scrolls, and building only around the new scroll spot, a frame late, left cards that were on screen
    /// missing at the start and made late ones pop in instead of gliding; at the top nothing scrolls, so
    /// it never happened there.
    @ObservationIgnored var glideKeepBuilt: Set<String> = []
    /// The glide in progress (see GridScroller.glideScroll): where the scroll started and should land, until
    /// when, and whether the landing spot has been asked for again after the page grew.
    @ObservationIgnored var glideFromY: CGFloat = 0
    @ObservationIgnored var glideToY: CGFloat = 0
    @ObservationIgnored var glideExpectedMaxY: CGFloat = 0
    @ObservationIgnored var glideUntil: Date = .distantPast
    @ObservationIgnored var glideRetriesLeft: Int = 0
    /// Last monotonic timestamp of a real user scroll (distinguishes active fast scrolls from stationary/size-change).
    @ObservationIgnored var lastScrollEventTime: TimeInterval = 0
    /// Monotonic deadline after a grid size or layout change during which 1,600px upgrades start with 0ms delay.
    @ObservationIgnored var recentSizeChangeUntil: TimeInterval = 0

    var isScrollingActively: Bool {
        (ProcessInfo.processInfo.systemUptime - lastScrollEventTime) < 0.14
    }

    var isRecentSizeChange: Bool {
        ProcessInfo.processInfo.systemUptime < recentSizeChangeUntil
    }

    /// The card held in place during a resize, and how far down its own height the view's top edge sits
    /// (negative: the card starts below the edge). Kept until the resizing stops, so it can't drift.
    @ObservationIgnored var resizeAnchor: (id: String, ratio: CGFloat)?
    /// Card indices kept mounted around the resize anchor while the window changes size so separate
    /// contentSize / contentOffset passes during maximize or full screen can never black out the grid.
    @ObservationIgnored var resizeKeepIndices: Set<Int> = []
    @ObservationIgnored var resizeKeepUntil: Date = .distantPast

    /// Shared 1-slot live-width layout cache between `keepTopCard` and `AssetGalleryLayout` so
    /// Mosaic/Justified never compute all N frames twice on the same window-resize frame.
    final class LiveResizeLayoutBox: @unchecked Sendable {
        private let lock = NSLock()
        private var listVersion: Int = -1
        private var mode: GridViewMode = .masonry
        private var columns: Int = 0
        private var columnMemoryVersion: Int = 0
        private var mosaicRolesVersion: Int = 0
        private var width: CGFloat = -1
        private var result = AssetGalleryLayout.LayoutResult(frames: [], totalHeight: 0)

        func lookup(
            listVersion: Int,
            mode: GridViewMode,
            columns: Int,
            columnMemoryVersion: Int = 0,
            mosaicRolesVersion: Int = 0,
            width: CGFloat,
            count: Int
        ) -> AssetGalleryLayout.LayoutResult? {
            lock.lock(); defer { lock.unlock() }
            guard self.listVersion == listVersion,
                  self.mode == mode,
                  self.columns == columns,
                  self.columnMemoryVersion == columnMemoryVersion,
                  self.mosaicRolesVersion == mosaicRolesVersion,
                  abs(self.width - width) < 0.25,
                  self.result.frames.count == count else { return nil }
            return result
        }

        func store(
            listVersion: Int,
            mode: GridViewMode,
            columns: Int,
            columnMemoryVersion: Int = 0,
            mosaicRolesVersion: Int = 0,
            width: CGFloat,
            result: AssetGalleryLayout.LayoutResult
        ) {
            lock.lock(); defer { lock.unlock() }
            self.listVersion = listVersion
            self.mode = mode
            self.columns = columns
            self.columnMemoryVersion = columnMemoryVersion
            self.mosaicRolesVersion = mosaicRolesVersion
            self.width = width
            self.result = result
        }

        func clear() {
            lock.lock(); defer { lock.unlock() }
            self.listVersion = -1
            self.width = -1
            self.result = AssetGalleryLayout.LayoutResult(frames: [], totalHeight: 0)
        }
    }
    @ObservationIgnored let liveResizeBox = LiveResizeLayoutBox()

    /// Per-list layout inputs computed ONCE per `listVersion`, reused across all column counts,
    /// widths, and layout modes so scaling and resizing never remap or hash thousands of items.
    final class ItemLayoutInputs {
        let listVersion: Int
        let ids: [String]
        let indexByID: [String: Int]
        let ratios: [CGFloat]
        var pixelSizes: [CGSize]?
        var trueRatios: [CGFloat]?
        var seeds: [UInt64]?

        init(items: [AssetItem], listVersion: Int) {
            self.listVersion = listVersion
            var ids: [String] = []
            ids.reserveCapacity(items.count)
            var indexByID: [String: Int] = [:]
            indexByID.reserveCapacity(items.count)
            var ratios: [CGFloat] = []
            ratios.reserveCapacity(items.count)
            for (i, item) in items.enumerated() {
                ids.append(item.id)
                indexByID[item.id] = i
                ratios.append(item.aspectRatio)
            }
            self.ids = ids
            self.indexByID = indexByID
            self.ratios = ratios
        }

        func ensuredPixelSizes(for items: [AssetItem]) -> [CGSize] {
            if let pixelSizes, pixelSizes.count == items.count { return pixelSizes }
            let computed = items.map(\.pixelSize)
            self.pixelSizes = computed
            return computed
        }

        func ensuredTrueRatios(for items: [AssetItem]) -> [CGFloat] {
            if let trueRatios, trueRatios.count == items.count { return trueRatios }
            let sizes = ensuredPixelSizes(for: items)
            let computed = AssetGalleryLayout.trueRatios(pixelSizes: sizes, aspectRatios: ratios, count: items.count)
            self.trueRatios = computed
            return computed
        }

        func ensuredSeeds(for items: [AssetItem]) -> [UInt64] {
            if let seeds, seeds.count == items.count { return seeds }
            let computed = items.map(\.layoutSeed)
            self.seeds = computed
            return computed
        }
    }

    /// Cached settled-width grid layout so scrolling half a screen or sliding between column counts
    /// never recomputes frames, aspect ratios, Mosaic roles, or Masonry column hints for the whole folder.
    struct CachedGridLayout {
        struct Key: Equatable {
            let listVersion: Int
            let mode: GridViewMode
            let columns: Int
            let width: CGFloat
            let columnMemoryVersion: Int
            let mosaicRolesVersion: Int
        }
        let key: Key
        let indexByID: [String: Int]
        let ratios: [CGFloat]
        let trueRatios: [CGFloat]
        let sizes: [CGSize]
        let seeds: [UInt64]
        let roles: [Int]
        let tileRoles: [Int]
        let hints: [Int]
        let fastMosaicCacheKey: Int?
        let masonryPlan: AssetGalleryLayout.MasonryResizePlan?
        let mosaicPlan: AssetGalleryLayout.MosaicResizePlan?
        let result: AssetGalleryLayout.LayoutResult
    }
    private static let maxLRUEntries = 16
    private static let maxLRUItems = 120_000

    @ObservationIgnored var cachedLayout: CachedGridLayout?
    @ObservationIgnored var cachedInputs: ItemLayoutInputs?
    @ObservationIgnored private var cachedInputsLRU: [ItemLayoutInputs] = []
    @ObservationIgnored private var cachedLayoutLRU: [CachedGridLayout] = []
    @ObservationIgnored nonisolated(unsafe) private var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored var crossfadeBuiltIndices: [Int] = []
    @ObservationIgnored private var mosaicPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var mosaicPrewarmTag: (listVersion: Int, mosaicRolesVersion: Int)?
    @ObservationIgnored let scrollSpeedGate = ScrollSpeedGate()
    @ObservationIgnored var lastScrollYForPreheat: CGFloat = -.infinity
    @ObservationIgnored var lastPreheatTime: TimeInterval = 0
    @ObservationIgnored var preheatTrailingTask: Task<Void, Never>?
    @ObservationIgnored var scrollDirection: CGFloat = 1

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        self.memoryPressureSource = source
    }

    deinit {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
    }

    func handleMemoryPressure() {
        if let activeInputs = cachedInputs {
            cachedInputsLRU = [activeInputs]
        } else if let first = cachedInputsLRU.first {
            cachedInputsLRU = [first]
        } else {
            cachedInputsLRU.removeAll(keepingCapacity: false)
        }
        if let activeLayout = cachedLayout {
            cachedLayoutLRU = [activeLayout]
        } else if let first = cachedLayoutLRU.first {
            cachedLayoutLRU = [first]
        } else {
            cachedLayoutLRU.removeAll(keepingCapacity: false)
        }
        liveResizeBox.clear()
        if !displayedImages.isEmpty {
            displayedImages = displayedImages.filter { mountedTileIDs.contains($0.key) }
        }
    }

    private func trimInputsLRU() {
        var total = cachedInputsLRU.reduce(0) { $0 + $1.ids.count }
        while cachedInputsLRU.count > 1 && (cachedInputsLRU.count > Self.maxLRUEntries || total > Self.maxLRUItems) {
            let evicted = cachedInputsLRU.removeLast()
            total -= evicted.ids.count
        }
    }

    private func trimLayoutLRU() {
        var total = cachedLayoutLRU.reduce(0) { $0 + $1.result.frames.count }
        while cachedLayoutLRU.count > 1 && (cachedLayoutLRU.count > Self.maxLRUEntries || total > Self.maxLRUItems) {
            if let active = cachedLayout, cachedLayoutLRU.last?.key == active.key, cachedLayoutLRU.count > 2 {
                let evicted = cachedLayoutLRU.remove(at: cachedLayoutLRU.count - 2)
                total -= evicted.result.frames.count
            } else {
                let evicted = cachedLayoutLRU.removeLast()
                total -= evicted.result.frames.count
            }
        }
    }

    static func mosaicCacheKey(listVersion: Int, columns: Int, mosaicRolesVersion: Int) -> Int {
        var h = Hasher()
        h.combine(0x4D4F_5341)
        h.combine(listVersion)
        h.combine(columns)
        h.combine(mosaicRolesVersion)
        return h.finalize()
    }

    func layoutInputs(for items: [AssetItem], listVersion: Int) -> ItemLayoutInputs {
        if let existing = cachedInputs, existing.listVersion == listVersion, existing.ids.count == items.count {
            return existing
        }
        if let hitIdx = cachedInputsLRU.firstIndex(where: { $0.listVersion == listVersion && $0.ids.count == items.count }) {
            let hit = cachedInputsLRU[hitIdx]
            if hitIdx > 0 {
                cachedInputsLRU.remove(at: hitIdx)
                cachedInputsLRU.insert(hit, at: 0)
            }
            cachedInputs = hit
            return hit
        }
        let built = ItemLayoutInputs(items: items, listVersion: listVersion)
        cachedInputs = built
        cachedInputsLRU.insert(built, at: 0)
        trimInputsLRU()
        return built
    }

    /// Resolves a full layout from the 8-entry LRU cache (holding all 7 column steps simultaneously)
    /// or computes it once using cached per-list inputs, eliminating redundant O(N) work during scaling.
    func resolveLayout(
        items: [AssetItem],
        mode: GridViewMode,
        columns: Int,
        width: CGFloat,
        library: LibraryStore,
        makeActive: Bool = true
    ) -> CachedGridLayout {
        let colMemVersion = mode == .masonry ? library.columnMemoryVersion : 0
        let rolesVersion = mode == .mosaic ? library.mosaicRolesVersion : 0
        let listVersion = library.listVersion

        if let hitIdx = cachedLayoutLRU.firstIndex(where: {
            $0.key.listVersion == listVersion
                && $0.key.mode == mode
                && $0.key.columns == columns
                && abs($0.key.width - width) < 0.5
                && $0.key.columnMemoryVersion == colMemVersion
                && $0.key.mosaicRolesVersion == rolesVersion
                && $0.result.frames.count == items.count
        }) {
            let hit = cachedLayoutLRU[hitIdx]
            if hitIdx > 0 {
                cachedLayoutLRU.remove(at: hitIdx)
                cachedLayoutLRU.insert(hit, at: 0)
            }
            if makeActive {
                cachedLayout = hit
            }
            if mode == .mosaic {
                scheduleMosaicPrewarm(
                    items: items, listVersion: listVersion, mosaicRolesVersion: rolesVersion,
                    currentColumns: columns, width: width, roles: hit.roles,
                    trueRatios: hit.trueRatios, tileRoles: hit.tileRoles
                )
            }
            return hit
        }

        let inputs = layoutInputs(for: items, listVersion: listVersion)
        let ratios = inputs.ratios
        let trueRatios = mode.wholePictures ? inputs.ensuredTrueRatios(for: items) : []
        let sizes = mode.wholePictures ? inputs.ensuredPixelSizes(for: items) : []
        let seeds = mode == .mosaic ? inputs.ensuredSeeds(for: items) : []
        let roles = mode == .mosaic ? library.mosaicRoleOverrides(for: items) : []
        let tileRoles = mode == .mosaic
            ? AssetGalleryLayout.mosaicRoles(pixelSizes: sizes, seeds: seeds, overrides: roles, count: items.count)
            : []
        let hints = mode == .masonry ? library.columnHints(for: items, columns: columns) : []
        let mosaicKey: Int? = mode == .mosaic
            ? Self.mosaicCacheKey(listVersion: listVersion, columns: columns, mosaicRolesVersion: rolesVersion)
            : nil
        let layout: AssetGalleryLayout.LayoutResult
        let masonryPlan: AssetGalleryLayout.MasonryResizePlan?
        let mosaicPlan: AssetGalleryLayout.MosaicResizePlan?
        if mode == .masonry {
            let builtMasonry = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: width,
                columns: columns,
                spacing: 14,
                aspectRatios: ratios,
                columnHints: hints,
                count: items.count
            )
            layout = builtMasonry.result
            masonryPlan = builtMasonry.plan
            mosaicPlan = nil
        } else if mode == .mosaic {
            let builtMosaic = AssetGalleryLayout.computeMosaicWithPlan(
                containerWidth: width,
                columns: columns,
                spacing: 14,
                aspectRatios: ratios,
                pixelSizes: sizes,
                sizeSeeds: seeds,
                sizeRoles: roles,
                fastMosaicCacheKey: mosaicKey,
                precomputedTrueRatios: trueRatios,
                precomputedTileRoles: tileRoles,
                count: items.count
            )
            layout = builtMosaic.result
            masonryPlan = nil
            mosaicPlan = builtMosaic.plan
        } else {
            layout = AssetGalleryLayout.computeFrames(
                containerWidth: width,
                columns: columns,
                spacing: 14,
                mode: mode,
                aspectRatios: ratios,
                pixelSizes: sizes,
                sizeSeeds: seeds,
                sizeRoles: roles,
                columnHints: hints,
                fastMosaicCacheKey: mosaicKey,
                precomputedTrueRatios: trueRatios,
                precomputedTileRoles: tileRoles,
                count: items.count
            )
            masonryPlan = nil
            mosaicPlan = nil
        }
        let key = CachedGridLayout.Key(
            listVersion: listVersion,
            mode: mode,
            columns: columns,
            width: width,
            columnMemoryVersion: colMemVersion,
            mosaicRolesVersion: rolesVersion
        )
        let built = CachedGridLayout(
            key: key,
            indexByID: inputs.indexByID,
            ratios: ratios,
            trueRatios: trueRatios,
            sizes: sizes,
            seeds: seeds,
            roles: roles,
            tileRoles: tileRoles,
            hints: hints,
            fastMosaicCacheKey: mosaicKey,
            masonryPlan: masonryPlan,
            mosaicPlan: mosaicPlan,
            result: layout
        )
        cachedLayoutLRU.insert(built, at: 0)
        trimLayoutLRU()
        if makeActive {
            cachedLayout = built
        }
        if mode == .mosaic {
            scheduleMosaicPrewarm(
                items: items, listVersion: listVersion, mosaicRolesVersion: rolesVersion,
                currentColumns: columns, width: width, roles: roles,
                trueRatios: trueRatios, tileRoles: tileRoles
            )
        }
        return built
    }

    func cancelMosaicPrewarm() {
        mosaicPrewarmTask?.cancel()
        mosaicPrewarmTask = nil
    }

    /// Precomputes Mosaic slice trees for the remaining size-slider steps (2...8) off the main thread
    /// so scaling in big Mosaic folders hits cache in <1ms instead of freezing the UI.
    private func scheduleMosaicPrewarm(
        items: [AssetItem],
        listVersion: Int,
        mosaicRolesVersion: Int,
        currentColumns: Int,
        width: CGFloat,
        roles: [Int],
        trueRatios: [CGFloat],
        tileRoles: [Int]
    ) {
        guard items.count >= 80, width > 150 else { return }
        if let tag = mosaicPrewarmTag, tag.listVersion == listVersion, tag.mosaicRolesVersion == mosaicRolesVersion {
            return
        }
        mosaicPrewarmTag = (listVersion, mosaicRolesVersion)
        mosaicPrewarmTask?.cancel()

        let inputs = layoutInputs(for: items, listVersion: listVersion)
        let ratios = inputs.ratios
        let sizes = inputs.ensuredPixelSizes(for: items)
        let seeds = inputs.ensuredSeeds(for: items)
        let count = items.count
        // Warm nearest column steps first so the very next slider step is ready first.
        let otherCols = (2...8)
            .filter { $0 != currentColumns }
            .sorted { abs($0 - currentColumns) < abs($1 - currentColumns) }
        let jobs: [(Int, Int)] = otherCols.map {
            ($0, Self.mosaicCacheKey(listVersion: listVersion, columns: $0, mosaicRolesVersion: mosaicRolesVersion))
        }

        mosaicPrewarmTask = Task.detached(priority: .utility) {
            for (cols, key) in jobs {
                if Task.isCancelled { return }
                AssetGalleryLayout.prewarmMosaicCache(
                    containerWidth: width,
                    columns: cols,
                    spacing: 14,
                    aspectRatios: ratios,
                    pixelSizes: sizes,
                    sizeSeeds: seeds,
                    sizeRoles: roles,
                    fastCacheKey: key,
                    precomputedTrueRatios: trueRatios,
                    precomputedTileRoles: tileRoles,
                    count: count
                )
            }
        }
    }

    /// The layout the grid last showed, so a new sort or layout can keep the same top card in place.
    @ObservationIgnored var lastLayout: (ids: [String], frames: [CGRect], mode: GridViewMode,
                                                 sort: AssetSortOrder, view: String)?

    /// Called by the grid each time it works out its layout. After a new sort or layout (same view), the
    /// card that was first in order at the top edge stays there, cut off by the same share, like resizing
    /// (see keepTopCard). Moves within Custom sort, new pictures and other changes don't scroll.
    func noteLayout(ids: [String], frames: [CGRect], mode: GridViewMode, sort: AssetSortOrder, view: String) {
        defer { lastLayout = (ids, frames, mode, sort, view) }
        guard let last = lastLayout, last.view == view, last.mode == mode, last.sort != sort,
              draggingID == nil else { return }
        let pad: CGFloat = 20 // the grid's top padding
        let top = scrollOffsetY - pad
        guard top > 0, let i = last.frames.firstIndex(where: { $0.maxY > top }), i < last.ids.count,
              let j = ids.firstIndex(of: last.ids[i]), j < frames.count else { return }
        let ratio = (top - last.frames[i].minY) / max(last.frames[i].height, 1)
        let target = max(0, frames[j].minY + ratio * frames[j].height + pad)
        // After this layout pass, straight there: a new sort fades the grid in again, so no glide shows.
        // (A new layout is handled by keepTopCardAcrossMode instead: scrolling here, a frame after the
        // cards started gliding and on a different curve, made the grid bounce.)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastLayout?.view == view, let scroll = self.scrollToY else { return }
            let clamped = min(max(0, target), max(0, self.maxScrollOffsetY))
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { scroll(clamped) }
        }
    }
    @ObservationIgnored var resizeAnchorClear: Task<Void, Never>?
    @ObservationIgnored var grabPoint: CGPoint = .zero
    @ObservationIgnored var edgeLink: CADisplayLink?
    @ObservationIgnored var edgeLinkTarget: EdgeScrollLinkTarget?
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored var edgeEnteredAt: TimeInterval?
    @ObservationIgnored var edgeDirection: CGFloat = 0
    /// Smoothed scroll speed (points per second, signed), eased toward the target each frame.
    @ObservationIgnored var edgeVelocity: CGFloat = 0

    static let edgeZone: CGFloat = 56        // points from the grid's top/bottom edge
    static let edgeHold: TimeInterval = 0.22 // wait before scrolling starts
    static let edgeRamp: TimeInterval = 0.3  // ease up to full speed
    static let edgeMaxSpeed: CGFloat = 1100  // points per second at the very edge
}
