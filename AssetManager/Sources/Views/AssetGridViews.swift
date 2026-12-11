import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let assetManagerID = UTType(exportedAs: "com.atelier.assetmanager.asset-id", conformingTo: .utf8PlainText)
    static let librarySidebarItem = UTType(exportedAs: "com.atelier.assetmanager.library-sidebar-item", conformingTo: .utf8PlainText)
}

private extension NSPasteboard.PasteboardType {
    static let assetManagerID = NSPasteboard.PasteboardType("com.atelier.assetmanager.asset-id")
}

/// Isolated drag state controller so individual AssetTileViews never re-render when drag hover targets change.
@MainActor
@Observable
final class GridDragController {
    var draggingID: String?
    var sourceFrame: CGRect?
    var targetIndex: Int?
    var targetColumn: Int?
    var landingFrame: CGRect?

    // MARK: Atelier-style lifted tile (drawn by the app, not by the system drag image)
    /// The tile hidden in the grid while its lifted copy is carried.
    var hiddenID: String?
    var liftImage: NSImage?
    var liftSize: CGSize = .zero
    /// Pointer travel since mouse-down, in SwiftUI points (y down). Changes on every mouse move:
    /// only `LiftedTileLayer` reads it, so nothing else re-renders.
    var dragDelta: CGSize = .zero
    var isOutsideWindow = false
    /// When set, the lifted tile glides here (global coordinates) and straightens out.
    var settleTarget: CGRect?
    /// Global origin of the tile when it was picked up.
    private(set) var liftStartOrigin: CGPoint = .zero
    /// Where on the tile it was grabbed (0–1), as a fraction of its size.
    private(set) var liftGrabAnchor: UnitPoint = .center
    /// Size of the small file preview macOS shows once the picture leaves the window.
    private(set) var compactSize: CGSize = CGSize(width: 112, height: 112)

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
    @ObservationIgnored private var didCommit = false
    @ObservationIgnored private var settleToken = UUID()

    /// One shared motion for a drop: the carried tile gliding into its slot and the neighbours sliding over
    /// use the exact same spring, so everything lands on the same frame.
    static let reorderMotion = Animation.spring(response: 0.34, dampingFraction: 0.88)
    static let settleAnimation = reorderMotion
    /// When the real tile reappears under the carried copy (the spring is visually at rest by then).
    static let settleDuration: Double = 0.5

    private(set) var snapshotIDs: [String] = []
    private(set) var snapshotRatios: [CGFloat] = []
    private var snapshotSizes: [CGSize] = []
    private var snapshotSeeds: [UInt64] = []
    private var snapshotRoles: [Int] = []
    /// Masonry: each picture's column when the drag began. A move changes only the moved picture's.
    private var snapshotHints: [Int] = []
    private(set) var snapshotFrames: [CGRect] = []
    private var snapshotColumns: Int = 4
    private var snapshotMode: GridViewMode = .masonry
    private var snapshotWidth: CGFloat = 1000
    private var sourceIndex: Int?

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

    /// The card held in place during a resize, and how far down its own height the view's top edge sits
    /// (negative: the card starts below the edge). Kept until the resizing stops, so it can't drift.
    @ObservationIgnored var resizeAnchor: (id: String, ratio: CGFloat)?
    /// Card indices kept mounted around the resize anchor while the window changes size so separate
    /// contentSize / contentOffset passes during maximize or full screen can never black out the grid.
    @ObservationIgnored var resizeKeepIndices: Set<Int> = []
    @ObservationIgnored var resizeKeepUntil: Date = .distantPast
    @ObservationIgnored var resizeKeepWidth: CGFloat = 0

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
        let result: AssetGalleryLayout.LayoutResult
    }
    @ObservationIgnored var cachedLayout: CachedGridLayout?
    @ObservationIgnored private var cachedInputs: ItemLayoutInputs?
    @ObservationIgnored private var cachedLayoutLRU: [CachedGridLayout] = []
    @ObservationIgnored var crossfadeBuiltIndices: [Int] = []
    @ObservationIgnored private var mosaicPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var mosaicPrewarmTag: (listVersion: Int, mosaicRolesVersion: Int)?
    @ObservationIgnored var lastScrollYForPreheat: CGFloat = -.infinity
    @ObservationIgnored var lastPreheatTime: TimeInterval = 0
    @ObservationIgnored var preheatTrailingTask: Task<Void, Never>?
    @ObservationIgnored var scrollDirection: CGFloat = 1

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
        let built = ItemLayoutInputs(items: items, listVersion: listVersion)
        cachedInputs = built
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
                    currentColumns: columns, width: width, roles: hit.roles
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
                count: items.count
            )
            masonryPlan = nil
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
            result: layout
        )
        cachedLayoutLRU.insert(built, at: 0)
        if cachedLayoutLRU.count > 8 {
            cachedLayoutLRU.removeLast()
        }
        if makeActive {
            cachedLayout = built
        }
        if mode == .mosaic {
            scheduleMosaicPrewarm(
                items: items, listVersion: listVersion, mosaicRolesVersion: rolesVersion,
                currentColumns: columns, width: width, roles: roles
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
        roles: [Int]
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
                    count: count
                )
            }
        }
    }

    /// The layout the grid last showed, so a new sort or layout can keep the same top card in place.
    @ObservationIgnored private var lastLayout: (ids: [String], frames: [CGRect], mode: GridViewMode,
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
    @ObservationIgnored private(set) var grabPoint: CGPoint = .zero
    @ObservationIgnored private var edgeLink: CADisplayLink?
    @ObservationIgnored private var edgeLinkTarget: EdgeScrollLinkTarget?
    @ObservationIgnored private var edgeEnteredAt: TimeInterval?
    @ObservationIgnored private var edgeDirection: CGFloat = 0
    /// Smoothed scroll speed (points per second, signed), eased toward the target each frame.
    @ObservationIgnored private var edgeVelocity: CGFloat = 0

    private static let edgeZone: CGFloat = 56        // points from the grid's top/bottom edge
    private static let edgeHold: TimeInterval = 0.22 // wait before scrolling starts
    private static let edgeRamp: TimeInterval = 0.3  // ease up to full speed
    private static let edgeMaxSpeed: CGFloat = 1100  // points per second at the very edge

    /// Pointer position (global), from where the tile was grabbed plus how far it has travelled.
    private var pointerGlobal: CGPoint {
        CGPoint(x: liftStartOrigin.x + grabPoint.x + dragDelta.width,
                y: liftStartOrigin.y + grabPoint.y + dragDelta.height)
    }

    private func startEdgeScrolling() {
        stopEdgeScrolling()
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        // One step per screen refresh, in step with the display (a plain timer drifts against the
        // refresh and judders). Common run-loop modes: the system drag runs its own tracking loop.
        let target = EdgeScrollLinkTarget { [weak self] dt in self?.edgeScrollTick(dt: dt) }
        let link = window.displayLink(target: target, selector: #selector(EdgeScrollLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        edgeLinkTarget = target
        edgeLink = link
    }

    func stopEdgeScrolling() {
        edgeLink?.invalidate()
        edgeLink = nil
        edgeLinkTarget = nil
        edgeEnteredAt = nil
        edgeDirection = 0
        edgeVelocity = 0
    }

    private func edgeScrollTick(dt rawDt: CFTimeInterval) {
        guard draggingID != nil, settleTarget == nil, !isOutsideWindow, gridViewport != .zero else {
            edgeEnteredAt = nil
            edgeVelocity = 0
            return
        }
        let p = pointerGlobal
        let vp = gridViewport
        var direction: CGFloat = 0
        var depth: CGFloat = 0
        if p.x >= vp.minX, p.x <= vp.maxX {
            if p.y < vp.minY + Self.edgeZone, scrollOffsetY > 0 {
                direction = -1
                depth = (vp.minY + Self.edgeZone - p.y) / Self.edgeZone
            } else if p.y > vp.maxY - Self.edgeZone, scrollOffsetY < maxScrollOffsetY {
                direction = 1
                depth = (p.y - (vp.maxY - Self.edgeZone)) / Self.edgeZone
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = CGFloat(min(1.0 / 30.0, max(0, rawDt)))
        guard direction != 0 else {
            edgeEnteredAt = nil
            edgeDirection = 0
            edgeVelocity = 0
            return
        }
        if edgeDirection != direction || edgeEnteredAt == nil {
            edgeDirection = direction
            edgeEnteredAt = now
            edgeVelocity = 0
            return
        }
        let elapsed = now - (edgeEnteredAt ?? now)
        guard elapsed >= Self.edgeHold else { return }

        let ramp = min(1, (elapsed - Self.edgeHold) / Self.edgeRamp)
        let easedRamp = CGFloat(ramp * ramp * (3 - 2 * ramp))
        let d = min(1, max(0, depth))
        let targetVelocity = direction * Self.edgeMaxSpeed * (0.15 + 0.85 * d * d) * easedRamp
        // Ease toward the target speed so small pointer wobbles don't make the scroll lurch.
        edgeVelocity += (targetVelocity - edgeVelocity) * min(1, dt * 12)

        let next = min(maxScrollOffsetY, max(0, scrollOffsetY + edgeVelocity * dt))
        guard abs(next - scrollOffsetY) > 0.01 else { return }
        let moved = next - scrollOffsetY
        scrollOffsetY = next
        scrollToY?(next)
        // The grid moved under a still pointer: keep the drop target current.
        updateDrop(at: CGPoint(x: p.x - layoutOrigin.x, y: p.y - layoutOrigin.y + moved))
    }

    func beginDrag(
        itemID: String,
        library: LibraryStore,
        image: NSImage?,
        grab: CGPoint
    ) {
        let items = library.filteredAssets
        let columns = library.renderedGridColumns
        let mode = library.viewMode
        let width = library.gridLayoutWidth
        let hints = mode == .masonry ? library.columnHints(for: items, columns: columns) : []
        let roles = library.mosaicRoleOverrides(for: items)
        beginDrag(
            itemID: itemID,
            items: items,
            columns: columns,
            mode: mode,
            columnHints: hints,
            sizeRoles: roles,
            width: width,
            image: image,
            grab: grab
        )
    }

    func beginDrag(
        itemID: String,
        items: [AssetItem],
        columns: Int,
        mode: GridViewMode,
        columnHints: [Int],
        sizeRoles: [Int],
        width: CGFloat,
        image: NSImage?,
        grab: CGPoint
    ) {
        let ids = items.map(\.id)
        let ratios = items.map(\.aspectRatio)
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: width,
            columns: columns,
            spacing: 14,
            mode: mode,
            aspectRatios: ratios,
            pixelSizes: items.map(\.pixelSize),
            sizeSeeds: items.map(\.layoutSeed),
            sizeRoles: sizeRoles,
            columnHints: columnHints,
            count: items.count
        ).frames

        guard let idx = ids.firstIndex(of: itemID), idx < frames.count else { return }

        draggingID = itemID
        hoveredID = nil
        hoveredStep = nil
        snapshotIDs = ids
        snapshotRatios = ratios
        snapshotSizes = items.map(\.pixelSize)
        snapshotSeeds = items.map(\.layoutSeed)
        snapshotRoles = sizeRoles
        if mode == .masonry, let first = frames.first {
            let step = first.width + 14
            snapshotHints = frames.map { Int(($0.minX / step).rounded()) }
        } else {
            snapshotHints = []
        }
        snapshotFrames = frames
        snapshotColumns = columns
        snapshotMode = mode
        snapshotWidth = width
        sourceIndex = idx
        sourceFrame = frames[idx]
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil

        settleToken = UUID()
        didCommit = false
        settleTarget = nil
        settleClip = nil
        isOutsideWindow = false
        dragDelta = .zero
        liftSize = frames[idx].size
        liftImage = image
        liftStartOrigin = CGPoint(x: layoutOrigin.x + frames[idx].minX, y: layoutOrigin.y + frames[idx].minY)
        let tileSize = frames[idx].size
        liftGrabAnchor = UnitPoint(
            x: min(1, max(0, grab.x / max(1, tileSize.width))),
            y: min(1, max(0, grab.y / max(1, tileSize.height)))
        )
        compactSize = Self.compactPreviewSize(tileWidth: tileSize.width, aspectRatio: ratios[idx])
        hiddenID = itemID
        grabPoint = grab
        startEdgeScrolling()
    }

    /// Successful drop on the grid: the lifted tile flies into its new slot while the rest glide.
    /// Returns the visible IDs and target index to commit, or nil if there is nothing to move.
    /// The new order of the pictures on screen, and in Masonry every picture's column after the move
    /// (only the moved one changes).
    func commitDrop() -> (newOrder: [String], columns: [String: Int]?, columnCount: Int)? {
        guard let id = draggingID, let src = sourceIndex, let position = targetIndex,
              let landing = landingFrame else { return nil }
        var newOrder = snapshotIDs
        newOrder.remove(at: src)
        newOrder.insert(id, at: min(position, newOrder.count))
        var columns: [String: Int]? = nil
        if snapshotHints.count == snapshotIDs.count {
            var map = Dictionary(snapshotIDs.indices.map { (snapshotIDs[$0], snapshotHints[$0]) }, uniquingKeysWith: { a, _ in a })
            if let targetColumn { map[id] = targetColumn }
            columns = map
        }
        let result = (newOrder, columns, snapshotColumns)
        didCommit = true
        settle(into: landing, clip: .grid)
        return result
    }

    /// Called when a carried tile is dropped onto a Library folder or Favorites in the sidebar.
    func completeSidebarDrop() {
        didCommit = true
        endDrag()
    }

    /// The system drag ended. Commits were already handled in `commitDrop`; anything else flies back home,
    /// except a successful copy out to another app, where the tile simply reappears in its slot.
    func dragSessionEnded(operation: NSDragOperation) {
        guard draggingID != nil, !didCommit else { return }
        if isOutsideWindow && !operation.isEmpty {
            endDrag()
            return
        }
        isOutsideWindow = false
        guard let src = sourceFrame else {
            endDrag()
            return
        }
        let home = CGRect(
            x: layoutOrigin.x + src.minX,
            y: layoutOrigin.y + src.minY,
            width: src.width,
            height: src.height
        )
        // Home in view: fly back whole (never cut off over the sidebar/top bar).
        // Home scrolled out of view: fly toward it and slide under the top/bottom edge of the grid,
        // like a picture being scrolled away, instead of drawing across the top bar.
        let homeVisible = gridViewport == .zero || gridViewport.contains(home)
        settle(into: src, clip: homeVisible ? .none : .gridTopAndBottom)
    }

    /// The grid moved on screen (scrolling, resizing). If the carried copy is still gliding into place, it
    /// lives above the grid and wouldn't move with it, so hand over to the real tile right away instead.
    func layoutMoved(to origin: CGPoint) {
        if settleTarget != nil, origin != layoutOrigin {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { endDrag() }
        }
        layoutOrigin = origin
    }

    enum SettleClip { case none, grid, gridTopAndBottom }

    private func settle(into layoutFrame: CGRect, clip: SettleClip) {
        stopEdgeScrolling()
        sourceFrame = nil
        landingFrame = nil
        targetIndex = nil
        let target = CGRect(
            x: layoutOrigin.x + layoutFrame.minX,
            y: layoutOrigin.y + layoutFrame.minY,
            width: layoutFrame.width,
            height: layoutFrame.height
        )
        switch clip {
        case _ where gridViewport == .zero, .none:
            settleClip = nil
        case .grid:
            settleClip = gridViewport
        case .gridTopAndBottom:
            // Only the grid's top and bottom edges cut it off; sideways (over the sidebar) it stays whole.
            settleClip = CGRect(x: gridViewport.minX - 10_000, y: gridViewport.minY,
                                width: gridViewport.width + 20_000, height: gridViewport.height)
        }
        withAnimation(Self.settleAnimation) {
            settleTarget = target
        }
        let token = settleToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDuration) { [weak self] in
            guard let self, self.settleToken == token else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { self.endDrag() }
        }
    }

    /// Where the dragged picture would land: its position in the order with it taken out (`targetIndex`),
    /// and in Masonry the column it joins (`targetColumn`).
    /// - Masonry: the column under the pointer; above the first card in it whose middle is below the
    ///   pointer. A gap between two cards means between those two; a card's top half means above it.
    /// - Mosaic and Uniform: the card under (or nearest) the pointer; its left half means before it.
    /// Before this, the nearest card's centre won and the picture took that card's place, so a drop
    /// clearly between two cards could land in the next column or on the far side of a card.
    func updateDrop(at point: CGPoint) {
        guard settleTarget == nil, let srcIdx = sourceIndex, !snapshotFrames.isEmpty else { return }
        let others = snapshotFrames.indices.filter { $0 != srcIdx }
        guard !others.isEmpty else { return }

        var position: Int          // index into `others` to insert before (others.count = at the end)
        var column: Int? = nil
        if snapshotMode == .masonry, snapshotHints.count == snapshotFrames.count {
            let colWidth = snapshotFrames[srcIdx].width
            let step = colWidth + 14
            let col = min(max(0, Int(((point.x + 7) / step).rounded(.down))), max(0, snapshotColumns - 1))
            column = col
            let inColumn = others.enumerated().filter { snapshotHints[$0.element] == col }
            if let below = inColumn.first(where: { snapshotFrames[$0.element].midY > point.y }) {
                position = below.offset
            } else if let last = inColumn.last {
                position = last.offset + 1
            } else {
                // Empty column: after the last picture that sits above the pointer anywhere.
                position = (others.lastIndex { snapshotFrames[$0].minY <= point.y } ?? -1) + 1
            }
        } else {
            if let maxY = snapshotFrames.map(\.maxY).max(), point.y > maxY {
                position = others.count
            } else {
                let hit: Int
                if let direct = others.first(where: { snapshotFrames[$0].contains(point) }) {
                    hit = direct
                } else {
                    hit = others.min(by: { a, b in
                        hypot(snapshotFrames[a].midX - point.x, snapshotFrames[a].midY - point.y)
                            < hypot(snapshotFrames[b].midX - point.x, snapshotFrames[b].midY - point.y)
                    })!
                }
                let hitPos = others.firstIndex(of: hit)!
                position = point.x < snapshotFrames[hit].midX ? hitPos : hitPos + 1
            }
        }

        var order = others
        order.insert(srcIdx, at: position)
        let unchanged = order == Array(snapshotFrames.indices)
            && (column == nil || column == snapshotHints[srcIdx])
        if unchanged {
            targetIndex = nil
            targetColumn = nil
            landingFrame = nil
            return
        }
        if targetIndex == position, targetColumn == column { return }
        targetIndex = position
        targetColumn = column

        // The honest landing slot: lay out the new order (only the moved picture changes column).
        var hints: [Int] = []
        if !snapshotHints.isEmpty {
            hints = order.map { $0 == srcIdx ? (column ?? snapshotHints[srcIdx]) : snapshotHints[$0] }
        }
        let newFrames = AssetGalleryLayout.computeFrames(
            containerWidth: snapshotWidth,
            columns: snapshotColumns,
            spacing: 14,
            mode: snapshotMode,
            aspectRatios: order.map { snapshotRatios[$0] },
            pixelSizes: snapshotSizes.count == order.count ? order.map { snapshotSizes[$0] } : [],
            sizeSeeds: snapshotSeeds.count == order.count ? order.map { snapshotSeeds[$0] } : [],
            sizeRoles: snapshotRoles.count == order.count ? order.map { snapshotRoles[$0] } : [],
            columnHints: hints,
            count: order.count
        ).frames
        landingFrame = position < newFrames.count ? newFrames[position] : nil
    }

    func clearTarget() {
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil
    }

    func endDrag() {
        stopEdgeScrolling()
        settleToken = UUID()
        didCommit = false
        hiddenID = nil
        liftImage = nil
        settleTarget = nil
        settleClip = nil
        isOutsideWindow = false
        dragDelta = .zero
        draggingID = nil
        sourceFrame = nil
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil
        sourceIndex = nil
        snapshotIDs = []
        snapshotRatios = []
        snapshotSizes = []
        snapshotSeeds = []
        snapshotRoles = []
        snapshotHints = []
        snapshotFrames = []
    }
}

struct AssetGridContainer: View {
    @Bindable var library: LibraryStore
    @ViewState private var renderedColumns: Int = 4
    @ViewState private var columnCommitTask: Task<Void, Never>?
    private var dragController: GridDragController { library.drag }

    var body: some View {
        if library.filteredAssets.isEmpty {
            if library.isScanning {
                ScanLoadingView(library: library)
            } else {
                emptyStateView
            }
        } else {
            GridScroller(library: library, columns: renderedColumns)
            .background(StudioTheme.bgCanvas)
            .overlay(alignment: .top) {
                PreviewPrepBar(library: library)
            }
            .onAppear {
                renderedColumns = library.gridColumnCount
                library.renderedGridColumns = library.gridColumnCount
            }
            .onChange(of: library.isSizeSliderDragging) { _, dragging in
                // Letting go of the size slider rearranges at once if it hadn't yet.
                if !dragging { commitColumns(library.gridColumnCount) }
            }
            .onChange(of: library.gridColumnCount) { _, targetCols in
                // While the slider is dragged, wait for a pause (~0.2s): one drag across several marks
                // used to rearrange the whole grid at nearly every mark. Clicks and ⌘− / ⌘= stay quick.
                let wait = library.isSizeSliderDragging ? 200 : 55
                columnCommitTask?.cancel()
                columnCommitTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(wait))
                    guard !Task.isCancelled else { return }
                    commitColumns(targetCols)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                if dragController.draggingID != nil {
                    dragController.endDrag()
                }
            }
        }
    }

    /// Moves to a new column count; the grid scrolls with the cards' own spring so the top card holds
    /// still while the rest glide (see keepTopCard).
    private func commitColumns(_ targetCols: Int) {
        columnCommitTask?.cancel()
        guard targetCols != renderedColumns else { return }
        let from = renderedColumns
        let change = {
            renderedColumns = targetCols
            library.renderedGridColumns = targetCols
        }
        if let crossfade = dragController.crossfadeColumns {
            crossfade(from, targetCols, change)
        } else {
            change()
        }
    }

    private var emptyStateView: some View {
        let isLibraryFolder: Bool
        if case .libraryFolder = library.selection {
            isLibraryFolder = true
        } else {
            isLibraryFolder = false
        }

        return VStack(spacing: 14) {
            Image(systemName: isLibraryFolder ? "folder" : "photo.on.rectangle.angled")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(StudioTheme.textMuted)

            Text(isLibraryFolder ? "This folder is empty" : "No assets in this view")
                .font(StudioTheme.ui(15, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(isLibraryFolder
                 ? "Drag assets onto this folder in the sidebar, or right-click any asset and choose Add to Folder."
                 : "Add a local folder, mount your ZimaOS SMB share, or press ⌘D to download from a URL.")
                .font(StudioTheme.ui(12.5))
                .foregroundStyle(StudioTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            if !isLibraryFolder {
                HStack(spacing: 10) {
                    Button {
                        library.addStorageRootViaPanel()
                    } label: {
                        Text("Add Storage Folder")
                            .font(StudioTheme.ui(12.5, weight: .medium))
                            .foregroundStyle(StudioTheme.bgCanvas)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.bgCanvas)
    }
}

/// The scrolling part of the grid. It owns the scroll position, which edge scrolling changes on every
/// frame; the cards live in `GridContent`, whose inputs don't change while scrolling, so scrolling never
/// rebuilds the cards (that made edge scrolling with a picture in hand stutter).
private struct GridScroller: View {
    let library: LibraryStore
    let columns: Int
    @ViewState private var scrollPosition = ScrollPosition()
    @ViewState private var window = GridWindow(low: 0, high: 1800, basis: 0)
    /// A rearrange's glide home (see glideScroll): `glidePhase` animates up to `glideTarget`, and the
    /// cards are drawn `glideDelta` × (target − phase) below their place.
    @ViewState private var glidePhase: Double = 0
    @ViewState private var glideTarget: Double = 0
    @ViewState private var glideDelta: CGFloat = 0
    /// Copies of the cards that fade instead of gliding, pinned to the screen (see glideRearrange).
    @ViewState private var ghosts: [GhostCard] = []
    @ViewState private var ghostPhase: Double = 0
    @ViewState private var ghostTarget: Double = 0
    /// A column change's crossfade (see crossfadeColumns): `fadePhase` animates up to `fadeTarget`.
    @ViewState private var crossfade: GridCrossfade?
    @ViewState private var fadePhase: Double = 0
    @ViewState private var fadeTarget: Double = 0
    private var dragController: GridDragController { library.drag }

    var body: some View {
        ScrollView(.vertical) {
                GridContent(library: library, columns: columns, window: window, isCrossfading: crossfade != nil)
                    .equatable()
                    .modifier(GlideShift(phase: glidePhase, target: glideTarget, delta: glideDelta))
                    .modifier(GridFadeIn(phase: fadePhase, target: fadeTarget,
                                         scale: crossfade?.scale ?? 1, pivot: crossfade?.contentPivot ?? .zero,
                                         active: crossfade != nil))
            }
            .overlay(alignment: .topLeading) {
                if let crossfade {
                    GhostGrid(fade: crossfade, phase: fadePhase, target: fadeTarget)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if !ghosts.isEmpty {
                    GhostCards(cards: ghosts, phase: ghostPhase, target: ghostTarget)
                        .allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGRect.self) { geo in
                geo.frame(in: .global)
            } action: { rect in
                dragController.gridViewport = rect
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGPoint.self) { geo in
                CGPoint(x: geo.contentOffset.y, y: max(0, geo.contentSize.height - geo.containerSize.height))
            } action: { _, value in
                let delta = value.x - dragController.scrollOffsetY
                if abs(delta) > 1 {
                    dragController.scrollDirection = delta > 0 ? 1 : -1
                }
                dragController.scrollOffsetY = value.x
                if !library.isWindowLiveResizing,
                   let expected = dragController.lastResizeScrollY,
                   abs(value.x - expected) > 24 {
                    dragController.resizeAnchor = nil
                    dragController.lastResizeScrollY = nil
                }
                // The picture flying back into its card is pinned to the screen, so if the grid scrolls
                // it would hang there over the wrong spot: hand over to the real card at once.
                if let start = library.heroScrollStart, abs(value.x - start) > 1 {
                    library.endHeroZoomNow()
                }
                dragController.maxScrollOffsetY = value.y
                followGlideScroll(offset: value.x, maxOffset: value.y)
                if crossfade != nil, Date() >= dragController.glideUntil,
                   abs(value.x - dragController.glideToY) > 12 {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { crossfade = nil }
                }
                if !library.isWindowLiveResizing,
                   Date() >= dragController.resizeKeepUntil,
                   abs(value.x - dragController.lastScrollYForPreheat) >= 180 {
                    dragController.lastScrollYForPreheat = value.x
                    scheduleThrottledPreheat(offsetY: value.x)
                }
            }
            // Hysteresis scroll window in settled-layout coordinates: maps the live viewport directly
            // into exact settled Y bounds (zero deep-scroll spacing drift!), holds steady during window
            // expansion, and caps offscreen margins so 6–8 columns never accumulate 400+ SwiftUI views.
            .onScrollGeometryChange(for: GridWindow.self) { geo in
                let liveHeight = max(1, geo.contentSize.height)
                let settled = dragController.settledContentHeight
                let viewH = max(300, geo.containerSize.height)
                let liveWidth = library.gridLayoutWidth
                let mode = library.viewMode
                let cached = dragController.cachedLayout
                let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
                let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
                let liveFrames: [CGRect]? = (cached != nil && mode.wholePictures)
                    ? dragController.liveResizeBox.lookup(
                        listVersion: library.listVersion, mode: mode, columns: columns,
                        columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                        width: liveWidth, count: cached!.result.frames.count
                    )?.frames
                    : nil
                let band = AssetGalleryLayout.settledVisibleBand(
                    liveOffsetY: geo.contentOffset.y,
                    viewportHeight: viewH,
                    liveWidth: liveWidth,
                    liveHeight: liveHeight,
                    settledFrames: cached?.result.frames ?? [],
                    settledHeight: settled,
                    mode: mode,
                    columns: columns,
                    spacing: 14,
                    masonryPlan: (cached?.key.mode == .masonry && cached?.key.columns == columns && cached?.key.columnMemoryVersion == colMemVer) ? cached?.masonryPlan : nil,
                    liveFrames: liveFrames
                )
                let visTop = band.visTop
                let visBot = band.visBot
                let visH = max(300, visBot - visTop)
                let scale = settled > 0 ? settled / liveHeight : 1
                let isResizing = library.isWindowLiveResizing || abs(scale - 1) >= 0.02
                let trigger: CGFloat = isResizing ? 80 : min(visH * 0.15, 160)
                if let cur = dragController.builtWindow,
                   settled > 0,
                   abs(cur.basis - settled) < 1,
                   (cur.low <= 0 || visTop >= cur.low + trigger),
                   (cur.high >= settled || visBot <= cur.high - trigger),
                   (isResizing || (cur.high - cur.low) <= visH * 2.8 + 400) {
                    return cur
                }
                let padAbove: CGFloat = isResizing
                    ? min(visH * 0.45, 650)
                    : (dragController.scrollDirection < 0 ? min(visH * 0.85, 900) : min(visH * 0.45, 500))
                let padBelow: CGFloat = isResizing
                    ? min(visH * 0.75, 1000)
                    : (dragController.scrollDirection < 0 ? min(visH * 0.45, 500) : min(visH * 0.85, 900))
                let next = GridWindow(
                    low: max(0, visTop - padAbove),
                    high: visBot + padBelow,
                    basis: settled
                )
                dragController.builtWindow = next
                return next
            } action: { _, newWindow in
                window = newWindow
                if !library.isWindowLiveResizing {
                    scheduleThrottledPreheat(offsetY: dragController.scrollOffsetY)
                }
            }
            .onAppear {
                dragController.scrollToY = { y in scrollPosition.scrollTo(y: y) }
                dragController.revealPicture = { id in reveal(id, animated: false) }
                dragController.keepTopCard = { fromWidth, toWidth, cols in
                    keepTopCard(fromWidth: fromWidth, toWidth: toWidth, columns: cols)
                }
                dragController.keepTopCardAcrossMode = { oldMode in keepTopCard(fromMode: oldMode) }
                dragController.crossfadeColumns = { from, to, change in
                    crossfadeColumns(from: from, to: to, change: change)
                }
                dragController.followPicture = { id, change in
                    let before = layoutFrame(of: id)
                    let spring = Animation.spring(response: 0.4, dampingFraction: 0.9)
                    withAnimation(spring) { change() }
                    guard let before, let after = layoutFrame(of: id) else { return }
                    glideScroll(to: dragController.scrollOffsetY + after.minY - before.minY,
                                contentHeight: currentContentHeight(), animation: spring)
                }
            }
            .onDisappear {
                if dragController.draggingID != nil {
                    dragController.endDrag()
                } else {
                    dragController.stopEdgeScrolling()
                }
                dragController.cancelMosaicPrewarm()
                dragController.preheatTrailingTask?.cancel()
                dragController.preheatTrailingTask = nil
                dragController.scrollToY = nil
                dragController.builtWindow = nil
                dragController.revealPicture = nil
                dragController.keepTopCard = nil
                dragController.keepTopCardAcrossMode = nil
                dragController.crossfadeColumns = nil
                dragController.followPicture = nil
            }
            .onChange(of: library.currentViewKey) { _, _ in
                dragController.builtWindow = nil
                dragController.crossfadeBuiltIndices = []
                dragController.glideUntil = .distantPast
                dragController.glideRetriesLeft = 0
                dragController.resizeAnchor = nil
                dragController.lastResizeScrollY = nil
                dragController.lastScrollYForPreheat = -.infinity
                dragController.hoveredID = nil
                dragController.hoveredStep = nil
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    crossfade = nil
                    window = GridWindow(low: 0, high: 1800, basis: 0)
                    scrollPosition.scrollTo(edge: .top)
                }
                let items = library.filteredAssets
                let visible = Array(items.prefix(24))
                let ahead = Array(items.dropFirst(24).prefix(72))
                ThumbnailCache.shared.updateRollingSmallPreheat(visible: visible, ahead: ahead)
            }
            .onChange(of: library.keyboardNavTrigger) { _, _ in
                scrollSelectionIntoView()
            }
            // Like Apple Photos: while the viewer is open, the grid behind it follows the picture you're
            // on, so closing always shrinks it into a card that's fully in view.
            .onChange(of: library.lightboxAssetID) { old, new in
                guard old != nil, let new else { return }
                reveal(new, animated: false)
            }
    }

    /// Throttles rolling preheat updates during rapid scrollbar drags (~12/sec max instead of 275/sec)
    /// while always firing a trailing update 60ms after scrolling stops so the exact resting screen
    /// jumps straight to the front of the decode queue.
    private func scheduleThrottledPreheat(offsetY: CGFloat) {
        let now = ProcessInfo.processInfo.systemUptime
        dragController.preheatTrailingTask?.cancel()
        if now - dragController.lastPreheatTime >= 0.08 {
            dragController.lastPreheatTime = now
            updateRollingPreheat(offsetY: offsetY)
        }
        dragController.preheatTrailingTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            dragController.lastPreheatTime = ProcessInfo.processInfo.systemUptime
            updateRollingPreheat(offsetY: dragController.scrollOffsetY)
        }
    }

    /// Rolling SSD-to-RAM prefetch window (like PHCachingImageManager): keeps in-flight decodes
    /// running, promotes visible cards to high priority, warms ~3.5 screens ahead in the direction of
    /// travel, and prunes stale queued prefetches behind you—all strictly off the main thread.
    private func updateRollingPreheat(offsetY: CGFloat) {
        guard let cached = dragController.cachedLayout else { return }
        let items = library.filteredAssets
        let frames = cached.result.frames
        guard frames.count == items.count, !items.isEmpty else { return }

        let h = max(600, dragController.gridViewport.height > 50 ? dragController.gridViewport.height : 900)
        let top = max(0, offsetY - 20)
        let dir = dragController.scrollDirection

        let visLow = top
        let visHigh = top + h
        let aheadLow: CGFloat
        let aheadHigh: CGFloat
        if dir >= 0 {
            aheadLow = visHigh
            aheadHigh = visHigh + h * 3.5
        } else {
            aheadLow = max(0, visLow - h * 3.5)
            aheadHigh = visLow
        }

        var visibleItems: [AssetItem] = []
        var aheadItems: [AssetItem] = []
        visibleItems.reserveCapacity(48)
        aheadItems.reserveCapacity(160)
        let smallTier = ThumbnailCache.smallTier
        for i in 0..<frames.count {
            let f = frames[i]
            if f.maxY >= visLow && f.minY <= visHigh {
                if ThumbnailCache.shared.cachedExactGridThumbnail(for: items[i], tier: smallTier) == nil {
                    visibleItems.append(items[i])
                }
            } else if f.maxY >= aheadLow && f.minY <= aheadHigh {
                if ThumbnailCache.shared.cachedExactGridThumbnail(for: items[i], tier: smallTier) == nil {
                    aheadItems.append(items[i])
                }
            }
        }
        if dir < 0 { aheadItems.reverse() }
        ThumbnailCache.shared.updateRollingSmallPreheat(visible: visibleItems, ahead: aheadItems)
    }

    /// Every card's place at a given width and column count, using cached per-list inputs & LRU layouts.
    private func layoutFrames(width: CGFloat, columns: Int, items: [AssetItem],
                              mode: GridViewMode? = nil) -> [CGRect] {
        let resolvedMode = mode ?? library.viewMode
        return dragController.resolveLayout(
            items: items,
            mode: resolvedMode,
            columns: columns,
            width: width,
            library: library,
            makeActive: false
        ).result.frames
    }

    /// Window or side panel resize: the cards reflow, and the grid scrolls so the top card (the
    /// first in order showing at the top edge) stays where it was, cut off by the same share if it was.
    /// Uses O(1) closed-form math for Uniform & Masonry and shares `liveResizeBox` with `AssetGalleryLayout`
    /// for Mosaic & Justified so live dragging never computes all N frames twice per frame.
    private func keepTopCard(fromWidth: CGFloat, toWidth: CGFloat, columns cols: Int) {
        guard fromWidth > 150, toWidth > 150, dragController.draggingID == nil, library.heroZoom == nil,
              abs(fromWidth - toWidth) > 0.25 else { return }
        let items = library.filteredAssets
        guard !items.isEmpty else { return }
        let pad: CGFloat = 20 // the grid's top padding
        let inputs = dragController.layoutInputs(for: items, listVersion: library.listVersion)
        let mode = library.viewMode
        let colCount = max(1, cols)

        if dragController.resizeAnchor == nil {
            let old = dragController.resolveLayout(
                items: items, mode: mode, columns: cols, width: fromWidth, library: library, makeActive: false
            ).result.frames
            let top = dragController.scrollOffsetY - pad
            guard top > 0, let i = old.firstIndex(where: { $0.maxY > top }) else { return }
            dragController.resizeAnchor = (items[i].id, (top - old[i].minY) / max(old[i].height, 1))
            dragController.resizeKeepWidth = 0
        }
        dragController.resizeAnchorClear?.cancel()
        dragController.resizeAnchorClear = Task { @MainActor [dragController] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            dragController.resizeAnchor = nil
            dragController.resizeKeepIndices = []
            dragController.resizeKeepUntil = .distantPast
            dragController.resizeKeepWidth = 0
        }
        guard let anchor = dragController.resizeAnchor,
              let idx = inputs.indexByID[anchor.id] else { return }

        let anchorFrame: CGRect
        let newTotalHeight: CGFloat
        var fullFramesForKeep: [CGRect]? = nil
        let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
        let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
        let cachedMasonryPlan: AssetGalleryLayout.MasonryResizePlan? = (mode == .masonry
            && dragController.cachedLayout?.key.listVersion == library.listVersion
            && dragController.cachedLayout?.key.mode == .masonry
            && dragController.cachedLayout?.key.columns == cols
            && dragController.cachedLayout?.key.columnMemoryVersion == colMemVer)
            ? dragController.cachedLayout?.masonryPlan
            : nil

        if mode == .uniform {
            anchorFrame = AssetGalleryLayout.uniformFrame(at: idx, containerWidth: toWidth, columns: colCount, spacing: 14)
            newTotalHeight = AssetGalleryLayout.uniformTotalHeight(count: items.count, containerWidth: toWidth, columns: colCount, spacing: 14)
        } else if let plan = cachedMasonryPlan, idx < plan.slots.count {
            anchorFrame = plan.frame(at: idx, containerWidth: toWidth)
            newTotalHeight = plan.totalHeight(for: toWidth)
        } else {
            let newResult: AssetGalleryLayout.LayoutResult
            if let hit = dragController.liveResizeBox.lookup(
                listVersion: library.listVersion, mode: mode, columns: cols,
                columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                width: toWidth, count: items.count
            ) {
                newResult = hit
            } else {
                let trueRatios = mode.wholePictures ? inputs.ensuredTrueRatios(for: items) : []
                let sizes = mode.wholePictures ? inputs.ensuredPixelSizes(for: items) : []
                let seeds = mode == .mosaic ? inputs.ensuredSeeds(for: items) : []
                let roles = mode == .mosaic ? library.mosaicRoleOverrides(for: items) : []
                let hints = mode == .masonry ? library.columnHints(for: items, columns: cols) : []
                let mosaicKey: Int? = mode == .mosaic
                    ? GridDragController.mosaicCacheKey(
                        listVersion: library.listVersion, columns: cols, mosaicRolesVersion: library.mosaicRolesVersion
                    )
                    : nil
                let computed = AssetGalleryLayout.computeFrames(
                    containerWidth: toWidth,
                    columns: cols,
                    spacing: 14,
                    mode: mode,
                    aspectRatios: inputs.ratios,
                    pixelSizes: sizes,
                    sizeSeeds: seeds,
                    sizeRoles: roles,
                    columnHints: hints,
                    fastMosaicCacheKey: mosaicKey,
                    precomputedTrueRatios: trueRatios,
                    count: items.count
                )
                dragController.liveResizeBox.store(
                    listVersion: library.listVersion, mode: mode, columns: cols,
                    columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                    width: toWidth, result: computed
                )
                newResult = computed
            }
            guard idx < newResult.frames.count else { return }
            anchorFrame = newResult.frames[idx]
            newTotalHeight = newResult.totalHeight
            fullFramesForKeep = newResult.frames
        }

        let viewH = max(300, dragController.gridViewport.height)
        let newContentHeight = newTotalHeight + 2 * pad
        let newMaxScroll = max(0, newContentHeight - viewH)
        let rawTarget = anchorFrame.minY + anchor.ratio * anchorFrame.height + pad
        let target = min(max(0, rawTarget), newMaxScroll)

        // Pin only visible cards around `target` on sudden jumps (maximize / full screen) so separate
        // contentSize / contentOffset passes can never black out the grid; smooth drags stay covered by
        // hysteresis `GridWindow` without scanning all N items or pinning stale offscreen views.
        let isJump = abs(toWidth - fromWidth) > 80
        if isJump {
            var keepIndices = Set<Int>()
            keepIndices.reserveCapacity(96)
            let keepLow = target - 150
            let keepHigh = target + viewH + 150
            if mode == .uniform {
                let cw = max(40, (toWidth - 14 * CGFloat(colCount - 1)) / CGFloat(colCount))
                let stepY = cw + 14
                let firstRow = max(0, Int(floor((keepLow - pad) / max(1, stepY))))
                let lastRow = max(firstRow, Int(ceil((keepHigh - pad) / max(1, stepY))))
                let lo = min(items.count, firstRow * colCount)
                let hi = min(items.count, (lastRow + 1) * colCount)
                for k in lo..<hi { keepIndices.insert(k) }
            } else if let plan = cachedMasonryPlan {
                for k in 0..<plan.slots.count {
                    let f = plan.frame(at: k, containerWidth: toWidth)
                    if f.maxY + pad >= keepLow && f.minY + pad <= keepHigh { keepIndices.insert(k) }
                }
            } else if let frames = fullFramesForKeep {
                for k in 0..<frames.count {
                    let f = frames[k]
                    if f.maxY + pad >= keepLow && f.minY + pad <= keepHigh { keepIndices.insert(k) }
                }
            }
            dragController.resizeKeepIndices = keepIndices
            dragController.resizeKeepWidth = toWidth
            dragController.resizeKeepUntil = Date().addingTimeInterval(0.6)
        }

        guard abs(target - dragController.scrollOffsetY) > 0.5 else { return }
        dragController.lastResizeScrollY = target
        let needsRetry = isJump || target > dragController.maxScrollOffsetY - 1
        if needsRetry {
            let settled = dragController.settledContentHeight
            let band = AssetGalleryLayout.settledVisibleBand(
                liveOffsetY: target,
                viewportHeight: viewH,
                liveWidth: toWidth,
                liveHeight: newContentHeight,
                settledFrames: dragController.cachedLayout?.result.frames ?? [],
                settledHeight: settled,
                mode: mode,
                columns: cols,
                spacing: 14,
                masonryPlan: cachedMasonryPlan,
                liveFrames: fullFramesForKeep
            )
            let visH = max(300, band.visBot - band.visTop)
            let nextWindow = GridWindow(
                low: max(0, band.visTop - min(visH * 0.45, 650)),
                high: band.visBot + min(visH * 0.75, 1000),
                basis: settled > 0 ? settled : newContentHeight
            )
            dragController.builtWindow = nextWindow
            dragController.glideFromY = dragController.scrollOffsetY
            dragController.glideToY = target
            dragController.glideExpectedMaxY = newMaxScroll
            dragController.glideUntil = Date().addingTimeInterval(0.6)
            dragController.glideRetriesLeft = 3
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                window = nextWindow
                scrollPosition.scrollTo(y: target)
            }
        } else {
            // Cancel any stale retry from an earlier step so `followGlideScroll` never yanks us back.
            // Because `GridContent` is `.equatable()`, updating `scrollPosition` rebuilds zero cards
            // while keeping SwiftUI's `ScrollPosition` and AppKit's `NSClipView` 100% in sync.
            dragController.glideUntil = .distantPast
            dragController.glideRetriesLeft = 0
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { scrollPosition.scrollTo(y: target) }
        }
    }

    /// A new layout glides (owner's choice, back in v0.5.150): cards on screen before and after slide to
    /// their new spots, the rest fade where they are, and the top card holds still (glideRearrange). Runs
    /// the moment the layout changes (from LibraryStore), so the page's jump and the cards' glide start
    /// together.
    private func keepTopCard(fromMode oldMode: GridViewMode) {
        guard oldMode != library.viewMode, dragController.draggingID == nil, library.heroZoom == nil else { return }
        let items = library.filteredAssets
        guard !items.isEmpty else { return }
        let width = library.gridLayoutWidth
        let cols = library.renderedGridColumns
        glideRearrange(old: layoutFrames(width: width, columns: cols, items: items, mode: oldMode),
                       new: layoutFrames(width: width, columns: cols, items: items),
                       items: items, animation: GridContent.modeSpring, fade: GridMotion.layoutFade)
    }

    /// A layout switch glide anchored around the top card that moves sideways least.
    /// Cards on screen both before and after glide; the rest fade via pinned copies so nothing flies
    /// across the top edge.
    private func glideRearrange(old: [CGRect], new: [CGRect], items: [AssetItem], animation: Animation,
                                fade: Animation? = nil) {
        guard old.count == items.count, new.count == items.count else { return }
        let pad: CGFloat = 20 // the grid's top padding
        let from = dragController.scrollOffsetY
        let viewHeight = max(1, dragController.gridViewport.height)
        let top = from - pad
        let candidates = items.indices.filter { old[$0].maxY > top && old[$0].minY < top + viewHeight * 0.4 }
        func cost(_ k: Int) -> CGFloat { abs(new[k].minX - old[k].minX) + 0.25 * max(0, old[k].minY - top) }
        var target = from
        if let i = candidates.min(by: { cost($0) < cost($1) }) {
            target = new[i].minY - (old[i].minY - from)
        }
        let contentHeight = (new.map(\.maxY).max() ?? 0) + 2 * pad
        let to = min(max(0, target), max(0, contentHeight - viewHeight))

        let padX: CGFloat = 24
        var keep = Set<String>()
        var hidden = Set<String>()
        var copies: [GhostCard] = []
        var missing: [(copy: String, item: AssetItem)] = []
        let selected = library.selectedAssetID
        for k in items.indices {
            let id = items[k].id
            let a = old[k].offsetBy(dx: padX, dy: pad - from), b = new[k].offsetBy(dx: padX, dy: pad - to)
            let slack: CGFloat = 60
            let before = a.maxY > -slack && a.minY < viewHeight + slack
            let after = b.maxY > -slack && b.minY < viewHeight + slack
            if before || after { keep.insert(id) }
            if before && after { continue }
            hidden.insert(id)
            guard before || after else { continue }
            let image = ThumbnailCache.shared.cachedBestGridThumbnail(for: items[k], upTo: 4096)?.image
            if before { copies.append(GhostCard(id: id + "<", rect: a, image: image, fadesIn: false, selected: id == selected)) }
            if after { copies.append(GhostCard(id: id + ">", rect: b, image: image, fadesIn: true, selected: id == selected)) }
            if image == nil, after { missing.append((id + ">", items[k])) }
        }
        dragController.glideKeepBuilt = keep
        dragController.switchUntil = Date().addingTimeInterval(0.8)
        let next = ghostTarget + 1
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            dragController.glideHidden = hidden
            ghosts = copies
            ghostTarget = next
        }
        withAnimation(fade ?? animation) { ghostPhase = next }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard ghostTarget == next else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                dragController.glideHidden = []
                ghosts = []
            }
        }
        // Copies with no picture in memory (cards never loaded, often many when shrinking) load one now
        // and show it as it arrives; they faded in blank until the real card took over (v0.5.132).
        let tier = ThumbnailCache.gridTiers[0]
        for (copy, item) in missing {
            Task { @MainActor in
                guard let img = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: CGFloat(tier))?.nsImage,
                      ghostTarget == next, let idx = ghosts.firstIndex(where: { $0.id == copy }) else { return }
                let g = ghosts[idx]
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    ghosts[idx] = GhostCard(id: g.id, rect: g.rect, image: img, fadesIn: g.fadesIn, selected: g.selected)
                }
            }
        }
        glideScroll(to: to, contentHeight: contentHeight, animation: animation)
    }

    /// A new column count, like iPhone Photos' zoom: no card travels. The cards on screen are copied into a
    /// layer pinned over the grid; underneath, the grid takes the new layout at once (the top card keeps
    /// its place, as in keepTopCard), starting scaled so the top card lines up with its copy. Both then
    /// scale together around that point while the copy fades out and the grid fades in. Gliding every card
    /// sent dozens across the screen in different directions (a quarter wrapped from one side to the other,
    /// see ARCHITECTURE "Audit of rearranging"), which read as chaos.
    private func crossfadeColumns(from: Int, to: Int, change: () -> Void) {
        let items = library.filteredAssets
        let width = library.gridLayoutWidth
        var t0 = Transaction()
        t0.disablesAnimations = true
        guard from != to, width > 150 else { return withTransaction(t0) { change() } }
        let mode = library.viewMode
        let oldLayout = dragController.resolveLayout(
            items: items, mode: mode, columns: from, width: width, library: library, makeActive: false
        )
        let newLayout = dragController.resolveLayout(
            items: items, mode: mode, columns: to, width: width, library: library, makeActive: true
        )
        crossfadeLayouts(old: oldLayout.result.frames,
                         oldTotalHeight: oldLayout.result.totalHeight,
                         new: newLayout.result.frames,
                         newTotalHeight: newLayout.result.totalHeight,
                         items: items, change: change)
    }

    /// The crossfade behind column changes, scaled so the top card maps exactly onto itself.
    private func crossfadeLayouts(old: [CGRect], oldTotalHeight: CGFloat,
                                  new: [CGRect], newTotalHeight: CGFloat,
                                  items: [AssetItem], change: () -> Void) {
        let view = dragController.gridViewport
        var t0 = Transaction()
        t0.disablesAnimations = true
        guard !items.isEmpty, view.height > 50, dragController.draggingID == nil,
              library.heroZoom == nil else { return withTransaction(t0) { change() } }
        let padX: CGFloat = 24, padY: CGFloat = 20
        guard old.count == items.count, new.count == items.count else { return withTransaction(t0) { change() } }
        // If a previous scale's scroll hasn't reported back yet, start from its intended landing offset
        // rather than the stale pre-scroll offset (which could exceed `old`'s height), and clamp to `old`'s
        // scrollable range so rubber-band overscroll never leaves `candidates` empty.
        let rawScroll = Date() < dragController.glideUntil ? dragController.glideToY : dragController.scrollOffsetY
        let oldMaxScroll = max(0, oldTotalHeight + 2 * padY - view.height)
        let scroll = min(max(0, rawScroll), oldMaxScroll)
        // The card held in place: near the top of the screen, moving sideways least (see glideRearrange;
        // at the very top that's the first card), its top edge kept at its height on screen. It is the
        // point the zoom happens around, so a card that jumped sideways would swing the whole grid.
        let top = scroll - padY
        let topCandidates = items.indices.filter { old[$0].maxY > top && old[$0].minY < top + view.height * 0.4 }
        let candidates = !topCandidates.isEmpty
            ? topCandidates
            : items.indices.filter { old[$0].maxY > top && old[$0].minY < top + view.height }
        func cost(_ k: Int) -> CGFloat { abs(new[k].minX - old[k].minX) + 0.25 * max(0, old[k].minY - top) }
        let i: Int
        if let picked = candidates.min(by: { cost($0) < cost($1) }) {
            i = picked
        } else {
            // Never fall back to index 0 (`new[0] - (old[0] - scroll) == scroll`, which jumps straight to
            // the bottom when shrinking): pick the card nearest `top`.
            i = items.indices.min(by: { abs(old[$0].midY - top) < abs(old[$1].midY - top) }) ?? 0
        }
        let contentHeight = newTotalHeight + 2 * padY
        let newMaxScroll = max(0, contentHeight - view.height)
        let target = new[i].minY - (old[i].minY - scroll)
        let landed = min(max(0, target), newMaxScroll)
        // The top card on screen before and after; the scale and the fixed point that map one onto the other.
        let o = old[i].offsetBy(dx: padX, dy: padY - scroll)
        let n = new[i].offsetBy(dx: padX, dy: padY - landed)
        let k = n.width / max(o.width, 1)
        let padAbove = min(view.height * 0.45, 500)
        let padBelow = min(view.height * 0.85, 900)
        let nextWindow = GridWindow(
            low: max(0, landed - padAbove),
            high: landed + view.height + padBelow,
            basis: contentHeight
        )
        dragController.builtWindow = nextWindow
        guard abs(1 - k) > 0.01 else {
            dragController.crossfadeBuiltIndices = []
            dragController.settledContentHeight = contentHeight
            dragController.glideFromY = scroll
            dragController.glideToY = landed
            dragController.glideExpectedMaxY = newMaxScroll
            dragController.glideUntil = Date().addingTimeInterval(0.7)
            dragController.glideRetriesLeft = 3
            return withTransaction(t0) {
                change()
                crossfade = nil
                window = nextWindow
                scrollPosition.scrollTo(y: landed)
            }
        }
        let pivot = CGPoint(x: (n.minX - k * o.minX) / (1 - k), y: (n.minY - k * o.minY) / (1 - k))
        // The copies: every card showing now, with whatever picture is already in memory.
        var copies: [GhostCard] = []
        for (idx, f) in old.enumerated() {
            let r = f.offsetBy(dx: padX, dy: padY - scroll)
            guard r.maxY > 0, r.minY < view.height else { continue }
            let item = items[idx]
            copies.append(GhostCard(
                id: item.id, rect: r,
                image: ThumbnailCache.shared.cachedBestGridThumbnail(for: item, upTo: 4096)?.image,
                fadesIn: false, selected: library.selectedAssetID == item.id
            ))
        }
        let fade = GridCrossfade(cards: copies, scale: k, pivot: pivot,
                                 contentPivot: CGPoint(x: pivot.x, y: pivot.y + landed))
        // Only mount the cards visible during the scale (+ zoom reach) on frame 1 so a 10,000-photo
        // folder builds the exact same ~40-70 cards as a small folder; offscreen scroll buffer expands
        // quietly once the 0.34s crossfade ends.
        let reach = max(0, k - 1) * view.height + 60
        var visibleIndices: [Int] = []
        visibleIndices.reserveCapacity(96)
        for idx in 0..<new.count {
            let f = new[idx]
            let y = f.minY + padY - landed
            if f.maxY + padY - landed > -reach && y < view.height + reach {
                visibleIndices.append(idx)
            }
        }
        dragController.crossfadeBuiltIndices = visibleIndices
        dragController.settledContentHeight = contentHeight
        // If the scroll view can't take the spot yet (or shrinks and clamps before landing), ask again
        // once it adopts the new height (see followGlideScroll).
        dragController.glideFromY = scroll
        dragController.glideToY = landed
        dragController.glideExpectedMaxY = newMaxScroll
        dragController.glideUntil = Date().addingTimeInterval(0.7)
        dragController.glideRetriesLeft = 3
        let next = fadeTarget + 1
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            change()
            window = nextWindow
            scrollPosition.scrollTo(y: landed)
            crossfade = fade
            fadeTarget = next
        }
        // Counts up, so it's always a real change (see glideScroll).
        withAnimation(GridMotion.crossfade) { fadePhase = next }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard fadeTarget == next else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { crossfade = nil }
        }
    }

    /// Keeps the cards still on screen while they rearrange, without ever animating the scroll view.
    /// The scroll view jumps to its final spot at once, the cards are drawn shifted back by the same
    /// distance (so nothing moves that frame), and the shift glides to zero on the cards' own spring:
    /// one motion, one curve. Animating the scroll view instead ran its own motion beside the cards'
    /// spring (SwiftUI applies a scroll and a content change in separate passes), and the grid wobbled.
    /// The usual "FLIP" technique: jump to the end, invert with a shift, play the shift back.
    private func glideScroll(to target: CGFloat, contentHeight: CGFloat, animation: Animation) {
        let maxOffset = max(0, contentHeight - dragController.gridViewport.height)
        let to = min(max(0, target), maxOffset)
        let delta = to - dragController.scrollOffsetY
        guard abs(delta) > 0.5 else { return }
        var t = Transaction()
        t.disablesAnimations = true
        let next = glideTarget + 1
        dragController.glideFromY = dragController.scrollOffsetY
        dragController.glideToY = to
        dragController.glideExpectedMaxY = maxOffset
        dragController.glideUntil = Date().addingTimeInterval(0.8)
        dragController.glideRetriesLeft = 3
        withTransaction(t) {
            scrollPosition.scrollTo(y: to)
            glideDelta = delta
            glideTarget = next
        }
        // The phase only ever counts up, so this is always a real change that starts in the same frame as
        // the cards' glide. Setting a shift and clearing it in one moment was sometimes merged into "no
        // change" and flashed (v0.5.125); clearing it a tick later put the two glides a frame out of step,
        // and the top card wobbled (v0.5.126).
        withAnimation(animation) { glidePhase = next }
    }

    /// During a glide, keeps the shift equal to how far the scroll view really moved. The scroll view may
    /// take the new spot a frame late, or stop at the old page's bottom when the new page is taller (it
    /// hasn't learned the new height yet); a shift sized for the intended jump then pushed the whole grid
    /// down, showing empty space above it and pouring cards in from above (large sizes, v0.5.130). Once the
    /// page is tall enough, the landing spot is asked for once more.
    private func followGlideScroll(offset: CGFloat, maxOffset: CGFloat) {
        guard Date() < dragController.glideUntil else { return }
        if glidePhase != glideTarget {
            let real = offset - dragController.glideFromY
            if abs(real - glideDelta) > 0.5 {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { glideDelta = real }
            }
        }
        let to = dragController.glideToY
        let hasNewHeight = abs(maxOffset - dragController.glideExpectedMaxY) < 40
        // Only mark landed once the scroll view has ALSO adopted the new page height; otherwise a later
        // shrink pass can clamp the scroll offset to the bottom after we stopped watching.
        if abs(offset - to) <= 0.5, hasNewHeight {
            dragController.glideUntil = .distantPast
            return
        }
        // Only consume a retry once the scroll view actually has the new height (never burn the retry
        // on the old pre-shrink maxOffset, which left shrinking pages clamped at the very bottom).
        if dragController.glideRetriesLeft > 0, hasNewHeight, maxOffset >= to - 0.5, abs(offset - to) > 0.5 {
            dragController.glideRetriesLeft -= 1
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { scrollPosition.scrollTo(y: to) }
        }
    }

    /// The grid's full height right now, with its top and bottom padding.
    private func currentContentHeight() -> CGFloat {
        let frames = layoutFrames(width: library.gridLayoutWidth, columns: library.renderedGridColumns,
                                  items: library.filteredAssets)
        return (frames.map(\.maxY).max() ?? 0) + 40
    }

    /// Where a picture sits in the grid's layout right now (nil if it isn't shown).
    private func layoutFrame(of id: String) -> CGRect? {
        let items = library.filteredAssets
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        // The current column count, read fresh: this runs from closures the grid handed out when it
        // appeared, whose own `columns` is frozen at that moment. Using it scrolled to wrong places after
        // the size slider moved (closing the viewer, Mosaic − and +).
        let cols = library.renderedGridColumns
        let width = library.gridLayoutWidth
        let mode = library.viewMode
        if let cached = dragController.cachedLayout,
           cached.key.listVersion == library.listVersion,
           cached.key.mode == mode,
           cached.key.columns == cols,
           abs(cached.key.width - width) < 0.5,
           cached.key.columnMemoryVersion == (mode == .masonry ? library.columnMemoryVersion : 0),
           cached.key.mosaicRolesVersion == (mode == .mosaic ? library.mosaicRolesVersion : 0),
           idx < cached.result.frames.count {
            return cached.result.frames[idx]
        }
        let frames = AssetGalleryLayout.computeFrames(
            containerWidth: width,
            columns: cols,
            spacing: 14,
            mode: mode,
            aspectRatios: items.map(\.aspectRatio),
            pixelSizes: items.map(\.pixelSize),
            sizeSeeds: items.map(\.layoutSeed),
            sizeRoles: library.mosaicRoleOverrides(for: items),
            columnHints: mode == .masonry ? library.columnHints(for: items, columns: cols) : [],
            count: items.count
        ).frames
        return idx < frames.count ? frames[idx] : nil
    }

    /// Arrow keys: scroll just enough to show the selected card.
    private func scrollSelectionIntoView() {
        guard let id = library.selectedAssetID else { return }
        reveal(id, animated: true)
    }

    /// Scrolls just enough to show a picture's whole card; returns target scroll Y if a scroll started,
    /// or nil if it was already in full view. Its position comes from the same maths as the layout, not
    /// from the card itself, which may only just have been built (asking the card made the scroll jump now and then).
    @discardableResult
    private func reveal(_ id: String, animated: Bool) -> CGFloat? {
        guard let frame = layoutFrame(of: id) else { return nil }
        let card = frame.offsetBy(dx: 0, dy: 20) // the grid's top padding
        let viewHeight = dragController.gridViewport.height
        guard viewHeight > 0 else { return nil }
        let top = dragController.scrollOffsetY
        let gap: CGFloat = 14
        var target = top
        if card.minY - gap < top || card.height + gap * 2 > viewHeight {
            target = card.minY - gap
        } else if card.maxY + gap > top + viewHeight {
            target = card.maxY + gap - viewHeight
        }
        target = min(max(0, target), dragController.maxScrollOffsetY)
        guard abs(target - top) > 0.5 else { return nil }
        if animated {
            withAnimation(.easeOut(duration: 0.14)) { scrollPosition.scrollTo(y: target) }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { scrollPosition.scrollTo(y: target) }
        }
        return target
    }
}

/// The settled-coordinate vertical band of cards currently mounted by `GridContent`.
struct GridWindow: Equatable {
    var low: CGFloat
    var high: CGFloat
    /// The settled layout height `low`/`high` were measured against (0 = unknown). If the settled layout
    /// has changed since, `GridContent` rescales `low`/`high` to match.
    var basis: CGFloat
}

/// A built card: its picture, and its place in the view (cards keep their identity by picture, so a
/// sort moves them instead of rebuilding them).
private struct BuiltTile: Identifiable {
    let index: Int
    let item: AssetItem
    var id: String { item.id }
}

/// The cards. Every card's position is worked out (cheap maths), but only cards within about one and a
/// half screens of the view are built, so a folder of thousands scrolls as smoothly as a small one.
/// Rebuilt when the library or column count changes, or every half screen of scrolling, never every frame.
private struct GridContent: View, Equatable {
    let library: LibraryStore
    let columns: Int
    let window: GridWindow
    let isCrossfading: Bool
    @Environment(\.displayScale) private var displayScale
    private var dragController: GridDragController { library.drag }

    nonisolated static func == (lhs: GridContent, rhs: GridContent) -> Bool {
        lhs.library === rhs.library
            && lhs.columns == rhs.columns
            && lhs.window == rhs.window
            && lhs.isCrossfading == rhs.isCrossfading
    }

    var body: some View {
        let items = library.filteredAssets
        let renderedColumns = columns
        let mode = library.viewMode
        // Keep SwiftUI's @Observable tracking attached to mosaicRoles & columnMemory even when
        // resolveCachedLayout hits the LRU cache (whose keys use @ObservationIgnored counters).
        let _ = mode == .mosaic ? library.mosaicRoles.count : (mode == .masonry ? library.columnMemory.count : 0)
        let settledWidth = library.previewLayoutWidth
        let selectedID = library.selectedAssetID
        let hoveredID = dragController.hoveredID
        let hoveredStep = dragController.hoveredStep
        let isDragging = dragController.draggingID != nil
        let cached = resolveCachedLayout(
            items: items, mode: mode, columns: renderedColumns, settledWidth: settledWidth
        )

        let frames = cached.result.frames
        let tileRoles = cached.tileRoles
        let cols = max(1, renderedColumns)
        // Settled width, not the live one: while the sidebar/Inspector slide, the layout resizes the cards
        // itself, and nothing here rebuilds or reloads until the width stops changing.
        let colWidth = max(40, (settledWidth - 14 * CGFloat(cols - 1)) / CGFloat(cols))
        let screenScale = displayScale > 0 ? displayScale : 2
        let revealDate = library.gridRevealDate

        // Which cards to build: the hysteresis band around the viewport plus any dragged/gliding cards.
        let settledHeight = cached.result.totalHeight + 40 // plus the grid's top and bottom padding
        let _ = recordSettledHeight(settledHeight)
        let basisScale: CGFloat = window.basis > 0 ? settledHeight / window.basis : 1
        let low = window.low * basisScale
        let high = window.high * basisScale
        let pinned: Set<String> = (dragController.draggingID != nil || dragController.hiddenID != nil)
            ? Set([dragController.draggingID, dragController.hiddenID].compactMap { $0 })
            : []
        let keep: Set<String> = Date() < dragController.switchUntil ? dragController.glideKeepBuilt : []
        let resizeKeep: Set<Int> = Date() < dragController.resizeKeepUntil ? dragController.resizeKeepIndices : []
        let built: [Int] = (isCrossfading && !dragController.crossfadeBuiltIndices.isEmpty && (dragController.crossfadeBuiltIndices.last ?? -1) < items.count)
            ? dragController.crossfadeBuiltIndices
            : visibleBuiltIndices(
                items: items, frames: frames, low: low, high: high, pinned: pinned, keep: keep, resizeKeep: resizeKeep
            )

        let viewH = max(400, dragController.gridViewport.height > 50 ? dragController.gridViewport.height : 900)
        let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
        let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
        let liveWidth = library.gridLayoutWidth
        let liveFrames: [CGRect]? = mode.wholePictures
            ? dragController.liveResizeBox.lookup(
                listVersion: library.listVersion, mode: mode, columns: renderedColumns,
                columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                width: liveWidth, count: frames.count
            )?.frames
            : nil
        let approxLiveH: CGFloat = {
            if mode == .uniform {
                return AssetGalleryLayout.uniformTotalHeight(count: items.count, containerWidth: liveWidth, columns: renderedColumns, spacing: 14) + 40
            }
            if mode == .masonry, let plan = cached.masonryPlan {
                return plan.totalHeight(for: liveWidth) + 40
            }
            return settledHeight
        }()
        let visBand = AssetGalleryLayout.settledVisibleBand(
            liveOffsetY: dragController.scrollOffsetY,
            viewportHeight: viewH,
            liveWidth: liveWidth,
            liveHeight: approxLiveH,
            settledFrames: frames,
            settledHeight: settledHeight,
            mode: mode,
            columns: renderedColumns,
            spacing: 14,
            masonryPlan: cached.masonryPlan,
            liveFrames: liveFrames
        )
        let visLow = visBand.visTop - 220
        let visHigh = visBand.visBot + 220
        let scrollDir = dragController.scrollDirection

        AssetGalleryLayout(
            columns: renderedColumns,
            spacing: 14,
            mode: mode,
            aspectRatios: cached.ratios,
            pixelSizes: cached.sizes,
            sizeSeeds: cached.seeds,
            sizeRoles: cached.roles,
            columnHints: cached.hints,
            fastMosaicCacheKey: cached.fastMosaicCacheKey,
            precomputedTrueRatios: cached.trueRatios,
            masonryPlan: cached.masonryPlan,
            liveResizeBox: dragController.liveResizeBox,
            listVersion: library.listVersion,
            columnMemoryVersion: colMemVer,
            mosaicRolesVersion: rolesVer,
            builtIndices: built,
            precomputedWidth: settledWidth,
            precomputedResult: cached.result
        ) {
            ForEach(built.map { BuiltTile(index: $0, item: items[$0]) }) { tile in
                let index = tile.index
                let item = tile.item
                let tileFrame = index < frames.count ? frames[index] : .zero
                let zone: TileLoadZone = (tileFrame.maxY >= visLow && tileFrame.minY <= visHigh)
                    ? .visible
                    : ((scrollDir >= 0 ? tileFrame.minY > visHigh : tileFrame.maxY < visLow) ? .ahead : .behind)
                let cardHovered = item.id == hoveredID && !isDragging
                AssetTileView(
                    item: item,
                    library: library,
                    mosaicRole: index < tileRoles.count ? tileRoles[index] : nil,
                    previewTier: ThumbnailCache.gridTier(
                        forCard: mode.wholePictures && index < frames.count
                            ? tileFrame.size
                            : CGSize(
                                width: colWidth,
                                height: mode == .uniform ? colWidth : colWidth / max(0.05, item.aspectRatio)
                            ),
                        aspectRatio: item.aspectRatio,
                        scale: screenScale
                    ),
                    isSelected: item.id == selectedID,
                    isHovered: cardHovered,
                    hoveredStep: cardHovered ? hoveredStep : nil,
                    isInViewport: zone == .visible,
                    initialZone: zone
                )
                .equatable()
                .modifier(TileEntrance(row: index / cols, token: library.gridRevealToken, revealDate: revealDate))
                .id(item.id)
            }
        }
        .overlay {
            GridInteractionOverlay(library: library)
        }
        .overlay(alignment: .topLeading) {
            GridDragOverlay(controller: dragController)
        }
        .onDrop(
            of: [.assetManagerID],
            delegate: GridReorderDropDelegate(
                controller: dragController,
                library: library
            )
        )
        .onGeometryChange(for: CGPoint.self) { geo in
            geo.frame(in: .global).origin
        } action: { origin in
            dragController.layoutMoved(to: origin)
        }
        .onGeometryChange(for: CGFloat.self) { geo in
            max(100, geo.size.width)
        } action: { oldWidth, newWidth in
            if oldWidth > 100, abs(newWidth - oldWidth) > 0.25 {
                dragController.keepTopCard?(oldWidth, newWidth, renderedColumns)
            }
            library.gridLayoutWidth = newWidth
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .animation(Self.modeSpring, value: mode)
    }

    /// How cards glide to a new layout (the grid scrolls with the same curve, see keepTopCard(fromMode:)).
    static var modeSpring: Animation { GridMotion.layoutChange }

    private func resolveCachedLayout(
        items: [AssetItem],
        mode: GridViewMode,
        columns renderedColumns: Int,
        settledWidth: CGFloat
    ) -> GridDragController.CachedGridLayout {
        let builtCache = dragController.resolveLayout(
            items: items,
            mode: mode,
            columns: renderedColumns,
            width: settledWidth,
            library: library,
            makeActive: true
        )
        let inputs = dragController.layoutInputs(for: items, listVersion: library.listVersion)
        dragController.noteLayout(
            ids: inputs.ids, frames: builtCache.result.frames, mode: mode, sort: library.sortOrder, view: library.currentViewKey
        )
        return builtCache
    }

    private func visibleBuiltIndices(
        items: [AssetItem],
        frames: [CGRect],
        low: CGFloat,
        high: CGFloat,
        pinned: Set<String>,
        keep: Set<String>,
        resizeKeep: Set<Int> = []
    ) -> [Int] {
        let hasPinned = !pinned.isEmpty
        let hasKeep = !keep.isEmpty
        let hasResizeKeep = !resizeKeep.isEmpty
        var built: [Int] = []
        built.reserveCapacity(128)
        for i in 0..<items.count {
            if i < frames.count {
                let f = frames[i]
                if f.maxY >= low && f.minY <= high {
                    built.append(i)
                    continue
                }
            }
            if (hasResizeKeep && resizeKeep.contains(i))
                || (hasPinned && pinned.contains(items[i].id))
                || (hasKeep && keep.contains(items[i].id)) {
                built.append(i)
            }
        }
        return built
    }

    private func recordSettledHeight(_ height: CGFloat) {
        if dragController.settledContentHeight != height {
            dragController.settledContentHeight = height
        }
    }
}

/// A copy of a card that fades instead of gliding, at its place on screen (before or after).
struct GhostCard: Identifiable {
    let id: String
    let rect: CGRect
    let image: NSImage?
    let fadesIn: Bool
    let selected: Bool
}

/// The copies, pinned to the screen so the grid's scrolling and shifting can't move them: outgoing
/// ones fade out where they were, incoming ones fade in where they land. When the glide ends the real
/// cards take over at the same spots. Moving fading cards inside the grid against its shift went out
/// of step whenever the scroll view moved late, and they slid in from above (v0.5.131).
private struct GhostCards: View, @preconcurrency Animatable {
    let cards: [GhostCard]
    var phase: Double
    let target: Double
    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    var body: some View {
        let t = 1 - min(1, max(0, target - phase))
        ZStack(alignment: .topLeading) {
            ForEach(cards) { card in
                Group {
                    if let image = card.image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        StudioTheme.bgSurface
                    }
                }
                .frame(width: card.rect.width, height: card.rect.height)
                .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                        .stroke(card.selected ? StudioTheme.accentFocus : Color.white.opacity(0.06),
                                lineWidth: card.selected ? 2 : 1)
                )
                // In quickly (no hole while it fades in), out at the glide's pace.
                .opacity(card.fadesIn ? min(1, 1.8 * t) : 1 - t)
                .offset(x: card.rect.minX, y: card.rect.minY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

/// Draws the grid shifted down by `delta` × (target − phase); only the phase animates (see glideScroll).
private struct GlideShift: ViewModifier, @preconcurrency Animatable {
    var phase: Double
    let target: Double
    let delta: CGFloat
    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    func body(content: Content) -> some View {
        content.offset(y: delta * CGFloat(min(1, max(0, target - phase))))
    }
}

/// One column change's crossfade: the copied cards (screen positions), how much the cards grow (new
/// width ÷ old), and the point both layers scale around, on screen and in the grid's own coordinates.
struct GridCrossfade {
    let cards: [GhostCard]
    let scale: CGFloat
    let pivot: CGPoint
    let contentPivot: CGPoint
}

/// How far a crossfade has got (0 → 1) from an up-counting phase (see GlideShift).
private func crossfadeProgress(phase: Double, target: Double) -> CGFloat {
    CGFloat(1 - min(1, max(0, target - phase)))
}

private func scaled(about p: CGPoint, by s: CGFloat) -> CGAffineTransform {
    CGAffineTransform(translationX: p.x, y: p.y).scaledBy(x: s, y: s).translatedBy(x: -p.x, y: -p.y)
}

/// The real grid during a crossfade: starts scaled by 1 ÷ growth (so the top card matches its copy),
/// ends at normal size; fades in twice as fast as the copy fades out, so the screen never dips.
private struct GridFadeIn: ViewModifier, @preconcurrency Animatable {
    var phase: Double
    let target: Double
    let scale: CGFloat
    let pivot: CGPoint
    let active: Bool
    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    func body(content: Content) -> some View {
        let t = crossfadeProgress(phase: phase, target: target)
        let s = (1 + (scale - 1) * t) / scale
        content
            .opacity(active ? Double(min(1, 2 * t)) : 1)
            .transformEffect(scale == 1 ? .identity : scaled(about: pivot, by: s))
    }
}

/// The copy of the old grid, pinned over the screen: grows by the same amount and fades out.
private struct GhostGrid: View, @preconcurrency Animatable {
    let fade: GridCrossfade
    var phase: Double
    let target: Double
    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    var body: some View {
        let t = crossfadeProgress(phase: phase, target: target)
        ZStack(alignment: .topLeading) {
            ForEach(fade.cards) { card in
                Group {
                    if let image = card.image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        StudioTheme.bgSurface
                    }
                }
                .frame(width: card.rect.width, height: card.rect.height)
                .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                        .stroke(card.selected ? StudioTheme.accentFocus : Color.white.opacity(0.06),
                                lineWidth: card.selected ? 2 : 1)
                )
                .offset(x: card.rect.minX, y: card.rect.minY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transformEffect(scaled(about: fade.pivot, by: 1 + (fade.scale - 1) * t))
        .opacity(Double(1 - t))
        .clipped()
    }
}

/// Motion shared by everything that changes the layout (menu, shortcut, the grid's own glide and scroll).
enum GridMotion {
    /// A layout switch glides: cards ease in briefly, then decelerate over a long, soft landing (CSS's
    /// standard "ease" curve, 0.55s). Not a strong ease-in-out: it holds still, then whips through the
    /// middle at ~3× average speed and brakes, which the owner felt as "a bungee cord snapping" (v0.5.137).
    /// No bounce: the menu's springy animation (damping 0.78) once overshot by tens of points (v0.5.122),
    /// and a critically damped spring started at full speed. With Reduce Motion on, the switch is instant.
    static var layoutChange: Animation {
        reduceMotion ? .linear(duration: 0) : .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.55)
    }
    /// Cards that fade during a layout switch: entering and leaving take a strong ease-out, same length.
    static var layoutFade: Animation {
        reduceMotion ? .linear(duration: 0) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.55)
    }
    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// A column change's scale and crossfade: quick and calm, no overshoot (iPhone Photos' is about 0.3s).
    static let crossfade = Animation.spring(response: 0.34, dampingFraction: 1)
}

/// Unified single-identity SwiftUI Layout for Masonry, Mosaic and Uniform.
/// Because every tile keeps the exact same view identity across column changes and mode switches,
/// SwiftUI physically glides and resizes every image with zero cross-dissolve or ghosting.
struct AssetGalleryLayout: Layout {
    let columns: Int
    let spacing: CGFloat
    let mode: GridViewMode
    /// One per picture in the view, built or not.
    let aspectRatios: [CGFloat]
    /// Real pixel sizes, one per picture (Mosaic only; empty otherwise).
    var pixelSizes: [CGSize] = []
    /// Mosaic: each picture's fixed nudge seed (AssetItem.layoutSeed); empty otherwise.
    var sizeSeeds: [UInt64] = []
    /// Mosaic: sizes chosen with − and + per picture (-1 = automatic); empty when none.
    var sizeRoles: [Int] = []
    /// Remembered Masonry column per picture (-1 = none; empty when not remembering).
    var columnHints: [Int] = []
    /// O(1) cache key for Mosaic slice trees so width/column layout passes skip hashing all items.
    var fastMosaicCacheKey: Int? = nil
    /// Precomputed true aspect ratios for Justified/Mosaic so live resizes skip remapping N items.
    var precomputedTrueRatios: [CGFloat] = []
    /// Precomputed column assignments & cumulative inverse ratios for O(1)/O(visible) Masonry resizes.
    var masonryPlan: MasonryResizePlan? = nil
    /// Shared 1-slot live-width cache so `keepTopCard` and `AssetGalleryLayout` never compute twice.
    var liveResizeBox: GridDragController.LiveResizeLayoutBox? = nil
    var listVersion: Int = -1
    var columnMemoryVersion: Int = 0
    var mosaicRolesVersion: Int = 0
    /// Which pictures the subviews are (in order). nil = every picture is built.
    var builtIndices: [Int]? = nil
    /// Settled-width frames already computed by `GridContent`, so scrolling never runs `computeFrames` twice.
    var precomputedWidth: CGFloat = -1
    var precomputedResult: LayoutResult? = nil

    struct LayoutResult {
        let frames: [CGRect]
        let totalHeight: CGFloat
    }

    /// Column assignments in Masonry never change with width (judged at fixed 240pt), so each card's
    /// frame at any live width `W` is an O(1) linear formula: `y = colWidth(W) * invSumAbove + spacing * countAbove`.
    struct MasonryResizePlan {
        struct Slot {
            let col: Int
            let invRatio: CGFloat
            let invSumAbove: CGFloat
            let countAbove: Int
        }
        let columns: Int
        let spacing: CGFloat
        let slots: [Slot]
        let colTotalInvSum: [CGFloat]
        let colTotalCount: [Int]

        func colWidth(for containerWidth: CGFloat) -> CGFloat {
            let colCount = max(1, columns)
            return max(40, (containerWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        }

        func totalHeight(for containerWidth: CGFloat) -> CGFloat {
            guard !slots.isEmpty, containerWidth.isFinite, containerWidth > 0 else { return 0 }
            let cw = colWidth(for: containerWidth)
            var maxH: CGFloat = 0
            for c in 0..<colTotalInvSum.count {
                let h = cw * colTotalInvSum[c] + spacing * CGFloat(colTotalCount[c])
                if h > maxH { maxH = h }
            }
            return max(0, maxH - spacing)
        }

        func frame(at idx: Int, containerWidth: CGFloat) -> CGRect {
            let cw = colWidth(for: containerWidth)
            let s = slots[idx]
            let x = CGFloat(s.col) * (cw + spacing)
            let y = cw * s.invSumAbove + spacing * CGFloat(s.countAbove)
            return CGRect(x: x, y: y, width: cw, height: cw * s.invRatio)
        }
    }

    static func uniformTotalHeight(count: Int, containerWidth: CGFloat, columns: Int, spacing: CGFloat) -> CGFloat {
        guard count > 0, containerWidth.isFinite, containerWidth > 0 else { return 0 }
        let colCount = max(1, columns)
        let cw = max(40, (containerWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        let rows = (count + colCount - 1) / colCount
        return CGFloat(rows) * cw + CGFloat(max(0, rows - 1)) * spacing
    }

    /// Maps a live viewport `[liveOffsetY, liveOffsetY + viewportHeight]` at `liveWidth` into the exact
    /// settled-layout Y band `[visTop, visBot]` in O(1)/O(log N), eliminating deep-scroll linear drift.
    static func settledVisibleBand(
        liveOffsetY: CGFloat,
        viewportHeight: CGFloat,
        liveWidth: CGFloat,
        liveHeight: CGFloat,
        settledFrames: [CGRect],
        settledHeight: CGFloat,
        mode: GridViewMode,
        columns: Int,
        spacing: CGFloat,
        masonryPlan: MasonryResizePlan?,
        liveFrames: [CGRect]?
    ) -> (visTop: CGFloat, visBot: CGFloat) {
        let pad: CGFloat = 20
        let liveTop = max(0, liveOffsetY - pad)
        let viewH = max(300, viewportHeight)
        let liveBot = liveTop + viewH
        let count = settledFrames.count
        guard count > 0, settledHeight > 0 else { return (liveTop, liveBot) }
        if abs(settledHeight - liveHeight) < 2 {
            return (liveTop, liveBot)
        }
        let colCount = max(1, columns)
        if mode == .uniform, liveWidth.isFinite, liveWidth > 40 {
            let liveCW = max(40, (liveWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
            let liveStep = liveCW + spacing
            let r0 = max(0, Int(floor(liveTop / max(1, liveStep))))
            let r1 = max(r0, Int(ceil(liveBot / max(1, liveStep))))
            let i0 = min(count - 1, r0 * colCount)
            let i1 = min(count - 1, (r1 + 1) * colCount - 1)
            return (settledFrames[i0].minY, settledFrames[i1].maxY)
        }
        if mode == .masonry, let plan = masonryPlan, plan.slots.count == count, liveWidth.isFinite, liveWidth > 40 {
            var lo = 0, hi = count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if plan.frame(at: mid, containerWidth: liveWidth).maxY < liveTop {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            let topIdx = lo
            lo = topIdx; hi = count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if plan.frame(at: mid, containerWidth: liveWidth).minY > liveBot {
                    hi = mid - 1
                } else {
                    lo = mid
                }
            }
            let botIdx = lo
            let slack = colCount * 2
            let scanStart = max(0, topIdx - slack)
            let scanEnd = min(count - 1, botIdx + slack)
            var minSettled = CGFloat.infinity
            var maxSettled: CGFloat = 0
            for k in scanStart...scanEnd {
                let lf = plan.frame(at: k, containerWidth: liveWidth)
                if lf.maxY >= liveTop && lf.minY <= liveBot {
                    let sf = settledFrames[k]
                    if sf.minY < minSettled { minSettled = sf.minY }
                    if sf.maxY > maxSettled { maxSettled = sf.maxY }
                }
            }
            if minSettled.isFinite && maxSettled >= minSettled {
                return (minSettled, maxSettled)
            }
            return (settledFrames[topIdx].minY, settledFrames[botIdx].maxY)
        }
        if let liveFrames, liveFrames.count == count {
            var lo = 0, hi = count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if liveFrames[mid].maxY < liveTop { lo = mid + 1 } else { hi = mid }
            }
            let topIdx = lo
            lo = topIdx; hi = count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if liveFrames[mid].minY > liveBot { hi = mid - 1 } else { lo = mid }
            }
            let botIdx = lo
            let slack = 16
            let scanStart = max(0, topIdx - slack)
            let scanEnd = min(count - 1, botIdx + slack)
            var minSettled = CGFloat.infinity
            var maxSettled: CGFloat = 0
            for k in scanStart...scanEnd {
                let lf = liveFrames[k]
                if lf.maxY >= liveTop && lf.minY <= liveBot {
                    let sf = settledFrames[k]
                    if sf.minY < minSettled { minSettled = sf.minY }
                    if sf.maxY > maxSettled { maxSettled = sf.maxY }
                }
            }
            if minSettled.isFinite && maxSettled >= minSettled {
                return (minSettled, maxSettled)
            }
            return (settledFrames[topIdx].minY, settledFrames[botIdx].maxY)
        }
        let scale = settledHeight / max(1, liveHeight)
        return (liveTop * scale, liveBot * scale)
    }

    static func uniformFrame(at idx: Int, containerWidth: CGFloat, columns: Int, spacing: CGFloat) -> CGRect {
        let colCount = max(1, columns)
        let cw = max(40, (containerWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        let col = idx % colCount
        let row = idx / colCount
        return CGRect(x: CGFloat(col) * (cw + spacing), y: CGFloat(row) * (cw + spacing), width: cw, height: cw)
    }

    static func computeMasonryWithPlan(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        columnHints: [Int] = [],
        count: Int
    ) -> (result: LayoutResult, plan: MasonryResizePlan) {
        let colCount = max(1, columns)
        guard count > 0, containerWidth > 0 else {
            return (
                LayoutResult(frames: [], totalHeight: 0),
                MasonryResizePlan(columns: colCount, spacing: spacing, slots: [], colTotalInvSum: [], colTotalCount: [])
            )
        }
        let colWidth = max(40, (containerWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        var frames: [CGRect] = []
        frames.reserveCapacity(count)
        var slots: [MasonryResizePlan.Slot] = []
        slots.reserveCapacity(count)
        var colInvSum = Array(repeating: CGFloat(0), count: colCount)
        var colCountSoFar = Array(repeating: 0, count: colCount)
        var refHeights = Array(repeating: CGFloat(0), count: colCount)
        let refWidth: CGFloat = 240
        for idx in 0..<count {
            let base = idx % colCount
            var col = base
            if base > 0, refHeights[base - 1] < refHeights[col] - 0.5 { col = base - 1 }
            if base + 1 < colCount, refHeights[base + 1] < refHeights[col] - 0.5 { col = base + 1 }
            if idx < columnHints.count, columnHints[idx] >= 0, columnHints[idx] < colCount { col = columnHints[idx] }
            let rawRatio = idx < aspectRatios.count ? aspectRatios[idx] : 1.0
            let safeRatio = (rawRatio.isFinite && rawRatio > 0) ? min(max(rawRatio, 0.35), 4.0) : 1.0
            let invRatio = 1.0 / safeRatio
            let invAbove = colInvSum[col]
            let cntAbove = colCountSoFar[col]
            slots.append(MasonryResizePlan.Slot(col: col, invRatio: invRatio, invSumAbove: invAbove, countAbove: cntAbove))
            let x = CGFloat(col) * (colWidth + spacing)
            let y = colWidth * invAbove + spacing * CGFloat(cntAbove)
            let tileH = colWidth * invRatio
            frames.append(CGRect(x: x, y: y, width: colWidth, height: tileH))
            colInvSum[col] = invAbove + invRatio
            colCountSoFar[col] = cntAbove + 1
            refHeights[col] += refWidth * invRatio + spacing
        }
        let plan = MasonryResizePlan(
            columns: colCount, spacing: spacing, slots: slots,
            colTotalInvSum: colInvSum, colTotalCount: colCountSoFar
        )
        return (LayoutResult(frames: frames, totalHeight: plan.totalHeight(for: containerWidth)), plan)
    }

    static func computeFrames(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        mode: GridViewMode,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize] = [],
        sizeSeeds: [UInt64] = [],
        sizeRoles: [Int] = [],
        columnHints: [Int] = [],
        fastMosaicCacheKey: Int? = nil,
        precomputedTrueRatios: [CGFloat]? = nil,
        count: Int
    ) -> LayoutResult {
        guard count > 0 else {
            return LayoutResult(frames: [], totalHeight: 0)
        }
        // SwiftUI sometimes asks how the grid would look in an endless or zero width (v0.5.99).
        // Sanitize for ALL modes so Uniform/Masonry never produce NaN/Inf frames or crash Mosaic.
        if !containerWidth.isFinite || containerWidth <= 0 {
            if containerWidth <= 0 && containerWidth.isFinite {
                return LayoutResult(frames: [], totalHeight: 0)
            }
            let fallback: CGFloat = 1000
            return computeFrames(
                containerWidth: fallback, columns: columns, spacing: spacing, mode: mode,
                aspectRatios: aspectRatios, pixelSizes: pixelSizes, sizeSeeds: sizeSeeds, sizeRoles: sizeRoles,
                columnHints: columnHints, fastMosaicCacheKey: fastMosaicCacheKey,
                precomputedTrueRatios: precomputedTrueRatios, count: count
            )
        }
        let colCount = max(1, columns)
        let totalSpacing = spacing * CGFloat(colCount - 1)
        let colWidth = max(40, (containerWidth - totalSpacing) / CGFloat(colCount))

        var frames: [CGRect] = []
        frames.reserveCapacity(count)

        if mode == .justified {
            return justifiedFrames(
                containerWidth: containerWidth, unit: colWidth, spacing: spacing,
                aspectRatios: aspectRatios, pixelSizes: pixelSizes,
                precomputedTrueRatios: precomputedTrueRatios, count: count
            )
        }
        if mode == .mosaic {
            return mosaicFrames(
                containerWidth: containerWidth, columns: colCount, unit: colWidth, spacing: spacing,
                aspectRatios: aspectRatios, pixelSizes: pixelSizes, sizeSeeds: sizeSeeds,
                sizeRoles: sizeRoles, fastCacheKey: fastMosaicCacheKey,
                precomputedTrueRatios: precomputedTrueRatios, count: count
            )
        } else if mode == .uniform {
            for idx in 0..<count {
                let col = idx % colCount
                let row = idx / colCount
                let x = CGFloat(col) * (colWidth + spacing)
                let y = CGFloat(row) * (colWidth + spacing)
                frames.append(CGRect(x: x, y: y, width: colWidth, height: colWidth))
            }
            let rows = Int(ceil(Double(count) / Double(colCount)))
            let totalH = CGFloat(rows) * colWidth + CGFloat(max(0, rows - 1)) * spacing
            return LayoutResult(frames: frames, totalHeight: totalH)
        } else {
            // Shorter of the nearest columns (see below), so pictures side by side stay close in the order
            // and moving one only reflows the pictures after it, like text. Dealing strictly row by row
            // let columns drift apart, until side-by-side pictures were 15+ places apart in the order and
            // a one-spot move sent pictures all over the screen jumping columns.
            // A picture with a remembered column (Custom sort, see LibraryStore.columnHints) stays in it.
            // Which column is shortest is judged at a fixed reference width, not the live one: the gaps
            // stay 14 points while pictures scale with the window, so near-ties flipped as the window was
            // resized and cards jumped columns. Now the columns only change with the column count.
            var colHeights = Array(repeating: CGFloat(0), count: colCount)
            var refHeights = Array(repeating: CGFloat(0), count: colCount)
            let refWidth: CGFloat = 240
            for idx in 0..<count {
                // Nearest columns only: a picture goes into its Uniform column (idx % colCount) or the one
                // beside it, whichever is shorter (its own on a tie). Any column let 46% of pictures jump two
                // or more columns on a Uniform <-> Masonry switch; this caps it at one, and one step is
                // enough to keep the columns nearly even (bottoms 545 vs 360pt apart in a 400-picture test).
                let base = idx % colCount
                var col = base
                if base > 0, refHeights[base - 1] < refHeights[col] - 0.5 { col = base - 1 }
                if base + 1 < colCount, refHeights[base + 1] < refHeights[col] - 0.5 { col = base + 1 }
                if idx < columnHints.count, columnHints[idx] >= 0, columnHints[idx] < colCount { col = columnHints[idx] }
                let rawRatio = idx < aspectRatios.count ? aspectRatios[idx] : 1.0
                let safeRatio = (rawRatio.isFinite && rawRatio > 0) ? min(max(rawRatio, 0.35), 4.0) : 1.0
                let tileH = colWidth / safeRatio
                let x = CGFloat(col) * (colWidth + spacing)
                frames.append(CGRect(x: x, y: colHeights[col], width: colWidth, height: tileH))
                colHeights[col] += tileH + spacing
                refHeights[col] += refWidth / safeRatio + spacing
            }
            let maxH = max(0, (colHeights.max() ?? 0) - spacing)
            return LayoutResult(frames: frames, totalHeight: maxH)
        }
    }

    private func computeFrames(containerWidth: CGFloat, count: Int) -> LayoutResult {
        Self.computeFrames(
            containerWidth: containerWidth,
            columns: columns,
            spacing: spacing,
            mode: mode,
            aspectRatios: aspectRatios,
            pixelSizes: pixelSizes,
            sizeSeeds: sizeSeeds,
            sizeRoles: sizeRoles,
            columnHints: columnHints,
            fastMosaicCacheKey: fastMosaicCacheKey,
            precomputedTrueRatios: precomputedTrueRatios.isEmpty ? nil : precomputedTrueRatios,
            count: count
        )
    }


    /// Positions for the last width, so sizing and placing in one layout pass share the work.
    /// (SwiftUI rebuilds the cache whenever the layout's inputs change.)
    struct Cache {
        var width: CGFloat = -1
        var result = LayoutResult(frames: [], totalHeight: 0)
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    private func frames(for width: CGFloat, subviews: Subviews, cache: inout Cache) -> LayoutResult {
        let count = builtIndices == nil ? subviews.count : aspectRatios.count
        if let precomputedResult, abs(width - precomputedWidth) < 0.5,
           precomputedResult.frames.count == count {
            return precomputedResult
        }
        if abs(cache.width - width) < 0.25, cache.result.frames.count == count {
            return cache.result
        }
        if let liveResizeBox, listVersion >= 0,
           let shared = liveResizeBox.lookup(
               listVersion: listVersion, mode: mode, columns: columns,
               columnMemoryVersion: columnMemoryVersion, mosaicRolesVersion: mosaicRolesVersion,
               width: width, count: count
           ) {
            cache = Cache(width: width, result: shared)
            return shared
        }
        let result = computeFrames(containerWidth: width, count: count)
        if let liveResizeBox, listVersion >= 0 {
            liveResizeBox.store(
                listVersion: listVersion, mode: mode, columns: columns,
                columnMemoryVersion: columnMemoryVersion, mosaicRolesVersion: mosaicRolesVersion,
                width: width, result: result
            )
        }
        cache = Cache(width: width, result: result)
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let rawWidth = proposal.width ?? 1000
        let width = rawWidth.isFinite ? max(0, rawWidth) : 1000
        let count = builtIndices == nil ? subviews.count : aspectRatios.count
        if mode == .uniform {
            return CGSize(width: width, height: Self.uniformTotalHeight(count: count, containerWidth: width, columns: columns, spacing: spacing))
        }
        if mode == .masonry, let plan = masonryPlan, plan.columns == max(1, columns), plan.slots.count == count {
            return CGSize(width: width, height: plan.totalHeight(for: width))
        }
        return CGSize(width: width, height: frames(for: width, subviews: subviews, cache: &cache).totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard bounds.width.isFinite, bounds.width > 0 else { return }
        let count = builtIndices == nil ? subviews.count : aspectRatios.count
        if mode == .uniform, bounds.width.isFinite {
            for (k, subview) in subviews.enumerated() {
                let idx = builtIndices.map { k < $0.count ? $0[k] : -1 } ?? k
                guard idx >= 0, idx < count else { continue }
                let f = Self.uniformFrame(at: idx, containerWidth: bounds.width, columns: columns, spacing: spacing)
                subview.place(
                    at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: f.width, height: f.height)
                )
            }
            return
        }
        if mode == .masonry, bounds.width.isFinite, let plan = masonryPlan, plan.columns == max(1, columns), plan.slots.count == count {
            for (k, subview) in subviews.enumerated() {
                let idx = builtIndices.map { k < $0.count ? $0[k] : -1 } ?? k
                guard idx >= 0, idx < count else { continue }
                let f = plan.frame(at: idx, containerWidth: bounds.width)
                subview.place(
                    at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: f.width, height: f.height)
                )
            }
            return
        }
        let result = frames(for: bounds.width, subviews: subviews, cache: &cache)
        for (k, subview) in subviews.enumerated() {
            let idx = builtIndices.map { k < $0.count ? $0[k] : -1 } ?? k
            guard idx >= 0, idx < result.frames.count else { continue }
            let f = result.frames[idx]
            subview.place(
                at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: f.width, height: f.height)
            )
        }
    }
}

/// Where a newly built card sits relative to the viewport when created, so visible cards get immediate
/// local decoding, ahead cards prefetch at low priority, and cards behind the scroll direction never cut in line.
enum TileLoadZone: Sendable {
    case visible
    case ahead
    case behind
}

/// Featherweight pure-SwiftUI grid card: zero per-card AppKit NSViews, zero per-card tracking areas,
/// zero per-card context menus, and zero per-card scroll-visibility observers. All pointer, hover,
/// drag, and context-menu handling is consolidated into the single `GridInteractionOverlay` above the grid.
struct AssetTileView: View, Equatable {
    let item: AssetItem
    let library: LibraryStore
    /// Mosaic: this card's size (0 small, 1 medium, 2 big), shown with − and + in its name bar on hover.
    var mosaicRole: Int? = nil
    /// Grid preview size this card needs to look sharp (see ThumbnailCache.gridTier).
    let previewTier: Int
    /// Passed in by `GridContent` so selecting/hovering only re-renders the 2 affected tiles.
    let isSelected: Bool
    let isHovered: Bool
    let hoveredStep: Int?
    /// Driven by `GridContent`'s coarse window (never per-frame `.onScrollVisibilityChange`).
    let isInViewport: Bool
    /// Only used when a brand-new card is initialized (excluded from `==` so scrolling never rebuilds existing cards).
    let initialZone: TileLoadZone

    @ViewState private var thumbnail: NSImage?
    /// Current decoded tier held in `thumbnail` (0 = none, 80 = micro, 560 = small, 1600 = large).
    @ViewState private var loadedTier: Int = 0

    nonisolated static func == (lhs: AssetTileView, rhs: AssetTileView) -> Bool {
        lhs.item == rhs.item
            && lhs.mosaicRole == rhs.mosaicRole
            && lhs.previewTier == rhs.previewTier
            && lhs.isSelected == rhs.isSelected
            && lhs.isHovered == rhs.isHovered
            && lhs.hoveredStep == rhs.hoveredStep
            && lhs.isInViewport == rhs.isInViewport
    }

    init(item: AssetItem, library: LibraryStore, mosaicRole: Int? = nil,
         previewTier: Int, isSelected: Bool, isHovered: Bool, hoveredStep: Int?,
         isInViewport: Bool, initialZone: TileLoadZone = .visible) {
        self.item = item
        self.library = library
        self.mosaicRole = mosaicRole
        self.previewTier = previewTier
        self.isSelected = isSelected
        self.isHovered = isHovered
        self.hoveredStep = hoveredStep
        self.isInViewport = isInViewport
        self.initialZone = initialZone
        // Pure 0ms RAM lookup on frame 1 (1,600 -> 560 -> 80 micro), never decoding on the main thread.
        if let best = ThumbnailCache.shared.cachedBestGridThumbnail(for: item, upTo: previewTier) {
            _thumbnail = SwiftUI.State(initialValue: best.image)
            _loadedTier = SwiftUI.State(initialValue: best.tier)
        } else {
            _thumbnail = SwiftUI.State(initialValue: nil)
            _loadedTier = SwiftUI.State(initialValue: 0)
        }
    }

    /// Hidden while a copy of it fades on screen during a rearrange (see GhostCards).
    private var isGlideHidden: Bool { library.drag.glideHidden.contains(item.id) }

    private var showsSizeButtons: Bool {
        mosaicRole != nil && isHovered
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // Fills the tile without a GeometryReader, so moving/resizing doesn't re-measure every frame.
            Color.clear
                .overlay {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        StudioTheme.bgSurface
                            .overlay {
                                Image(systemName: item.mediaType == .video ? "film" : "photo")
                                    .font(.system(size: 18, weight: .light))
                                    .foregroundStyle(StudioTheme.textMuted.opacity(0.5))
                            }
                    }
                }
                .clipped()

            // Subtle Format / Duration Badge (top-right)
            if let badge = item.badgeText {
                Text(badge)
                    .font(StudioTheme.mono(10, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.black.opacity(0.72))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                            )
                    )
                    .padding(8)
            }

            // Quiet Hover / Selection Bottom Scrim
            if isHovered || isSelected {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Text(library.displayName(for: item))
                            .font(StudioTheme.ui(11, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.trailing, showsSizeButtons ? SizeStepMetrics.totalWidth : 0)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.74))
                }
            }
        }
        // Move and resize the whole tile as one piece during reflows and column changes.
        .geometryGroup()
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(
                    isSelected ? StudioTheme.accentFocus : Color.white.opacity(isHovered ? 0.16 : 0.06),
                    lineWidth: isSelected ? 2 : 1
                )
        )
        .overlay(alignment: .bottomTrailing) {
            if showsSizeButtons, let role = mosaicRole {
                HStack(spacing: SizeStepMetrics.spacing) {
                    SizeStepButton(symbol: "minus", enabled: role > 0, hovered: hoveredStep == -1)
                    SizeStepButton(symbol: "plus", enabled: role < 2, hovered: hoveredStep == 1)
                }
                .padding(.trailing, SizeStepMetrics.trailing)
                .padding(.bottom, SizeStepMetrics.bottom)
            }
        }
        .opacity(library.drag.hiddenID == item.id || isGlideHidden ? 0 : 1)
        .animation(nil, value: isGlideHidden)
        .allowsHitTesting(false)
        // Stable base-preview load (upgrades micro/empty -> 560px): keyed by file identity + mod stamp so
        // crossing onto screen never cancels it, while in-place file edits still reload fresh pixels.
        .task(id: "\(item.id)|\(item.fileSize)|\(Int(item.dateModified.timeIntervalSinceReferenceDate))") {
            let base = ThumbnailCache.smallTier
            if loadedTier >= base { return }
            if initialZone == .behind && !isInViewport { return }
            if let best = ThumbnailCache.shared.cachedBestGridThumbnail(for: item, upTo: previewTier),
               best.tier > loadedTier {
                thumbnail = best.image
                loadedTier = best.tier
                if loadedTier >= base { return }
            }
            if let img = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: CGFloat(base), generate: false,
                highPriority: isInViewport || initialZone == .visible
            )?.nsImage, !Task.isCancelled, loadedTier < base {
                thumbnail = img
                loadedTier = base
            }
        }
        .task(id: "\(item.id)|\(item.fileSize)|\(Int(item.dateModified.timeIntervalSinceReferenceDate))|\(isInViewport ? previewTier : 0)") {
            let base = ThumbnailCache.smallTier
            guard isInViewport else {
                if loadedTier > base,
                   let quick = ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: base),
                   quick !== thumbnail {
                    thumbnail = quick
                    loadedTier = base
                }
                return
            }
            let tier = previewTier
            if let best = ThumbnailCache.shared.cachedBestGridThumbnail(for: item, upTo: tier),
               best.tier > loadedTier {
                thumbnail = best.image
                loadedTier = best.tier
            }
            if loadedTier < base,
               let img = await ThumbnailCache.shared.thumbnail(
                   for: item, maxPixelSize: CGFloat(base), highPriority: true
               )?.nsImage,
               !Task.isCancelled, loadedTier < base {
                thumbnail = img
                loadedTier = base
            }
            guard !Task.isCancelled, tier > base, loadedTier < tier else { return }
            if ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: tier) == nil {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            if let img = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: CGFloat(tier), highPriority: true
            )?.nsImage, !Task.isCancelled {
                thumbnail = img
                loadedTier = tier
            }
        }
    }
}

/// Single overlay over AssetGalleryLayout drawing the empty slot the carried tile was picked up from.
/// No target highlight: the landing spot is computed silently and only used for the drop glide.
private struct GridDragOverlay: View {
    let controller: GridDragController

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let src = controller.sourceFrame {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .strokeBorder(StudioTheme.borderStrong, lineWidth: 1)
                    .frame(width: src.width, height: src.height)
                    .offset(x: src.minX, y: src.minY)
            }

        }
        .allowsHitTesting(false)
    }
}

/// Native AppKit drag source & click handler:
/// - Single click: instant 0ms selection
/// - Double click: opens Lightbox
/// - Control-click: passes through to context menu
/// - Drag inside window: 1:1 full-size tile snapshot at exact tile bounds
/// - Drag outside window (Finder, Desktop, Figma, Slack, etc.): swaps to compact thumbnail preview with `.copy` ONLY
/// Where the Mosaic − and + buttons sit in a card's name bar (bottom-right). Shared by the drawing and
/// the card's click handling, so a click lands on exactly the button you see.
enum SizeStepMetrics {
    static let size: CGFloat = 20
    static let spacing: CGFloat = 3
    static let trailing: CGFloat = 5
    static let bottom: CGFloat = 4
    static var totalWidth: CGFloat { size * 2 + spacing + trailing }

    /// -1 for −, 1 for +, nil elsewhere. `point` is measured from the card's top-left. The hit area is a
    /// little larger than the drawn circle.
    static func step(at point: CGPoint, cardSize: CGSize) -> Int? {
        let slop: CGFloat = 2
        let top = cardSize.height - bottom - size - slop
        guard point.y >= top, point.y <= cardSize.height else { return nil }
        let plusLeft = cardSize.width - trailing - size
        let minusLeft = plusLeft - spacing - size
        if point.x >= plusLeft - slop, point.x <= cardSize.width { return 1 }
        if point.x >= minusLeft - slop, point.x < plusLeft - slop { return -1 }
        return nil
    }
}

/// One of the Mosaic − and + buttons: a small circle in the name bar.
struct SizeStepButton: View {
    let symbol: String
    let enabled: Bool
    let hovered: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(enabled ? StudioTheme.textPrimary : StudioTheme.textMuted.opacity(0.45))
            .frame(width: SizeStepMetrics.size, height: SizeStepMetrics.size)
            .background(Circle().fill(Color.white.opacity(enabled && hovered ? 0.26 : 0.12)))
            .animation(.easeOut(duration: 0.1), value: hovered)
    }
}

/// Menu item with a direct `@MainActor` closure action (built on demand only when right-clicking a card).
@MainActor
private final class GridActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, action handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() {
        handler()
    }
}

/// Single AppKit interaction view covering the whole grid (replaces 150–250 per-card NSViews,
/// tracking areas, and context menus with ONE NSView hit-testing against the cached layout frames).
private struct GridInteractionOverlay: NSViewRepresentable {
    let library: LibraryStore

    func makeNSView(context: Context) -> GridInteractionNSView {
        let view = GridInteractionNSView()
        view.library = library
        TileFrames.registerGrid(view)
        return view
    }

    func updateNSView(_ nsView: GridInteractionNSView, context: Context) {
        nsView.library = library
        TileFrames.registerGrid(nsView)
    }

    final class GridInteractionNSView: NSView, NSDraggingSource, GridCardFrameProviding {
        var library: LibraryStore?

        private var trackingArea: NSTrackingArea?
        private var pressedCard: (item: AssetItem, frame: CGRect)?
        private var mouseDownPoint: NSPoint?
        private var startScreenPoint: NSPoint = .zero
        private var didStartDrag = false
        private var showingExternalPreview = false
        private var compactSnapshot: NSImage?
        private var compactSize: NSSize = NSSize(width: 112, height: 112)
        private var liveWidthCache: (width: CGFloat, listVersion: Int, mode: GridViewMode, cols: Int, colMemVer: Int, rolesVer: Int, frames: [CGRect])?

        /// Inside the window the system drag image is invisible: the app draws the lifted tile itself.
        private static let clearImage = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingArea == nil else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        /// Returns current card frames in this view's flipped coordinate space (O(1) reuse when settled).
        private func currentFrames() -> [CGRect] {
            guard let library else { return [] }
            let items = library.filteredAssets
            guard !items.isEmpty else { return [] }
            let w = bounds.width > 10 ? bounds.width : library.gridLayoutWidth
            let mode = library.viewMode
            let cols = library.renderedGridColumns
            let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
            let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
            if let cached = library.drag.cachedLayout,
               cached.key.listVersion == library.listVersion,
               cached.key.mode == mode,
               cached.key.columns == cols,
               cached.key.columnMemoryVersion == colMemVer,
               cached.key.mosaicRolesVersion == rolesVer,
               abs(cached.key.width - w) < 0.5,
               cached.result.frames.count == items.count {
                return cached.result.frames
            }
            if let live = liveWidthCache,
               abs(live.width - w) < 0.5,
               live.listVersion == library.listVersion,
               live.mode == mode,
               live.cols == cols,
               live.colMemVer == colMemVer,
               live.rolesVer == rolesVer,
               live.frames.count == items.count {
                return live.frames
            }
            if let shared = library.drag.liveResizeBox.lookup(
                listVersion: library.listVersion, mode: mode, columns: cols,
                columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                width: w, count: items.count
            ) {
                liveWidthCache = (w, library.listVersion, mode, cols, colMemVer, rolesVer, shared.frames)
                return shared.frames
            }
            let inputs = library.drag.layoutInputs(for: items, listVersion: library.listVersion)
            let mosaicKey: Int? = mode == .mosaic
                ? GridDragController.mosaicCacheKey(
                    listVersion: library.listVersion, columns: cols, mosaicRolesVersion: library.mosaicRolesVersion
                )
                : nil
            let frames = AssetGalleryLayout.computeFrames(
                containerWidth: w,
                columns: cols,
                spacing: 14,
                mode: mode,
                aspectRatios: inputs.ratios,
                pixelSizes: mode.wholePictures ? inputs.ensuredPixelSizes(for: items) : [],
                sizeSeeds: mode == .mosaic ? inputs.ensuredSeeds(for: items) : [],
                sizeRoles: mode == .mosaic ? library.mosaicRoleOverrides(for: items) : [],
                columnHints: mode == .masonry ? library.columnHints(for: items, columns: cols) : [],
                fastMosaicCacheKey: mosaicKey,
                precomputedTrueRatios: mode.wholePictures ? inputs.ensuredTrueRatios(for: items) : nil,
                count: items.count
            ).frames
            liveWidthCache = (w, library.listVersion, mode, cols, colMemVer, rolesVer, frames)
            return frames
        }

        var gridViewportInWindow: CGRect? {
            guard let vp = library?.drag.gridViewport, vp.width > 50, vp.height > 50 else { return nil }
            return vp
        }

        func cardFrameInGrid(for id: String) -> CGRect? {
            guard let library else { return nil }
            let items = library.filteredAssets
            let idx: Int?
            if let cached = library.drag.cachedLayout, cached.key.listVersion == library.listVersion {
                idx = cached.indexByID[id]
            } else {
                idx = items.firstIndex(where: { $0.id == id })
            }
            guard let idx else { return nil }
            let frames = currentFrames()
            return idx < frames.count ? frames[idx] : nil
        }

        private func hitTestCard(at pt: CGPoint) -> (index: Int, item: AssetItem, frame: CGRect, mosaicRole: Int?)? {
            guard let library else { return nil }
            let items = library.filteredAssets
            let frames = currentFrames()
            let count = min(items.count, frames.count)
            for i in 0..<count {
                let f = frames[i]
                if pt.y >= f.minY && pt.y <= f.maxY && pt.x >= f.minX && pt.x <= f.maxX {
                    let role: Int?
                    if library.viewMode == .mosaic,
                       let cached = library.drag.cachedLayout,
                       cached.key.listVersion == library.listVersion,
                       cached.key.mode == .mosaic,
                       cached.key.mosaicRolesVersion == library.mosaicRolesVersion,
                       i < cached.tileRoles.count {
                        role = cached.tileRoles[i]
                    } else {
                        role = nil
                    }
                    return (i, items[i], f, role)
                }
            }
            return nil
        }

        override func mouseMoved(with event: NSEvent) {
            guard let library else { return }
            if let frozen = library.hoverFrozenAt {
                if NSEvent.mouseLocation == frozen {
                    if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
                    if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
                    return
                }
                library.hoverFrozenAt = nil
            }
            guard library.drag.draggingID == nil else { return }
            let pt = convert(event.locationInWindow, from: nil)
            if let hit = hitTestCard(at: pt) {
                if library.drag.hoveredID != hit.item.id {
                    library.drag.hoveredID = hit.item.id
                }
                let step: Int? = hit.mosaicRole != nil
                    ? SizeStepMetrics.step(
                        at: CGPoint(x: pt.x - hit.frame.minX, y: pt.y - hit.frame.minY),
                        cardSize: hit.frame.size
                    )
                    : nil
                if library.drag.hoveredStep != step {
                    library.drag.hoveredStep = step
                }
            } else {
                if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
                if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
            }
        }

        override func mouseExited(with event: NSEvent) {
            guard let library else { return }
            if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
            if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
        }

        override func mouseDown(with event: NSEvent) {
            guard let library else { return }
            if event.modifierFlags.contains(.control) {
                super.mouseDown(with: event)
                return
            }
            let pt = convert(event.locationInWindow, from: nil)
            guard let hit = hitTestCard(at: pt) else {
                pressedCard = nil
                mouseDownPoint = nil
                super.mouseDown(with: event)
                return
            }

            if let role = hit.mosaicRole, library.drag.draggingID == nil {
                let localInCard = CGPoint(x: pt.x - hit.frame.minX, y: pt.y - hit.frame.minY)
                if let step = SizeStepMetrics.step(at: localInCard, cardSize: hit.frame.size) {
                    let next = role + step
                    if (0...2).contains(next) {
                        library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                        let change = { library.setMosaicRole(hit.item, to: next) }
                        if let follow = library.drag.followPicture {
                            follow(hit.item.id, change)
                        } else {
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { change() }
                        }
                    }
                    pressedCard = nil
                    mouseDownPoint = nil
                    return
                }
            }

            pressedCard = (hit.item, hit.frame)
            mouseDownPoint = event.locationInWindow
            didStartDrag = false

            library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                library.selectedAssetID = hit.item.id
            }
            if event.clickCount >= 2 {
                let cardImage = ThumbnailCache.shared.syncPreviewImage(for: hit.item)
                    ?? ThumbnailCache.shared.cachedMicroThumbnail(for: hit.item)
                library.openLightboxZooming(hit.item, cardImage: cardImage)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let library, let startPt = mouseDownPoint,
                  let pressed = pressedCard, let window else { return }
            let dx = event.locationInWindow.x - startPt.x
            let dy = event.locationInWindow.y - startPt.y
            guard hypot(dx, dy) >= 5 else { return }

            didStartDrag = true
            showingExternalPreview = false
            startScreenPoint = window.convertPoint(toScreen: startPt)

            let item = pressed.item
            let frame = pressed.frame
            let rawThumb = ThumbnailCache.shared.syncPreviewImage(for: item)
                ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)
            compactSize = GridDragController.compactPreviewSize(tileWidth: frame.width, aspectRatio: item.aspectRatio)
            compactSnapshot = Self.renderTileSnapshot(
                image: rawThumb,
                size: compactSize,
                cornerRadius: 6
            )

            let localStart = convert(startPt, from: nil)
            let grab = CGPoint(x: localStart.x - frame.minX, y: localStart.y - frame.minY)
            library.drag.beginDrag(itemID: item.id, library: library, image: rawThumb, grab: grab)
            library.drag.dragDelta = CGSize(width: dx, height: -dy)
            if library.drag.isOutsideWindow { library.drag.isOutsideWindow = false }

            let pbItem = NSPasteboardItem()
            pbItem.setString(item.url.absoluteString, forType: .fileURL)
            pbItem.setString(item.id, forType: .assetManagerID)

            let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
            let local = convert(event.locationInWindow, from: nil)
            draggingItem.setDraggingFrame(NSRect(x: local.x, y: local.y, width: 1, height: 1), contents: Self.clearImage)

            let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
            session.draggingFormation = .none
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        override func mouseUp(with event: NSEvent) {
            if pressedCard != nil, let library {
                library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            }
            pressedCard = nil
            mouseDownPoint = nil
            didStartDrag = false
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let library else { return nil }
            let pt = convert(event.locationInWindow, from: nil)
            guard let hit = hitTestCard(at: pt) else { return nil }
            let item = hit.item

            let menu = NSMenu()
            menu.addItem(GridActionMenuItem(title: "Open Lightbox") {
                let cardImage = ThumbnailCache.shared.syncPreviewImage(for: item)
                    ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)
                library.openLightboxZooming(item, cardImage: cardImage)
            })
            if library.viewMode == .mosaic, library.hasChosenMosaicRole(item) {
                menu.addItem(GridActionMenuItem(title: "Automatic Size") {
                    let change = { library.resetMosaicRole(item) }
                    if let follow = library.drag.followPicture { follow(item.id, change) } else { change() }
                })
            }
            menu.addItem(GridActionMenuItem(title: "Rename...") {
                library.renamingAsset = item
            })
            menu.addItem(GridActionMenuItem(title: library.isFavorite(item) ? "Remove Favorite" : "Add to Favorites") {
                library.toggleFavorite(item)
            })

            let folderMenu = NSMenu()
            let folders = library.flattenedLibraryFolders()
            if !folders.isEmpty {
                for entry in folders {
                    let inFolder = library.folderContainsAssetDirectly(entry.folder.id, assetPath: item.id)
                    let prefix = entry.depth > 0 ? String(repeating: "  ", count: entry.depth) + "↳ " : ""
                    let subItem = GridActionMenuItem(title: prefix + entry.folder.name) {
                        library.toggleAsset(item.id, inLibraryFolder: entry.folder.id)
                    }
                    subItem.state = inFolder ? .on : .off
                    folderMenu.addItem(subItem)
                }
                folderMenu.addItem(.separator())
            }
            folderMenu.addItem(GridActionMenuItem(title: "New Folder with Asset…") {
                library.libraryFolderEditor = LibraryFolderEditorRequest(
                    mode: .create(parentID: nil, initialAssetPath: item.id)
                )
            })
            let addToFolderItem = NSMenuItem(title: "Add to Folder", action: nil, keyEquivalent: "")
            addToFolderItem.submenu = folderMenu
            menu.addItem(addToFolderItem)

            if case .libraryFolder(let activeFolderID) = library.selection,
               let activeFolder = library.libraryFolder(withID: activeFolderID),
               library.folderContainsAsset(activeFolderID, assetPath: item.id) {
                menu.addItem(GridActionMenuItem(title: "Remove from \(activeFolder.name)") {
                    library.removeAsset(item.id, fromLibraryFolder: activeFolderID)
                })
            }

            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: "Reveal in Finder") {
                library.revealInFinder(item)
            })
            menu.addItem(GridActionMenuItem(title: "Copy File Path") {
                library.copyPath(item)
            })
            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: "Move to Trash") {
                library.trashItem(item)
            })
            return menu
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let isOutsideWindow = !(window?.frame.contains(screenPoint) ?? false)
            if let library {
                library.drag.dragDelta = CGSize(
                    width: screenPoint.x - startScreenPoint.x,
                    height: -(screenPoint.y - startScreenPoint.y)
                )
                if library.drag.isOutsideWindow != isOutsideWindow {
                    library.drag.isOutsideWindow = isOutsideWindow
                }
            }

            guard isOutsideWindow != showingExternalPreview else { return }
            showingExternalPreview = isOutsideWindow

            session.enumerateDraggingItems(
                options: [],
                for: nil,
                classes: [NSPasteboardItem.self],
                searchOptions: [:]
            ) { draggingItem, _, _ in
                if isOutsideWindow, let compact = self.compactSnapshot {
                    let w = self.compactSize.width
                    let h = self.compactSize.height
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x - w * 0.5, y: screenPoint.y - h * 0.5, width: w, height: h),
                        contents: compact
                    )
                } else {
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1),
                        contents: Self.clearImage
                    )
                }
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            switch context {
            case .withinApplication:
                return [.move, .copy]
            case .outsideApplication:
                return .copy
            @unknown default:
                return .copy
            }
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            showingExternalPreview = false
            compactSnapshot = nil
            pressedCard = nil
            mouseDownPoint = nil
            didStartDrag = false
            library?.drag.dragSessionEnded(operation: operation)
        }

        /// Renders a crisp aspect-fill rounded tile snapshot at exact 1:1 size for the drag session.
        private static func renderTileSnapshot(image: NSImage?, size: NSSize, cornerRadius: CGFloat) -> NSImage {
            let safeW = max(24, size.width)
            let safeH = max(24, size.height)
            let targetSize = NSSize(width: safeW, height: safeH)
            let rendered = NSImage(size: targetSize)
            rendered.lockFocus()
            defer { rendered.unlockFocus() }

            let rect = NSRect(origin: .zero, size: targetSize)
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            path.addClip()

            NSColor(red: 0.094, green: 0.094, blue: 0.11, alpha: 1.0).setFill()
            rect.fill()

            if let image, image.size.width > 0, image.size.height > 0 {
                let scale = max(safeW / image.size.width, safeH / image.size.height)
                let drawW = image.size.width * scale
                let drawH = image.size.height * scale
                let drawRect = NSRect(
                    x: (safeW - drawW) / 2,
                    y: (safeH - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
                image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            NSColor(white: 1.0, alpha: 0.35).setStroke()
            path.lineWidth = 2
            path.stroke()
            return rendered
        }
    }
}

@MainActor
private struct GridReorderDropDelegate: DropDelegate {
    let controller: GridDragController
    let library: LibraryStore

    func dropEntered(info: DropInfo) {
        controller.updateDrop(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard controller.draggingID != nil else {
            return DropProposal(operation: .forbidden)
        }
        controller.updateDrop(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        controller.clearTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        // No target (dropped back on its own slot): the drag session ends as failed and the tile flies home.
        guard let drop = controller.commitDrop() else { return false }
        withAnimation(GridDragController.reorderMotion) {
            library.applyOrder(drop.newOrder, columns: drop.columns, columnCount: drop.columnCount)
        }
        return true
    }
}


/// Window-level layer that draws the carried tile, Atelier style: full size, lifted with a 1.5° tilt,
/// 4% scale and a soft shadow, glued to the pointer. On drop it glides into its slot and straightens out.
/// Only this view reads the per-mouse-move state, so the grid never re-renders while dragging.
struct LiftedTileLayer: View {
    let controller: GridDragController

    var body: some View {
        GeometryReader { geo in
            if controller.draggingID != nil, controller.liftSize != .zero {
                let layerOrigin = geo.frame(in: .global).origin
                LiftedTile(controller: controller, layerOrigin: layerOrigin, layerSize: geo.size)
                    .id(controller.draggingID)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

private struct LiftedTile: View {
    let controller: GridDragController
    let layerOrigin: CGPoint
    let layerSize: CGSize
    @ViewState private var raised = false

    /// How far the picture has turned into the small Mac file (0 = full picture, 1 = exactly the file
    /// preview macOS shows outside). It follows the pointer's distance to the window's left, right and top
    /// edges (not the bottom, where the grid scrolls), so the swap at the edge is invisible.
    /// Each edge's shrink zone is up to 64pt (44pt at the top), but never reaches where the pointer was at
    /// pickup, so a card near the edge doesn't shrink the moment it's picked up.
    private func fileProgress(pointer: CGPoint, start: CGPoint) -> CGFloat {
        func zone(_ max: CGFloat, _ startDistance: CGFloat) -> CGFloat {
            Swift.max(12, Swift.min(max, startDistance - 6))
        }
        let left = 1 - pointer.x / zone(64, start.x)
        let right = 1 - (layerSize.width - pointer.x) / zone(64, layerSize.width - start.x)
        let top = 1 - pointer.y / zone(44, start.y)
        let t = min(1, max(0, max(left, right, top)))
        return t * t * (3 - 2 * t) // smooth start and finish
    }

    var body: some View {
        let settling = controller.settleTarget != nil
        // Pointer position inside this layer.
        let pointer = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x + controller.dragDelta.width - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y + controller.dragDelta.height - layerOrigin.y
        )
        let start = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y - layerOrigin.y
        )
        let p = settling ? 0 : fileProgress(pointer: pointer, start: start)
        let lift = controller.liftSize, file = controller.compactSize
        let size = controller.settleTarget?.size ?? CGSize(
            width: lift.width + (file.width - lift.width) * p,
            height: lift.height + (file.height - lift.height) * p
        )
        // The grabbed spot stays under the pointer, drifting to the centre as it becomes the file preview.
        let anchor = UnitPoint(
            x: controller.liftGrabAnchor.x + (0.5 - controller.liftGrabAnchor.x) * p,
            y: controller.liftGrabAnchor.y + (0.5 - controller.liftGrabAnchor.y) * p
        )
        let globalOrigin = controller.settleTarget?.origin ?? CGPoint(
            x: layerOrigin.x + pointer.x - anchor.x * size.width,
            y: layerOrigin.y + pointer.y - anchor.y * size.height
        )
        let lifted = raised && !settling

        Group {
            if let image = controller.liftImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                StudioTheme.bgSurface
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            // Blends into the file preview's border (white 35%, 2pt) as it becomes the file.
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(Color.white.opacity(0.10 + 0.25 * p), lineWidth: 1 + p)
        )
        .shadow(color: .black.opacity(lifted ? 0.45 * (1 - p) : 0.0), radius: lifted ? 22 : 4, y: lifted ? 14 : 2)
        .rotationEffect(.degrees(lifted ? 1.5 * (1 - p) : 0))
        .scaleEffect(lifted ? 1 + 0.04 * (1 - p) : 1, anchor: anchor)
        // Outside the window macOS shows the file preview; by then this copy is the same size and spot.
        .opacity(controller.isOutsideWindow ? 0 : 1)
        .offset(x: globalOrigin.x - layerOrigin.x, y: globalOrigin.y - layerOrigin.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .mask(alignment: .topLeading) {
            if let clip = controller.settleClip {
                Rectangle()
                    .frame(width: clip.width, height: clip.height)
                    .offset(x: clip.minX - layerOrigin.x, y: clip.minY - layerOrigin.y)
            } else {
                Rectangle()
            }
        }
        .onAppear {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) { raised = true }
        }
    }
}


/// Bridges a display link (which needs an Objective-C target) to the drag controller.
@MainActor
private final class EdgeScrollLinkTarget: NSObject {
    private let onTick: (CFTimeInterval) -> Void
    private var lastTimestamp: CFTimeInterval?

    init(onTick: @escaping (CFTimeInterval) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        let dt = lastTimestamp.map { link.timestamp - $0 } ?? link.duration
        lastTimestamp = link.timestamp
        onTick(dt)
    }
}


/// How a tile arrives when a folder opens or the sort changes: it fades in while rising 12pt,
/// row by row from the top (50ms apart, capped so lower rows don't wait). Soft ease-out, 500ms.
/// With Reduce Motion it only fades.
/// The tile itself is kept (its image stays loaded); only its look is reset and replayed.
private struct TileEntrance: ViewModifier {
    let row: Int
    let token: Int
    /// When this fade-in started. A card built well after that (scrolled into view) just appears.
    let revealDate: Date
    @ViewState private var revealedToken: Int?

    init(row: Int, token: Int, revealDate: Date) {
        self.row = row
        self.token = token
        self.revealDate = revealDate
        // Cards scrolled into view well after a folder/sort transition start already revealed on frame 1,
        // avoiding an invisible first frame and a redundant state update in `.onAppear`.
        _revealedToken = SwiftUI.State(initialValue: Date().timeIntervalSince(revealDate) > 0.6 ? token : nil)
    }

    func body(content: Content) -> some View {
        let shown = revealedToken == token
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduce ? 0 : 5)
            .onAppear { reveal() }
            .onChange(of: token) { _, _ in reveal() }
    }

    private func reveal() {
        guard revealedToken != token else { return }
        if Date().timeIntervalSince(revealDate) > 0.6 {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { revealedToken = token }
            return
        }
        // A gentle ease in and out (no sudden start), a little over half a second, rows only 25ms apart so
        // the grid fades in as one piece rather than in waves; the rise is small (see body).
        withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.55).delay(Double(min(row, 6)) * 0.025)) {
            revealedToken = token
        }
    }
}
