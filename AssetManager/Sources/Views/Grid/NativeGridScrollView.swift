import AppKit
import Foundation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// `NSScrollView` subclass keeping macOS Responsive Scrolling enabled (`true`, the AppKit default).
/// Opting out (`false`) or placing any `NSHostingView` inside `documentView` disables AppKit's
/// vsync-synchronized trackpad gesture pipeline and causes active finger-swipe frame drops while
/// momentum coasting stays smooth. Pure `wantsLayer = true` `CALayer` document views allocate zero
/// offscreen backing stores under responsive scrolling.
@MainActor
final class NativeGridNSScrollView: NSScrollView {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
}

/// `NSClipView` subclass whose `setBoundsOrigin(_:)` fires synchronously on every scroll wheel tick
/// and scrollbar thumb drag (zero SwiftUI state round-trip, zero 1-frame drag/hover desync).
@MainActor
final class NativeGridClipView: NSClipView {
    var onBoundsOriginChanged: ((CGPoint) -> Void)?

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        let prev = bounds.origin
        super.setBoundsOrigin(newOrigin)
        let cur = bounds.origin
        if abs(cur.y - prev.y) > 0.01 || abs(cur.x - prev.x) > 0.01 {
            onBoundsOriginChanged?(cur)
        }
    }
}

/// Transparent SwiftUI hosting view that never intercepts mouse clicks or scrolls (lets `GridInteractionNSView`
/// handle all hit-testing, marquee, drag, and right-click menus directly).
@MainActor
final class NativeGridPassthroughHost<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Wrapper forcing top-leading alignment inside `NSHostingView` (which otherwise centers its root view).
private struct NativeTopLeadingHost<Content: View>: View {
    let content: Content
    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Flipped document `NSView` owning the recycled GPU `NativeGridTileLayer` pool, native CALayer drag-slot
/// outlines, `GridInteractionNSView`, and unified same-window + cross-window `NSDraggingDestination`.
/// Intentionally hosts ZERO `NSHostingView` subviews so AppKit keeps Responsive Scrolling active.
@MainActor
final class NativeGridDocumentView: NSView {
    static let padX: CGFloat = 24
    static let padY: CGFloat = 20

    // AppKit queries `isFlipped` off-main during multi-item NSDraggingSession coordinate conversion.
    nonisolated override var isFlipped: Bool { true }
    nonisolated override var mouseDownCanMoveWindow: Bool { false }

    weak var controller: NativeGridContainerNSView?
    let tilesContainerLayer = CALayer()
    let dragSlotOutlinesLayer = CALayer()
    let interactionView = GridInteractionOverlay.GridInteractionNSView()
    private var lastSlotOutlineFrames: [CGRect] = []

    private static let dragPasteboardType = NSPasteboard.PasteboardType(UTType.assetManagerID.identifier)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = NativeGridTileLayer.noActions
        layer?.backgroundColor = NSColor(
            srgbRed: 0x0E / 255.0, green: 0x0E / 255.0, blue: 0x10 / 255.0, alpha: 1.0
        ).cgColor

        tilesContainerLayer.actions = NativeGridTileLayer.noActions
        tilesContainerLayer.masksToBounds = false
        layer?.addSublayer(tilesContainerLayer)

        dragSlotOutlinesLayer.actions = NativeGridTileLayer.noActions
        dragSlotOutlinesLayer.masksToBounds = false
        dragSlotOutlinesLayer.zPosition = -1
        tilesContainerLayer.addSublayer(dragSlotOutlinesLayer)

        interactionView.contentInset = CGSize(width: Self.padX, height: Self.padY)
        addSubview(interactionView)

        registerForDraggedTypes([Self.dragPasteboardType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(library: LibraryStore) {
        interactionView.library = library
        library.registerGridFrameProvider(interactionView)
    }

    func updateDragSlotOutlines(sourceFrame: CGRect?, companions: [CGRect]) {
        var frames: [CGRect] = []
        if let sourceFrame { frames.append(sourceFrame) }
        if !companions.isEmpty { frames.append(contentsOf: companions) }
        if frames == lastSlotOutlineFrames { return }
        lastSlotOutlineFrames = frames

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dragSlotOutlinesLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        for rect in frames {
            let outline = CALayer()
            outline.actions = NativeGridTileLayer.noActions
            outline.frame = rect
            outline.cornerRadius = StudioTheme.radiusCard
            outline.borderColor = NativeGridTileLayer.borderStrongCG
            outline.borderWidth = 1.0
            dragSlotOutlinesLayer.addSublayer(outline)
        }
        CATransaction.commit()
    }

    func updateContentSize(width: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        let totalH = max(viewportHeight, contentHeight + Self.padY * 2)
        let innerW = max(100, width - Self.padX * 2)
        let innerH = max(100, contentHeight)

        if abs(frame.width - width) > 0.25 || abs(frame.height - totalH) > 0.25 {
            frame = NSRect(x: 0, y: 0, width: width, height: totalH)
        }

        let targetTilesFrame = CGRect(x: Self.padX, y: Self.padY, width: innerW, height: innerH)
        if tilesContainerLayer.frame != targetTilesFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tilesContainerLayer.frame = targetTilesFrame
            dragSlotOutlinesLayer.frame = CGRect(origin: .zero, size: targetTilesFrame.size)
            CATransaction.commit()
        }

        let fullBounds = NSRect(x: 0, y: 0, width: width, height: totalH)
        if interactionView.frame != fullBounds { interactionView.frame = fullBounds }
    }

    // MARK: - Unified NSDraggingDestination (same-window reorder + cross-window drop)

    private var isSameWindowDrag: Bool {
        guard let library = controller?.library else { return false }
        if let active = library.core.dragCoordinator.activeDrag {
            return active.sourceSessionID == library.sessionID
        }
        return library.drag.draggingID != nil
    }

    private func crossWindowDestination(for library: LibraryStore) -> CrossWindowDropDestination {
        .gridCanvas(
            targetSessionID: library.sessionID,
            targetSelection: library.selection,
            targetSearchActive: !library.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    private func cardLocation(from sender: NSDraggingInfo) -> CGPoint {
        let local = convert(sender.draggingLocation, from: nil)
        return CGPoint(x: local.x - Self.padX, y: local.y - Self.padY)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        handleDragUpdate(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        handleDragUpdate(sender)
    }

    private func handleDragUpdate(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller, let library = controller.library else { return [] }
        if isSameWindowDrag {
            let drag = library.drag
            guard drag.draggingID != nil else { return [] }
            library.core.dragCoordinator.noteHoveredWindow(library.sessionID)
            if drag.isMultiDrag {
                return .move
            }
            drag.updateDrop(at: cardLocation(from: sender))
            return .move
        } else {
            let coord = library.core.dragCoordinator
            guard let active = coord.activeDrag, active.sourceSessionID != library.sessionID else {
                controller.onCrossWindowDropAction?(nil)
                return []
            }
            let action = coord.resolve(destination: crossWindowDestination(for: library), in: library)
            guard action.isAllowed else {
                controller.onCrossWindowDropAction?(nil)
                return []
            }
            coord.noteHoveredWindow(library.sessionID)
            controller.onCrossWindowDropAction?(action)
            switch action.dropOperation {
            case .copy: return .copy
            case .move: return .move
            default: return .generic
            }
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        guard let controller, let library = controller.library else { return }
        if isSameWindowDrag {
            library.drag.clearTarget()
        } else {
            controller.onCrossWindowDropAction?(nil)
            library.core.dragCoordinator.clearHoveredWindow(library.sessionID)
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller, let library = controller.library else { return false }
        if isSameWindowDrag {
            let drag = library.drag
            guard !drag.isMultiDrag, let drop = drag.commitDrop() else { return false }
            library.core.dragCoordinator.finishDrag(accepted: false)
            controller.applyReorderWithSpring {
                library.applyOrder(drop.newOrder, columns: drop.columns, columnCount: drop.columnCount)
            }
            return true
        } else {
            controller.onCrossWindowDropAction?(nil)
            let coord = library.core.dragCoordinator
            guard let active = coord.activeDrag, active.sourceSessionID != library.sessionID else {
                return false
            }
            return coord.performDrop(destination: crossWindowDestination(for: library), in: library)
        }
    }
}

/// Root AppKit container view hosting `NativeGridNSScrollView`, `NativeGridClipView`, `NativeGridDocumentView`,
/// the recycled `NativeGridTileLayer` pool, batched Metal ASTC decoding, and Core Animation transitions.
@MainActor
final class NativeGridContainerNSView: NSView {
    static let astcTier = 360

    let scrollView = NativeGridNSScrollView()
    let clipView = NativeGridClipView()
    let documentView = NativeGridDocumentView()
    let transitions = NativeGridTransitionController()
    /// Viewport-sized sibling overlay hosting `GridHoverOverlay` OUTSIDE `scrollView` so AppKit keeps
    /// Responsive Scrolling enabled and never allocates a document-height SwiftUI view tree.
    private var hoverHost: NativeGridPassthroughHost<NativeTopLeadingHost<GridHoverOverlay>>?

    weak var library: LibraryStore?
    var onCrossWindowDropAction: ((ResolvedDropAction?) -> Void)?

    var renderedColumns: Int = 4
    var activeTiles: [String: NativeGridTileLayer] = [:]
    private var sparePool: [NativeGridTileLayer] = []
    private var lastAppliedViewKey: String = ""
    private var lastRevealToken: Int = -1
    private var lastKeyboardNavTrigger: Int = -1
    private var lastLightboxAssetID: String? = nil
    private var lastLayoutWidth: CGFloat = 0
    var currentCachedLayout: GridDragController.CachedGridLayout?
    var currentItems: [AssetItem] = []
    var currentFrames: [CGRect] = []
    var currentSettledWidth: CGFloat = 0
    private var isLiveScrollUpdating = false
    private var lastHandledScrollOriginY: CGFloat = -.infinity
    private var cachedViewportRectInWindow: CGRect = .zero
    private var lastSyncedScrollY: CGFloat = -.infinity
    private var lastSyncedMountLow: CGFloat = 0
    private var lastSyncedMountHigh: CGFloat = 0
    private var lastSyncedViewH: CGFloat = 0
    private(set) var tileSyncPassCount: Int = 0
    private nonisolated(unsafe) var poolTrimWorkItem: DispatchWorkItem?
    nonisolated(unsafe) var resizeAnchorClearWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var scrollObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = NativeGridTileLayer.noActions
        let bg = NSColor(srgbRed: 0x0E / 255.0, green: 0x0E / 255.0, blue: 0x10 / 255.0, alpha: 1.0)
        layer?.backgroundColor = bg.cgColor

        clipView.wantsLayer = true
        clipView.drawsBackground = true
        clipView.backgroundColor = bg
        clipView.postsBoundsChangedNotifications = true
        clipView.onBoundsOriginChanged = { [weak self] origin in
            self?.handleScrollOriginChanged(origin)
        }

        scrollView.wantsLayer = true
        scrollView.contentView = clipView
        scrollView.documentView = documentView
        scrollView.drawsBackground = true
        scrollView.backgroundColor = bg
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = true
        addSubview(scrollView)

        // AppKit trackpad/wheel scrolling can update NSClipView bounds without going through `setBoundsOrigin(_:)`.
        // Observing `boundsDidChangeNotification` + `didLiveScrollNotification` guarantees zero missed scroll frames.
        let nc = NotificationCenter.default
        let boundsObs = nc.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handleScrollOriginChanged(self.clipView.bounds.origin)
            }
        }
        let liveObs = nc.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handleScrollOriginChanged(self.clipView.bounds.origin)
            }
        }
        scrollObservers = [boundsObs, liveObs]

        documentView.controller = self
        layer?.addSublayer(transitions.overlayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        poolTrimWorkItem?.cancel()
        resizeAnchorClearWorkItem?.cancel()
        for obs in scrollObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            syncWindowGeometryToDragController()
            refreshLayoutAndTiles(animateReflow: false)
        } else {
            teardown()
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        if hoverHost?.frame != bounds { hoverHost?.frame = bounds }
        transitions.updateOverlayBounds(bounds)
        syncWindowGeometryToDragController(recomputeViewport: true)

        let innerW = max(100, bounds.width - NativeGridDocumentView.padX * 2)
        if let library, abs(innerW - lastLayoutWidth) > 0.25 {
            let oldW = lastLayoutWidth
            lastLayoutWidth = innerW
            library.gridLayoutWidth = innerW
            if oldW > 100 {
                if library.drag.hoveredID != nil {
                    library.drag.hoveredID = nil
                    library.drag.hoveredStep = nil
                }
                keepTopCard(fromWidth: oldW, toWidth: innerW, columns: renderedColumns)
            }
            refreshLayoutAndTiles(animateReflow: false)
        } else {
            syncVisibleTiles(isScrollEvent: false)
        }
    }

    func teardown() {
        poolTrimWorkItem?.cancel()
        poolTrimWorkItem = nil
        resizeAnchorClearWorkItem?.cancel()
        resizeAnchorClearWorkItem = nil
        transitions.cancelAll()
        documentView.interactionView.teardown()
        documentView.updateDragSlotOutlines(sourceFrame: nil, companions: [])
        lastSyncedScrollY = -.infinity
        for (_, tile) in activeTiles {
            tile.prepareForReuse()
            tile.removeFromSuperlayer()
        }
        activeTiles.removeAll(keepingCapacity: false)
        sparePool.removeAll(keepingCapacity: false)
        if let drag = library?.drag {
            drag.preheatTrailingTask?.cancel()
            drag.preheatTrailingTask = nil
            drag.scrollToY = nil
            drag.revealPicture = nil
            drag.keepTopCard = nil
            drag.keepTopCardAcrossMode = nil
            drag.crossfadeColumns = nil
            drag.followPicture = nil
        }
    }

    // MARK: - SwiftUI State Sync Entry Point

    func syncFromSwiftUI(library: LibraryStore, columns: Int) {
        let firstBind = (self.library !== library)
        self.library = library
        documentView.configure(library: library)
        documentView.updateDragSlotOutlines(
            sourceFrame: library.drag.sourceFrame,
            companions: library.drag.companionSourceFrames
        )
        if hoverHost == nil {
            let h = NativeGridPassthroughHost(
                rootView: NativeTopLeadingHost(content: GridHoverOverlay(library: library, viewportRelative: true))
            )
            h.wantsLayer = true
            h.layer?.masksToBounds = true
            h.layer?.backgroundColor = NSColor.clear.cgColor
            h.frame = bounds
            addSubview(h, positioned: .above, relativeTo: scrollView)
            hoverHost = h
        } else if firstBind {
            hoverHost?.rootView = NativeTopLeadingHost(
                content: GridHoverOverlay(library: library, viewportRelative: true)
            )
        }
        if firstBind || library.drag.scrollToY == nil {
            installDragControllerHooks(for: library)
        }

        let columnsChanged = (columns != renderedColumns)
        renderedColumns = columns

        let newViewKey = library.currentViewKey
        if newViewKey != lastAppliedViewKey {
            lastAppliedViewKey = newViewKey
            handleViewSwitch(library: library)
        }

        if library.gridRevealToken != lastRevealToken {
            let shouldAnimate = (lastRevealToken != -1)
            lastRevealToken = library.gridRevealToken
            if shouldAnimate {
                transitions.runReveal(on: documentView.tilesContainerLayer)
            }
        }

        let navTrigger = library.keyboardNavTrigger
        let curLightboxID = library.lightboxAssetID
        let prevLightboxID = lastLightboxAssetID
        lastLightboxAssetID = curLightboxID

        refreshLayoutAndTiles(animateReflow: false, forceRecompute: columnsChanged)

        if navTrigger != lastKeyboardNavTrigger {
            let shouldScroll = (lastKeyboardNavTrigger != -1)
            lastKeyboardNavTrigger = navTrigger
            if shouldScroll {
                scrollSelectionIntoView()
            }
        }
        // Like Apple Photos: while the viewer is open, stepping between photos keeps the grid behind it
        // scrolled to the active card so closing always shrinks into a visible card.
        if let prevLightboxID, let curLightboxID, prevLightboxID != curLightboxID {
            _ = reveal(id: curLightboxID)
        }
    }

    private func installDragControllerHooks(for library: LibraryStore) {
        let drag = library.drag
        drag.scrollToY = { [weak self] y in
            self?.scrollImmediately(toY: y)
        }
        drag.revealPicture = { [weak self] id in
            self?.reveal(id: id)
        }
        drag.keepTopCard = { [weak self] fromW, toW, cols in
            self?.keepTopCard(fromWidth: fromW, toWidth: toW, columns: cols)
        }
        drag.keepTopCardAcrossMode = { [weak self] oldMode in
            self?.keepTopCardAcrossMode(from: oldMode)
        }
        drag.crossfadeColumns = { [weak self] from, to, change in
            self?.crossfadeColumns(from: from, to: to, change: change)
        }
        drag.followPicture = { [weak self] id, change in
            self?.followPicture(id: id, change: change)
        }
    }

    private func handleViewSwitch(library: LibraryStore) {
        let drag = library.drag
        transitions.cancelAll()
        drag.builtWindow = nil
        drag.crossfadeBuiltIndices = []
        drag.glideUntil = .distantPast
        drag.glideRetriesLeft = 0
        drag.resizeAnchor = nil
        drag.lastResizeScrollY = nil
        drag.lastScrollYForPreheat = -.infinity
        drag.scrollSpeedGate.reset()
        drag.hoveredID = nil
        drag.hoveredStep = nil
        drag.displayedImages.removeAll(keepingCapacity: true)
        scrollImmediately(toY: 0)
    }

    // MARK: - Window-Space Coordinate Sync

    private func syncWindowGeometryToDragController(recomputeViewport: Bool = true) {
        guard let library else { return }
        if recomputeViewport || cachedViewportRectInWindow.width <= 50 {
            let vpRect = rectInWindowTopLeft(bounds, of: self)
            if vpRect.width > 50, vpRect.height > 50 {
                cachedViewportRectInWindow = vpRect
                library.drag.gridViewport = vpRect
            }
        }
        let vpRect = cachedViewportRectInWindow
        let scrollY = clipView.bounds.origin.y
        let origin = CGPoint(
            x: vpRect.minX + NativeGridDocumentView.padX,
            y: vpRect.minY + NativeGridDocumentView.padY - scrollY
        )
        library.drag.layoutMoved(to: origin)
    }

    private func rectInWindowTopLeft(_ rect: CGRect, of view: NSView) -> CGRect {
        guard let window, let contentView = window.contentView else { return rect }
        let inContent = view.convert(rect, to: contentView)
        if contentView.isFlipped {
            return inContent
        }
        let ch = contentView.bounds.height
        return CGRect(x: inContent.minX, y: ch - inContent.maxY, width: inContent.width, height: inContent.height)
    }

    // MARK: - Synchronous Scroll Handler (0ms latency)

    private func handleScrollOriginChanged(_ origin: CGPoint) {
        guard let library, !isLiveScrollUpdating else { return }
        let scrollY = max(0, origin.y)
        if abs(scrollY - lastHandledScrollOriginY) <= 0.01 { return }
        lastHandledScrollOriginY = scrollY
        let drag = library.drag
        let maxY = max(0, documentView.frame.height - clipView.bounds.height)
        let delta = scrollY - drag.scrollOffsetY

        if abs(delta) > 0.5 {
            let now = ProcessInfo.processInfo.systemUptime
            drag.scrollDirection = delta > 0 ? 1 : -1
            if Date() >= drag.glideUntil {
                drag.lastScrollEventTime = now
                let vh = max(300, clipView.bounds.height)
                drag.scrollSpeedGate.noteScroll(offsetY: scrollY, viewportHeight: vh, now: now)
            }
            if drag.hoveredID != nil { drag.hoveredID = nil }
            if drag.hoveredStep != nil { drag.hoveredStep = nil }
            library.hoverController.noteScroll()
        }

        drag.scrollOffsetY = scrollY
        drag.maxScrollOffsetY = maxY
        syncWindowGeometryToDragController(recomputeViewport: false)

        if !library.isWindowLiveResizing,
           Date() >= drag.glideUntil,
           Date() >= drag.resizeKeepUntil,
           let expected = drag.lastResizeScrollY,
           abs(scrollY - expected) > 24 {
            drag.resizeAnchor = nil
            drag.lastResizeScrollY = nil
        }
        if let start = library.heroScrollStart, abs(scrollY - start) > 1 {
            library.endHeroZoomNow()
        }
        if transitions.isCrossfading, Date() >= drag.glideUntil, abs(scrollY - drag.glideToY) > 12 {
            transitions.cancelAll()
        }

        syncVisibleTiles(isScrollEvent: true)

        if !library.isWindowLiveResizing,
           Date() >= drag.resizeKeepUntil,
           abs(scrollY - drag.lastScrollYForPreheat) >= 80 {
            drag.lastScrollYForPreheat = scrollY
            scheduleThrottledPreheat(offsetY: scrollY)
        }
    }

    @discardableResult
    func scrollImmediately(
        toY targetY: CGFloat,
        clearResizeAnchor: Bool = false,
        preserveHover: Bool = false
    ) -> CGFloat {
        let maxY = max(0, documentView.frame.height - clipView.bounds.height)
        let clamped = min(maxY, max(0, targetY))
        isLiveScrollUpdating = true
        clipView.scroll(to: NSPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(clipView)
        let actual = clipView.bounds.origin.y
        lastHandledScrollOriginY = actual
        isLiveScrollUpdating = false
        if let drag = library?.drag {
            drag.scrollOffsetY = actual
            drag.maxScrollOffsetY = maxY
            if drag.hoveredID != nil {
                if preserveHover {
                    drag.hoverViewportVersion &+= 1
                } else {
                    drag.hoveredID = nil
                    drag.hoveredStep = nil
                }
            }
            if clearResizeAnchor {
                resizeAnchorClearWorkItem?.cancel()
                resizeAnchorClearWorkItem = nil
                drag.resizeAnchor = nil
                drag.lastResizeScrollY = nil
            }
        }
        syncWindowGeometryToDragController(recomputeViewport: false)
        syncVisibleTiles(isScrollEvent: false)
        return actual
    }

    // MARK: - Layout & Tile Recycling Core

    func refreshLayoutAndTiles(animateReflow: Bool, forceRecompute: Bool = false) {
        guard let library else { return }
        let items = library.filteredAssets
        let width = max(100, bounds.width - NativeGridDocumentView.padX * 2)
        if width > 100, abs(width - lastLayoutWidth) > 0.25 {
            lastLayoutWidth = width
            library.gridLayoutWidth = width
        }
        let settledW = library.isWindowLiveResizing ? width : max(100, width)
        let mode = library.viewMode
        let cols = renderedColumns
        let drag = library.drag

        // Capture old frames before relayout if animating a spring reflow (reorder or Mosaic −/+).
        var previousFramesByID: [String: CGRect] = [:]
        if animateReflow {
            previousFramesByID.reserveCapacity(activeTiles.count)
            for (id, tile) in activeTiles {
                previousFramesByID[id] = tile.frame
            }
        }

        let cached = drag.resolveLayout(
            items: items,
            mode: mode,
            columns: cols,
            width: settledW,
            library: library,
            makeActive: true
        )
        let inputs = drag.layoutInputs(for: items, listVersion: library.listVersion)
        drag.noteLayout(
            ids: inputs.ids,
            frames: cached.result.frames,
            mode: mode,
            sort: library.sortOrder,
            view: library.currentViewKey
        )
        drag.settledContentHeight = cached.result.totalHeight

        currentCachedLayout = cached
        currentItems = items
        currentFrames = cached.result.frames
        currentSettledWidth = settledW

        let viewH = max(300, clipView.bounds.height > 50 ? clipView.bounds.height : bounds.height)
        documentView.updateContentSize(
            width: max(100, bounds.width),
            contentHeight: cached.result.totalHeight,
            viewportHeight: viewH
        )
        drag.maxScrollOffsetY = max(0, documentView.frame.height - clipView.bounds.height)
        if clipView.bounds.origin.y > drag.maxScrollOffsetY + 1 {
            scrollImmediately(toY: drag.maxScrollOffsetY)
        } else {
            syncWindowGeometryToDragController(recomputeViewport: true)
            syncVisibleTiles(isScrollEvent: false)
        }

        if animateReflow && !previousFramesByID.isEmpty {
            var moved: [(tile: NativeGridTileLayer, oldFrame: CGRect, newFrame: CGRect)] = []
            for (id, tile) in activeTiles {
                if let oldF = previousFramesByID[id] {
                    moved.append((tile, oldF, tile.frame))
                }
            }
            transitions.animateSpringReflow(movedTiles: moved)
        }
        _ = forceRecompute
    }

    func syncVisibleTiles(isScrollEvent: Bool) {
        guard let library, let cached = currentCachedLayout else { return }
        let items = currentItems
        let frames = currentFrames
        let count = min(items.count, frames.count)
        guard count > 0 else {
            recycleAllTiles()
            return
        }

        let drag = library.drag
        let scrollY = max(0, clipView.bounds.origin.y)
        let viewH = max(300, clipView.bounds.height > 50 ? clipView.bounds.height : bounds.height)
        let visTop = max(0, scrollY - NativeGridDocumentView.padY)
        let visBot = visTop + viewH
        let totalH = cached.result.totalHeight

        // Steady-scroll micro-step gate: while the mounted band still comfortably covers the viewport
        // with ≥140pt headroom on both sides, skip redundant per-pixel tile loops & CATransactions.
        if isScrollEvent,
           abs(scrollY - lastSyncedScrollY) < 48,
           abs(viewH - lastSyncedViewH) < 1,
           (lastSyncedMountLow <= 0.5 || visTop >= lastSyncedMountLow + 140),
           (lastSyncedMountHigh >= totalH - 1 || visBot <= lastSyncedMountHigh - 140) {
            return
        }
        tileSyncPassCount &+= 1

        let scrubbingFast = drag.scrollSpeedGate.isScrubbingFast()

        // Directional mount band keeps upcoming rows hot before entering viewport; fast-scrub tightens
        // mount-ahead without ever shrinking the symmetric keep band below, eliminating mid-swipe thrash.
        let padAbove: CGFloat = scrubbingFast
            ? min(viewH * 0.35, 360)
            : (drag.scrollDirection < 0 ? min(viewH * 0.65, 720) : min(viewH * 0.35, 400))
        let padBelow: CGFloat = scrubbingFast
            ? min(viewH * 0.45, 480)
            : (drag.scrollDirection < 0 ? min(viewH * 0.35, 400) : min(viewH * 0.65, 720))

        let buildLow = max(0, visTop - padAbove)
        let buildHigh = visBot + padBelow

        // Hysteresis keep band (used during scroll events): never shrinks when `scrubbingFast` toggles
        // or scroll direction reverses, preventing 8–12 tile teardown/remount churn mid-swipe.
        let keepPad = max(max(padAbove, padBelow) + 240, min(viewH * 0.95, 960))
        let keepLow = max(0, visTop - keepPad)
        let keepHigh = visBot + keepPad

        lastSyncedScrollY = scrollY
        lastSyncedMountLow = buildLow
        lastSyncedMountHigh = buildHigh
        lastSyncedViewH = viewH

        var indices = AssetGalleryLayout.indicesInBand(
            frames: frames,
            mode: cached.key.mode,
            columns: cached.key.columns,
            spacing: 14,
            masonryPlan: cached.masonryPlan,
            low: buildLow,
            high: buildHigh
        )

        // Pin currently dragged or companion cards so drag-out never unmounts its home tile.
        var pinnedIDs = Set<String>()
        if drag.draggingID != nil || drag.hiddenID != nil {
            var seen = Set(indices)
            for id in ([drag.draggingID, drag.hiddenID].compactMap { $0 } + drag.liftedCompanions.map(\.id)) {
                pinnedIDs.insert(id)
                if let idx = cached.indexByID[id], idx < count, seen.insert(idx).inserted {
                    indices.append(idx)
                }
            }
        }

        var wantedIDs = Set<String>()
        wantedIDs.reserveCapacity(indices.count)
        for idx in indices { wantedIDs.insert(items[idx].id) }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let selectedIDs = library.selectedAssetIDs
        let hiddenIDs = drag.hiddenIDs
        let glideHidden = drag.glideHidden
        let colCount = max(1, cached.key.columns)
        let colWidth = max(40, (currentSettledWidth - 14 * CGFloat(colCount - 1)) / CGFloat(colCount))
        let mode = cached.key.mode

        var astcBatch: [MetalASTCDecoder.DecodeRequest] = []
        astcBatch.reserveCapacity(min(indices.count, 64))

        var didBeginTransaction = false
        func beginTransactionIfNeeded() {
            if !didBeginTransaction {
                didBeginTransaction = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
            }
        }

        // 1. Recycle tiles no longer in the active (or scroll-hysteresis keep) band.
        var toRemove: [String] = []
        for (id, tile) in activeTiles where !wantedIDs.contains(id) {
            if isScrollEvent {
                if !pinnedIDs.contains(id) && (tile.frame.maxY < keepLow || tile.frame.minY > keepHigh) {
                    toRemove.append(id)
                }
            } else {
                toRemove.append(id)
            }
        }
        if !toRemove.isEmpty {
            beginTransactionIfNeeded()
            for id in toRemove {
                if let tile = activeTiles.removeValue(forKey: id) {
                    tile.prepareForReuse()
                    tile.removeFromSuperlayer()
                    sparePool.append(tile)
                    drag.mountedTileIDs.remove(id)
                    drag.clearDisplayedImage(for: id)
                }
            }
        }

        // 2. Mount or update every tile in the active band.
        for idx in indices {
            let item = items[idx]
            let frame = frames[idx]
            let isInVP = (frame.maxY >= visTop - 160 && frame.minY <= visBot + 160)
            let previewTier = ThumbnailCache.gridTier(
                forCard: mode.wholePictures
                    ? frame.size
                    : CGSize(width: colWidth, height: mode == .uniform ? colWidth : colWidth / max(0.05, item.aspectRatio)),
                aspectRatio: item.aspectRatio,
                scale: scale
            )
            let desiredTier = isInVP ? previewTier : ThumbnailCache.smallTier

            // Fast path for already-mounted tiles during scrolling: frame, selection, badge, and revision
            // cannot change mid-scroll, so avoid `cacheKey`, `displayName`, and redundant CALayer writes.
            if isScrollEvent, let existing = activeTiles[item.id] {
                let farOffVP = (frame.maxY < visTop - viewH || frame.minY > visBot + viewH)
                if farOffVP,
                   existing.loadedTier > ThumbnailCache.smallTier,
                   drag.draggingID != item.id && !hiddenIDs.contains(item.id),
                   let quick = ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: ThumbnailCache.smallTier),
                   let cg = quick.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    beginTransactionIfNeeded()
                    existing.setCGImage(cg, tier: ThumbnailCache.smallTier)
                    drag.noteDisplayedImage(quick, for: item.id)
                }

                let tierIncreased = desiredTier > existing.requestedTier
                let enteredVP = isInVP && !existing.isInViewport
                existing.isInViewport = isInVP
                existing.requestedTier = desiredTier
                if (tierIncreased || enteredVP) && existing.loadedTier < desiredTier {
                    startTileUpgradeTask(tile: existing, item: item, desiredTier: desiredTier, isInViewport: isInVP)
                }
                continue
            }

            let isSelected = selectedIDs.contains(item.id)
            let isHidden = hiddenIDs.contains(item.id) || (!glideHidden.isEmpty && glideHidden.contains(item.id))
            let revKey = ThumbnailCache.shared.cacheKey(for: item, size: ThumbnailCache.smallTier)

            beginTransactionIfNeeded()
            let tile: NativeGridTileLayer
            let isFreshMount: Bool
            if let existing = activeTiles[item.id] {
                tile = existing
                isFreshMount = (existing.revisionKey != revKey)
            } else {
                tile = sparePool.popLast() ?? NativeGridTileLayer()
                activeTiles[item.id] = tile
                documentView.tilesContainerLayer.addSublayer(tile)
                drag.mountedTileIDs.insert(item.id)
                isFreshMount = true
            }

            tile.itemAspectRatio = max(0.05, item.aspectRatio)
            tile.applyLayout(frame: frame, scale: scale)
            tile.updateChrome(
                isSelected: isSelected,
                isHiddenCard: isHidden,
                badgeText: item.badgeText,
                displayName: library.displayName(for: item),
                isVideo: item.mediaType == .video,
                scale: scale
            )

            // Downgrade zoomed-in 1,600px cards far outside the viewport back to 560px if already in RAM.
            let farOffVP = (frame.maxY < visTop - viewH || frame.minY > visBot + viewH)
            if farOffVP,
               tile.loadedTier > ThumbnailCache.smallTier,
               drag.draggingID != item.id && !hiddenIDs.contains(item.id),
               let quick = ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: ThumbnailCache.smallTier),
               let cg = quick.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                tile.setCGImage(cg, tier: ThumbnailCache.smallTier)
                drag.noteDisplayedImage(quick, for: item.id)
            }

            let tierIncreased = desiredTier > tile.requestedTier
            let enteredVP = isInVP && !tile.isInViewport
            tile.isInViewport = isInVP
            tile.requestedTier = desiredTier

            if isFreshMount {
                tile.loadTask?.cancel()
                tile.loadTask = nil
                tile.tileGeneration &+= 1
                tile.itemID = item.id
                tile.revisionKey = revKey
                let gen = tile.tileGeneration

                // Frame-1 instant lookup:
                // 1) 1,600px or 560px already in RAM (0ms, sharpest immediately!)
                // 2) Queue 360² ASTC GPU decode into this frame's single Metal batch (~1–3ms)
                //    AND bridge with 5 µs v1 micro strip so there is zero blank gray frame!
                if let sharp = ThumbnailCache.shared.cachedBestGridThumbnail(
                    for: item, upTo: desiredTier, decodeMicroOnMiss: false
                ), sharp.tier >= ThumbnailCache.smallTier,
                   let cg = sharp.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    tile.setCGImage(cg, tier: sharp.tier)
                    drag.noteDisplayedImage(sharp.image, for: item.id)
                } else {
                    if let microCG = ThumbnailCache.shared.cachedMicroCGImage(for: item, decodeOnMiss: false) {
                        tile.setCGImage(microCG, tier: ThumbnailCache.microTier)
                        drag.noteDisplayedImage(
                            NSImage(cgImage: microCG, size: NSSize(width: microCG.width, height: microCG.height)),
                            for: item.id
                        )
                    } else {
                        tile.showPlaceholder(isVideo: item.mediaType == .video)
                    }

                    if let astcSlot = ThumbnailCache.shared.mappedASTCSlot(for: item) {
                        astcBatch.append(MetalASTCDecoder.DecodeRequest(
                            itemID: item.id, key: revKey, generation: gen, slot: astcSlot
                        ))
                    }
                }

                if tile.loadedTier < desiredTier {
                    startTileUpgradeTask(tile: tile, item: item, desiredTier: desiredTier, isInViewport: isInVP)
                }
            } else if (tierIncreased || enteredVP) && tile.loadedTier < desiredTier {
                startTileUpgradeTask(tile: tile, item: item, desiredTier: desiredTier, isInViewport: isInVP)
            }
        }

        if didBeginTransaction {
            CATransaction.commit()
        }

        // Submit ONE Metal command buffer for all newly visible ASTC tiles in this scroll frame.
        if !astcBatch.isEmpty {
            MetalASTCDecoder.shared.decodeBatch(astcBatch) { [weak self] results in
                MainActor.assumeIsolated {
                    self?.deliverASTCDecodes(results)
                }
            }
        }

        if isScrollEvent && !toRemove.isEmpty {
            schedulePoolTrim()
        }
    }

    private func deliverASTCDecodes(_ results: [MetalASTCDecoder.DecodeResult]) {
        guard !results.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for res in results {
            guard let tile = activeTiles[res.itemID],
                  tile.tileGeneration == res.generation,
                  tile.revisionKey == res.key,
                  tile.loadedTier < Self.astcTier else {
                res.image.releaseUnattached()
                continue
            }
            switch res.image {
            case .surface(let lease):
                tile.setDecodedSurface(lease, tier: Self.astcTier)
            case .cgImage(let cg):
                tile.setCGImage(cg, tier: Self.astcTier)
                library?.drag.noteDisplayedImage(
                    NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)),
                    for: res.itemID
                )
            }
        }
        CATransaction.commit()
    }

    private func startTileUpgradeTask(
        tile: NativeGridTileLayer,
        item: AssetItem,
        desiredTier: Int,
        isInViewport: Bool
    ) {
        let gen = tile.tileGeneration
        let itemID = item.id
        tile.loadTask?.cancel()
        tile.loadTask = Task { @MainActor [weak self, weak tile] in
            guard let self, let tile, let library = self.library else { return }
            let base = ThumbnailCache.smallTier

            // While actively whipping the scrollbar fast AND covered by our instant ASTC/micro strip,
            // hold off on 560px SSD decodes so Metal ASTC stays 120fps silky with zero CPU contention.
            if tile.loadedTier < base {
                while tile.loadedTier >= ThumbnailCache.microTier
                        && library.drag.scrollSpeedGate.isScrubbingFast() {
                    try? await Task.sleep(for: .milliseconds(45))
                    guard !Task.isCancelled, tile.tileGeneration == gen, tile.itemID == itemID else { return }
                }
                if let img = await ThumbnailCache.shared.thumbnail(
                    for: item,
                    maxPixelSize: CGFloat(base),
                    generate: isInViewport,
                    highPriority: isInViewport
                )?.nsImage,
                   !Task.isCancelled,
                   tile.tileGeneration == gen,
                   tile.itemID == itemID,
                   tile.loadedTier < base,
                   let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    tile.setCGImage(cg, tier: base)
                    CATransaction.commit()
                    library.drag.noteDisplayedImage(img, for: itemID)
                }
            }

            // Optional 1,600px sharpness upgrade for large 2–4 column cards when visible.
            guard !Task.isCancelled,
                  isInViewport,
                  desiredTier > base,
                  tile.tileGeneration == gen,
                  tile.itemID == itemID,
                  tile.loadedTier < desiredTier else { return }

            // 1) Instant RAM hit (0ms, no SSD decode or mid-swipe stall).
            if let ramImg = ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: desiredTier),
               let cg = ramImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tile.setCGImage(cg, tier: desiredTier)
                CATransaction.commit()
                library.drag.noteDisplayedImage(ramImg, for: itemID)
                return
            }

            // 2) Defer 1,600px SSD decode & 10 MB GPU texture upload while actively scrolling so finger
            // swipes stay 100% stutter-free on 560px/ASTC; sharpen cleanly once scroll settles (~140ms).
            while !Task.isCancelled {
                let now = ProcessInfo.processInfo.systemUptime
                let scrolling = (now - library.drag.lastScrollEventTime) < 0.14
                    || library.drag.scrollSpeedGate.isScrubbingFast(at: now)
                if !scrolling { break }
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, tile.tileGeneration == gen, tile.itemID == itemID, tile.isInViewport else {
                    return
                }
            }
            guard !Task.isCancelled, tile.tileGeneration == gen, tile.itemID == itemID, tile.isInViewport else {
                return
            }

            if let ssdImg = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: CGFloat(desiredTier), generate: false, highPriority: true
            )?.nsImage,
               !Task.isCancelled,
               tile.tileGeneration == gen,
               tile.itemID == itemID,
               tile.isInViewport,
               let cg = ssdImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tile.setCGImage(cg, tier: desiredTier)
                CATransaction.commit()
                library.drag.noteDisplayedImage(ssdImg, for: itemID)
                return
            }

            let now = ProcessInfo.processInfo.systemUptime
            let delayMs = ThumbnailCache.largeUpgradeDelayMs(
                isScrollingActively: (now - library.drag.lastScrollEventTime) < 0.25,
                isRecentSizeChange: now < library.drag.recentSizeChangeUntil
            )
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, tile.tileGeneration == gen, tile.itemID == itemID, tile.isInViewport else {
                    return
                }
            }
            if let genImg = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: CGFloat(desiredTier), generate: true, highPriority: true
            )?.nsImage,
               !Task.isCancelled,
               tile.tileGeneration == gen,
               tile.itemID == itemID,
               tile.isInViewport,
               let cg = genImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tile.setCGImage(cg, tier: desiredTier)
                CATransaction.commit()
                library.drag.noteDisplayedImage(genImg, for: itemID)
            }
        }
    }

    private func recycleAllTiles() {
        lastSyncedScrollY = -.infinity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, tile) in activeTiles {
            tile.prepareForReuse()
            tile.removeFromSuperlayer()
            sparePool.append(tile)
            library?.drag.mountedTileIDs.remove(id)
            library?.drag.clearDisplayedImage(for: id)
        }
        activeTiles.removeAll(keepingCapacity: true)
        CATransaction.commit()
    }

    private func schedulePoolTrim() {
        poolTrimWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let cap = max(64, self.activeTiles.count / 2)
            if self.sparePool.count > cap {
                self.sparePool.removeLast(self.sparePool.count - cap)
            }
        }
        poolTrimWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }
}
