import SwiftUI

/// The scrolling part of the grid. It owns the scroll position, which edge scrolling changes on every
/// frame; the cards live in `GridContent`, whose inputs don't change while scrolling, so scrolling never
/// rebuilds the cards (that made edge scrolling with a picture in hand stutter).
struct GridScroller: View {
    let library: LibraryStore
    let columns: Int
    @ViewState var scrollPosition = ScrollPosition()
    @ViewState var window = GridWindow(low: 0, high: 1800, basis: 0)
    /// A rearrange's glide home (see glideScroll): `glidePhase` animates up to `glideTarget`, and the
    /// cards are drawn `glideDelta` × (target − phase) below their place.
    @ViewState var glidePhase: Double = 0
    @ViewState var glideTarget: Double = 0
    @ViewState var glideDelta: CGFloat = 0
    /// Copies of the cards that fade instead of gliding, pinned to the screen (see glideRearrange).
    @ViewState var ghosts: [GhostCard] = []
    @ViewState var ghostRevision: Int = 0
    @ViewState var ghostPhase: Double = 0
    @ViewState var ghostTarget: Double = 0
    /// A column change's crossfade (see crossfadeColumns): `fadePhase` animates up to `fadeTarget`.
    @ViewState var crossfade: GridCrossfade?
    @ViewState var fadePhase: Double = 0
    @ViewState var fadeTarget: Double = 0
    @ViewState var viewportHeight: CGFloat = 0
    var dragController: GridDragController { library.drag }

    var body: some View {
        let effectiveMinCanvasHeight: CGFloat = (dragController.settledContentHeight <= viewportHeight + 80) ? viewportHeight : 0
        ScrollView(.vertical) {
                GridContent(
                    library: library,
                    columns: columns,
                    window: window,
                    isCrossfading: crossfade != nil,
                    minCanvasHeight: effectiveMinCanvasHeight
                )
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
                    GhostCards(cards: ghosts, phase: ghostPhase, target: ghostTarget, revision: ghostRevision)
                        .allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGRect.self) { geo in
                geo.frame(in: .global)
            } action: { rect in
                dragController.gridViewport = rect
                if dragController.settledContentHeight < max(rect.height, viewportHeight) + 120,
                   abs(rect.height - viewportHeight) > 1 {
                    viewportHeight = rect.height
                }
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGPoint.self) { geo in
                CGPoint(x: geo.contentOffset.y, y: max(0, geo.contentSize.height - geo.containerSize.height))
            } action: { _, value in
                let delta = value.x - dragController.scrollOffsetY
                if abs(delta) > 1 {
                    let now = ProcessInfo.processInfo.systemUptime
                    dragController.scrollDirection = delta > 0 ? 1 : -1
                    if Date() >= dragController.glideUntil {
                        dragController.lastScrollEventTime = now
                        let vh = max(300, dragController.gridViewport.height > 50 ? dragController.gridViewport.height : 900)
                        dragController.scrollSpeedGate.noteScroll(offsetY: value.x, viewportHeight: vh, now: now)
                    }
                    // No animation plays while the grid scrolls (no-op when nothing plays).
                    library.hoverController.noteScroll()
                }
                dragController.scrollOffsetY = value.x
                if !library.isWindowLiveResizing,
                   Date() >= dragController.glideUntil,
                   Date() >= dragController.resizeKeepUntil,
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
                   abs(value.x - dragController.lastScrollYForPreheat) >= 80 {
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
                let clampedOffsetY = min(max(0, geo.contentOffset.y), max(0, liveHeight - viewH))
                let isSteadyScroll = !library.isWindowLiveResizing
                    && dragController.resizeAnchor == nil
                    && settled > 0
                    && abs(settled - liveHeight) < 2
                let curKey = library.currentViewKey

                // O(1) steady-state fast path (~95% of scroll frames): skip resize-plan, cache, and
                // anchor lookups completely when the window isn't resizing and the built band still fits.
                if isSteadyScroll {
                    let visTop = clampedOffsetY
                    let visBot = clampedOffsetY + viewH
                    let trigger = min(viewH * 0.15, 160)
                    if let cur = dragController.builtWindow,
                       cur.viewKey == curKey,
                       abs(cur.basis - settled) < 1,
                       (cur.low <= 0 || visTop >= cur.low + trigger),
                       (cur.high >= settled || visBot <= cur.high - trigger),
                       (cur.high - cur.low) <= viewH * 2.8 + 400 {
                        return cur
                    }
                    let padAbove: CGFloat = dragController.scrollDirection < 0 ? min(viewH * 0.85, 900) : min(viewH * 0.45, 500)
                    let padBelow: CGFloat = dragController.scrollDirection < 0 ? min(viewH * 0.45, 500) : min(viewH * 0.85, 900)
                    let next = GridWindow(
                        low: max(0, visTop - padAbove),
                        high: visBot + padBelow,
                        basis: settled,
                        viewKey: curKey
                    )
                    dragController.builtWindow = next
                    return next
                }

                // Use the width from THIS same ScrollGeometry snapshot (minus 48pt horizontal padding)
                // so liveWidth can never lag a frame behind geo.contentSize.height during fast resizes.
                let snapshotWidth = geo.contentSize.width > 148 ? (geo.contentSize.width - 48) : library.gridLayoutWidth
                let liveWidth = snapshotWidth
                let mode = library.viewMode
                let cached = dragController.cachedLayout
                let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
                let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
                let masonryPlan: AssetGalleryLayout.MasonryResizePlan? = (cached?.key.listVersion == library.listVersion
                    && cached?.key.mode == .masonry
                    && cached?.key.columns == columns
                    && cached?.key.columnMemoryVersion == colMemVer)
                    ? cached?.masonryPlan
                    : nil
                let mosaicPlan: AssetGalleryLayout.MosaicResizePlan? = (cached?.key.listVersion == library.listVersion
                    && cached?.key.mode == .mosaic
                    && cached?.key.columns == columns
                    && cached?.key.mosaicRolesVersion == rolesVer)
                    ? cached?.mosaicPlan
                    : nil
                let needsLiveResizeLookup = library.isWindowLiveResizing
                    || dragController.resizeAnchor != nil
                    || (settled > 0 && abs(settled - liveHeight) >= 2)
                let liveFrames: [CGRect]? = (needsLiveResizeLookup && cached != nil && mode.wholePictures && mosaicPlan == nil)
                    ? dragController.liveResizeBox.lookup(
                        listVersion: library.listVersion, mode: mode, columns: columns,
                        columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                        width: liveWidth, count: cached!.result.frames.count
                    )?.frames
                    : nil
                let anchorInfo: (idx: Int?, ratio: CGFloat) = {
                    guard let anchor = dragController.resizeAnchor,
                          let cached,
                          let inputs = dragController.cachedInputs,
                          inputs.listVersion == library.listVersion,
                          let idx = inputs.indexByID[anchor.id],
                          idx < cached.result.frames.count else { return (nil, 0) }
                    return (idx, anchor.ratio)
                }()
                let band = AssetGalleryLayout.resizeSafeSettledBand(
                    liveOffsetY: clampedOffsetY,
                    viewportHeight: viewH,
                    liveWidth: liveWidth,
                    liveHeight: liveHeight,
                    settledFrames: cached?.result.frames ?? [],
                    settledHeight: settled,
                    mode: mode,
                    columns: columns,
                    spacing: 14,
                    masonryPlan: masonryPlan,
                    mosaicPlan: mosaicPlan,
                    liveFrames: liveFrames,
                    anchorIndex: anchorInfo.idx,
                    anchorRatio: anchorInfo.ratio
                )
                let visTop = band.visTop
                let visBot = band.visBot
                let visH = max(300, visBot - visTop)
                let scale = settled > 0 ? settled / liveHeight : 1
                let isResizing = library.isWindowLiveResizing || (settled > viewH && abs(scale - 1) >= 0.02)
                let trigger: CGFloat = isResizing ? 80 : min(visH * 0.15, 160)
                if let cur = dragController.builtWindow,
                   cur.viewKey == curKey,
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
                    basis: settled,
                    viewKey: curKey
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
                    dragController.recentSizeChangeUntil = ProcessInfo.processInfo.systemUptime + 1.0
                    let before = layoutFrame(of: id)
                    let motion: Animation? = StudioMotion.shouldReduceMotion
                        ? nil
                        : .spring(response: 0.4, dampingFraction: 0.9)
                    withAnimation(motion) { change() }
                    guard let before, let after = layoutFrame(of: id) else { return }
                    glideScroll(to: dragController.scrollOffsetY + after.minY - before.minY,
                                contentHeight: currentContentHeight(), animation: motion)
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
            .onChange(of: library.currentViewKey) { _, newKey in
                dragController.builtWindow = nil
                dragController.crossfadeBuiltIndices = []
                dragController.glideUntil = .distantPast
                dragController.glideRetriesLeft = 0
                dragController.resizeAnchor = nil
                dragController.lastResizeScrollY = nil
                dragController.lastScrollYForPreheat = -.infinity
                dragController.scrollSpeedGate.reset()
                dragController.hoveredID = nil
                dragController.hoveredStep = nil
                dragController.displayedImages.removeAll(keepingCapacity: true)
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    crossfade = nil
                    viewportHeight = dragController.gridViewport.height
                    window = GridWindow(low: 0, high: 1800, basis: 0, viewKey: newKey)
                    scrollPosition.scrollTo(edge: .top)
                }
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
}
