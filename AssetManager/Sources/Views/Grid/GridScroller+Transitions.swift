import SwiftUI

extension GridScroller {
    /// Throttles rolling preheat updates during rapid scrollbar drags (~30/sec max instead of 275/sec)
    /// while always firing a trailing update 30ms after scrolling stops so the exact resting screen
    /// jumps straight to the front of the decode queue. Paused while the opaque Lightbox is open so
    /// stepping through full-res photos never triggers competing hidden-grid thumbnail decodes.
    func scheduleThrottledPreheat(offsetY: CGFloat) {
        guard library.lightboxAssetID == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let scrubbingFast = dragController.scrollSpeedGate.isScrubbingFast(at: now)
        dragController.preheatTrailingTask?.cancel()
        if now - dragController.lastPreheatTime >= 0.033 {
            dragController.lastPreheatTime = now
            updateRollingPreheat(offsetY: offsetY, isScrubbingFast: scrubbingFast)
        }
        let trailingMs = scrubbingFast ? 95 : 30
        dragController.preheatTrailingTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(trailingMs))
            guard !Task.isCancelled, library.lightboxAssetID == nil else { return }
            let settleNow = ProcessInfo.processInfo.systemUptime
            dragController.lastPreheatTime = settleNow
            updateRollingPreheat(
                offsetY: dragController.scrollOffsetY,
                isScrubbingFast: dragController.scrollSpeedGate.isScrubbingFast(at: settleNow)
            )
        }
    }

    /// Rolling SSD-to-RAM prefetch window (like PHCachingImageManager): keeps in-flight decodes
    /// running, promotes visible cards to high priority, warms ~2.5 screens ahead plus ~1.0 screen
    /// behind (sized to fit cleanly inside `smallMemoryCache` with zero self-eviction thrash), all
    /// strictly off the main thread.
    func updateRollingPreheat(offsetY: CGFloat, isScrubbingFast: Bool = false) {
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
        let behindLow: CGFloat
        let behindHigh: CGFloat
        if dir >= 0 {
            aheadLow = visHigh
            aheadHigh = visHigh + h * 2.5
            behindLow = max(0, visLow - h * 1.0)
            behindHigh = visLow
        } else {
            aheadLow = max(0, visLow - h * 2.5)
            aheadHigh = visLow
            behindLow = visHigh
            behindHigh = visHigh + h * 1.0
        }

        let minBandY = min(visLow, min(aheadLow, behindLow))
        let maxBandY = max(visHigh, max(aheadHigh, behindHigh))
        let candidates = AssetGalleryLayout.indicesInBand(
            frames: frames,
            mode: cached.key.mode,
            columns: cached.key.columns,
            spacing: 14,
            masonryPlan: cached.masonryPlan,
            low: minBandY,
            high: maxBandY
        )

        var visibleItems: [AssetItem] = []
        var aheadItems: [AssetItem] = []
        var behindItems: [AssetItem] = []
        visibleItems.reserveCapacity(48)
        aheadItems.reserveCapacity(160)
        behindItems.reserveCapacity(72)
        for i in candidates {
            let f = frames[i]
            if f.maxY >= visLow && f.minY <= visHigh {
                visibleItems.append(items[i])
            } else if f.maxY >= aheadLow && f.minY <= aheadHigh {
                aheadItems.append(items[i])
            } else if f.maxY >= behindLow && f.minY <= behindHigh {
                behindItems.append(items[i])
            }
        }
        if dir < 0 { aheadItems.reverse() } else { behindItems.reverse() }
        aheadItems.append(contentsOf: behindItems)
        library.updateVisiblePreheat(visible: visibleItems, ahead: aheadItems, isScrubbingFast: isScrubbingFast)
    }

    /// Window or side panel resize: the cards reflow, and the grid scrolls so the top card (the
    /// first in order showing at the top edge) stays where it was, cut off by the same share if it was.
    /// Uses O(1) closed-form math for Uniform, Masonry & Mosaic and shares `liveResizeBox` with
    /// `AssetGalleryLayout` for Justified so live dragging never computes all N frames twice per frame.
    func keepTopCard(fromWidth: CGFloat, toWidth: CGFloat, columns cols: Int) {
        guard fromWidth > 150, toWidth > 150, dragController.draggingID == nil, library.heroZoom == nil,
              abs(fromWidth - toWidth) > 0.25 else { return }
        let items = library.filteredAssets
        guard !items.isEmpty else { return }
        let pad: CGFloat = 20 // the grid's top padding
        let inputs = dragController.layoutInputs(for: items, listVersion: library.listVersion)
        let mode = library.viewMode
        let colCount = max(1, cols)

        if dragController.resizeAnchor == nil {
            let oldLayout = dragController.resolveLayout(
                items: items, mode: mode, columns: cols, width: fromWidth, library: library, makeActive: false
            )
            let old = oldLayout.result.frames
            let top = dragController.scrollOffsetY - pad
            guard top > 0, top < oldLayout.result.totalHeight else { return }
            let bandHigh = top + max(600, dragController.gridViewport.height)
            let band = AssetGalleryLayout.indicesInBand(
                frames: old,
                mode: mode,
                columns: cols,
                spacing: 14,
                masonryPlan: oldLayout.masonryPlan,
                low: top,
                high: bandHigh
            )
            guard let i = band.first(where: { old[$0].maxY > top }) ?? old.firstIndex(where: { $0.maxY > top }) else { return }
            dragController.resizeAnchor = (items[i].id, (top - old[i].minY) / max(old[i].height, 1))
        }
        dragController.resizeAnchorClear?.cancel()
        dragController.resizeAnchorClear = Task { @MainActor [dragController] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            dragController.resizeAnchor = nil
            dragController.resizeKeepIndices = []
            dragController.resizeKeepUntil = .distantPast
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
        let cachedMosaicPlan: AssetGalleryLayout.MosaicResizePlan? = (mode == .mosaic
            && dragController.cachedLayout?.key.listVersion == library.listVersion
            && dragController.cachedLayout?.key.mode == .mosaic
            && dragController.cachedLayout?.key.columns == cols
            && dragController.cachedLayout?.key.mosaicRolesVersion == rolesVer)
            ? dragController.cachedLayout?.mosaicPlan
            : nil

        if mode == .uniform {
            anchorFrame = AssetGalleryLayout.uniformFrame(at: idx, containerWidth: toWidth, columns: colCount, spacing: 14)
            newTotalHeight = AssetGalleryLayout.uniformTotalHeight(count: items.count, containerWidth: toWidth, columns: colCount, spacing: 14)
        } else if let plan = cachedMasonryPlan, idx < plan.slots.count {
            anchorFrame = plan.frame(at: idx, containerWidth: toWidth)
            newTotalHeight = plan.totalHeight(for: toWidth)
        } else if let plan = cachedMosaicPlan, idx < plan.itemCount {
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
            let bandLow = max(0, keepLow - pad)
            let bandHigh = max(bandLow, keepHigh - pad)
            if mode == .uniform {
                let cw = max(40, (toWidth - 14 * CGFloat(colCount - 1)) / CGFloat(colCount))
                let stepY = cw + 14
                let firstRow = max(0, Int(floor((keepLow - pad) / max(1, stepY))))
                let lastRow = max(firstRow, Int(ceil((keepHigh - pad) / max(1, stepY))))
                let lo = min(items.count, firstRow * colCount)
                let hi = min(items.count, (lastRow + 1) * colCount)
                for k in lo..<hi { keepIndices.insert(k) }
            } else if let plan = cachedMasonryPlan {
                for colList in plan.columnIndices where !colList.isEmpty {
                    var lo = 0, hi = colList.count
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if plan.frame(at: colList[mid], containerWidth: toWidth).maxY < bandLow {
                            lo = mid + 1
                        } else {
                            hi = mid
                        }
                    }
                    var k = lo
                    while k < colList.count {
                        let itemIdx = colList[k]
                        let f = plan.frame(at: itemIdx, containerWidth: toWidth)
                        if f.minY > bandHigh { break }
                        if f.maxY >= bandLow { keepIndices.insert(itemIdx) }
                        k += 1
                    }
                }
            } else if let plan = cachedMosaicPlan {
                for k in plan.indicesInBand(low: bandLow, high: bandHigh, containerWidth: toWidth) {
                    keepIndices.insert(k)
                }
            } else if let frames = fullFramesForKeep {
                for k in AssetGalleryLayout.indicesInBand(
                    frames: frames,
                    mode: mode,
                    columns: colCount,
                    spacing: 14,
                    masonryPlan: nil,
                    low: bandLow,
                    high: bandHigh
                ) {
                    keepIndices.insert(k)
                }
            }
            dragController.resizeKeepIndices = keepIndices
            dragController.resizeKeepUntil = Date().addingTimeInterval(0.6)
        }

        guard abs(target - dragController.scrollOffsetY) > 0.5 else { return }
        dragController.lastResizeScrollY = target
        let needsRetry = isJump || target > dragController.maxScrollOffsetY - 1
        if needsRetry {
            let settled = dragController.settledContentHeight
            let band = AssetGalleryLayout.resizeSafeSettledBand(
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
                mosaicPlan: cachedMosaicPlan,
                liveFrames: fullFramesForKeep,
                anchorIndex: nil,
                anchorRatio: 0
            )
            let visH = max(300, band.visBot - band.visTop)
            let nextWindow = GridWindow(
                low: max(0, band.visTop - min(visH * 0.45, 650)),
                high: band.visBot + min(visH * 0.75, 1000),
                basis: settled > 0 ? settled : newContentHeight,
                viewKey: library.currentViewKey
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
    func keepTopCard(fromMode oldMode: GridViewMode) {
        guard oldMode != library.viewMode, dragController.draggingID == nil, library.heroZoom == nil else { return }
        let items = library.filteredAssets
        guard !items.isEmpty else { return }
        let width = library.gridLayoutWidth
        let cols = library.renderedGridColumns
        let oldLayout = dragController.resolveLayout(
            items: items, mode: oldMode, columns: cols, width: width, library: library, makeActive: false
        )
        let newLayout = dragController.resolveLayout(
            items: items, mode: library.viewMode, columns: cols, width: width, library: library, makeActive: false
        )
        glideRearrange(old: oldLayout.result.frames,
                       new: newLayout.result.frames,
                       newTotalHeight: newLayout.result.totalHeight,
                       oldMode: oldMode,
                       newMode: library.viewMode,
                       columns: cols,
                       oldMasonryPlan: oldLayout.masonryPlan,
                       newMasonryPlan: newLayout.masonryPlan,
                       items: items, animation: GridContent.modeSpring, fade: GridMotion.layoutFade)
    }

    /// A layout switch glide anchored around the top card that moves sideways least.
    /// Cards on screen both before and after glide; the rest fade via pinned copies so nothing flies
    /// across the top edge.
    func glideRearrange(old: [CGRect], new: [CGRect], newTotalHeight: CGFloat? = nil,
                                oldMode: GridViewMode? = nil, newMode: GridViewMode? = nil,
                                columns: Int = 4,
                                oldMasonryPlan: AssetGalleryLayout.MasonryResizePlan? = nil,
                                newMasonryPlan: AssetGalleryLayout.MasonryResizePlan? = nil,
                                items: [AssetItem], animation: Animation,
                                fade: Animation? = nil) {
        guard old.count == items.count, new.count == items.count else { return }
        let pad: CGFloat = 20 // the grid's top padding
        let from = dragController.scrollOffsetY
        let viewHeight = max(1, dragController.gridViewport.height)
        let top = from - pad
        let candidateBand: [Int]
        if let oldMode {
            candidateBand = AssetGalleryLayout.indicesInBand(
                frames: old,
                mode: oldMode,
                columns: columns,
                spacing: 14,
                masonryPlan: oldMasonryPlan,
                low: top,
                high: top + viewHeight * 0.4
            )
        } else {
            candidateBand = Array(items.indices)
        }
        let candidates = candidateBand.filter { old[$0].maxY > top && old[$0].minY < top + viewHeight * 0.4 }
        func cost(_ k: Int) -> CGFloat { abs(new[k].minX - old[k].minX) + 0.25 * max(0, old[k].minY - top) }
        var target = from
        if let i = candidates.min(by: { cost($0) < cost($1) }) {
            target = new[i].minY - (old[i].minY - from)
        }
        let resolvedMaxY: CGFloat
        if let newTotalHeight {
            resolvedMaxY = newTotalHeight
        } else {
            var maxY: CGFloat = 0
            for f in new { if f.maxY > maxY { maxY = f.maxY } }
            resolvedMaxY = maxY
        }
        let contentHeight = resolvedMaxY + 2 * pad
        let to = min(max(0, target), max(0, contentHeight - viewHeight))

        let padX: CGFloat = 24
        let builtLow = dragController.builtWindow?.low ?? max(0, top - viewHeight)
        let builtHigh = dragController.builtWindow?.high ?? (top + viewHeight * 2)
        let slack: CGFloat = 60
        let relevantIndices: [Int]
        if let oldMode, let newMode {
            var seen = Set<Int>()
            seen.reserveCapacity(256)
            for idx in AssetGalleryLayout.indicesInBand(
                frames: old, mode: oldMode, columns: columns, spacing: 14, masonryPlan: oldMasonryPlan,
                low: from - pad - slack, high: from - pad + viewHeight + slack
            ) { seen.insert(idx) }
            for idx in AssetGalleryLayout.indicesInBand(
                frames: old, mode: oldMode, columns: columns, spacing: 14, masonryPlan: oldMasonryPlan,
                low: builtLow, high: builtHigh
            ) { seen.insert(idx) }
            for idx in AssetGalleryLayout.indicesInBand(
                frames: new, mode: newMode, columns: columns, spacing: 14, masonryPlan: newMasonryPlan,
                low: to - pad - slack, high: to - pad + viewHeight + slack
            ) { seen.insert(idx) }
            for idx in AssetGalleryLayout.indicesInBand(
                frames: new, mode: newMode, columns: columns, spacing: 14, masonryPlan: newMasonryPlan,
                low: builtLow, high: builtHigh
            ) { seen.insert(idx) }
            relevantIndices = seen.sorted()
        } else {
            relevantIndices = Array(items.indices)
        }
        var keep = Set<String>()
        var hidden = Set<String>()
        var copies: [GhostCard] = []
        var missing: [(copy: String, item: AssetItem)] = []
        var visibleLarge: [AssetItem] = []
        let selectedIDs = library.selectedAssetIDs
        for k in relevantIndices {
            let id = items[k].id
            let oldFrame = old[k]
            let newFrame = new[k]
            let a = oldFrame.offsetBy(dx: padX, dy: pad - from), b = newFrame.offsetBy(dx: padX, dy: pad - to)
            let before = a.maxY > -slack && a.minY < viewHeight + slack
            let after = b.maxY > -slack && b.minY < viewHeight + slack
            if after, ThumbnailCache.gridTier(forCard: newFrame.size, aspectRatio: items[k].aspectRatio, scale: 2) > ThumbnailCache.smallTier {
                visibleLarge.append(items[k])
            }
            if before || after { keep.insert(id) }
            if before && after { continue }
            // Only hide cards that are visible or mounted in the active build window (avoid inserting
            // ~10k offscreen IDs into `glideHidden` on every layout switch).
            if before || after
                || (oldFrame.maxY >= builtLow && oldFrame.minY <= builtHigh)
                || (newFrame.maxY >= builtLow && newFrame.minY <= builtHigh) {
                hidden.insert(id)
            }
            guard before || after else { continue }
            let image = ThumbnailCache.shared.cachedBestGridThumbnail(for: items[k], upTo: 4096, decodeMicroOnMiss: false)?.image
            if before { copies.append(GhostCard(id: id + "<", rect: a, image: image, fadesIn: false, selected: selectedIDs.contains(id))) }
            if after { copies.append(GhostCard(id: id + ">", rect: b, image: image, fadesIn: true, selected: selectedIDs.contains(id))) }
            if image == nil, after { missing.append((id + ">", items[k])) }
        }
        dragController.glideKeepBuilt = keep
        dragController.switchUntil = Date().addingTimeInterval(0.8)
        dragController.recentSizeChangeUntil = ProcessInfo.processInfo.systemUptime + 1.0
        ThumbnailCache.shared.prewarmVisibleLarge(items: visibleLarge)
        let next = ghostTarget + 1
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            dragController.glideHidden = hidden
            ghosts = copies
            ghostRevision &+= 1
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
                ghostRevision &+= 1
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
                    ghostRevision &+= 1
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
    func crossfadeColumns(from: Int, to: Int, change: () -> Void) {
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
                         mode: mode,
                         oldColumns: from,
                         newColumns: to,
                         oldMasonryPlan: oldLayout.masonryPlan,
                         newMasonryPlan: newLayout.masonryPlan,
                         items: items, change: change)
    }

    /// The crossfade behind column changes, scaled so the top card maps exactly onto itself.
    func crossfadeLayouts(old: [CGRect], oldTotalHeight: CGFloat,
                                  new: [CGRect], newTotalHeight: CGFloat,
                                  mode: GridViewMode? = nil,
                                  oldColumns: Int = 4,
                                  newColumns: Int = 4,
                                  oldMasonryPlan: AssetGalleryLayout.MasonryResizePlan? = nil,
                                  newMasonryPlan: AssetGalleryLayout.MasonryResizePlan? = nil,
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
        let topCandidates: [Int]
        let candidates: [Int]
        if let mode {
            topCandidates = AssetGalleryLayout.indicesInBand(
                frames: old, mode: mode, columns: oldColumns, spacing: 14, masonryPlan: oldMasonryPlan,
                low: top, high: top + view.height * 0.4
            ).filter { old[$0].maxY > top && old[$0].minY < top + view.height * 0.4 }
            if !topCandidates.isEmpty {
                candidates = topCandidates
            } else {
                candidates = AssetGalleryLayout.indicesInBand(
                    frames: old, mode: mode, columns: oldColumns, spacing: 14, masonryPlan: oldMasonryPlan,
                    low: top, high: top + view.height
                ).filter { old[$0].maxY > top && old[$0].minY < top + view.height }
            }
        } else {
            topCandidates = items.indices.filter { old[$0].maxY > top && old[$0].minY < top + view.height * 0.4 }
            candidates = !topCandidates.isEmpty
                ? topCandidates
                : items.indices.filter { old[$0].maxY > top && old[$0].minY < top + view.height }
        }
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
        // In Mosaic/Justified, the top row may keep the exact same width while lower rows resize — still
        // animate those with a neutral 1× crossfade instead of snapping.
        let plan = CrossfadePlan.compute(
            old: old, new: new, anchorIndex: i,
            oldScroll: scroll, newScroll: landed,
            padX: padX, padY: padY, viewportHeight: view.height
        )
        let padAbove = min(view.height * 0.45, 500)
        let padBelow = min(view.height * 0.85, 900)
        let nextWindow = GridWindow(
            low: max(0, landed - padAbove),
            high: landed + view.height + padBelow,
            basis: contentHeight,
            viewKey: library.currentViewKey
        )
        dragController.builtWindow = nextWindow
        guard plan.shouldAnimate else {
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
        let reduceMotion = StudioMotion.shouldReduceMotion
        let k: CGFloat = reduceMotion ? 1 : plan.scale
        let pivot: CGPoint = reduceMotion ? .zero : plan.pivot
        // The copies: every card showing now plus offscreen reach when shrinking so no edge pulls into view.
        let ghostReach = CrossfadePlan.ghostReach(scale: k, viewportHeight: view.height)
        let oldCopyIndices: [Int]
        if let mode {
            oldCopyIndices = AssetGalleryLayout.indicesInBand(
                frames: old, mode: mode, columns: oldColumns, spacing: 14, masonryPlan: oldMasonryPlan,
                low: scroll - padY - ghostReach, high: scroll - padY + view.height + ghostReach
            )
        } else {
            oldCopyIndices = Array(0..<old.count)
        }
        var copies: [GhostCard] = []
        copies.reserveCapacity(oldCopyIndices.count)
        let selectedIDs = library.selectedAssetIDs
        for idx in oldCopyIndices {
            let f = old[idx]
            let r = f.offsetBy(dx: padX, dy: padY - scroll)
            guard r.maxY > -ghostReach, r.minY < view.height + ghostReach else { continue }
            let item = items[idx]
            copies.append(GhostCard(
                id: item.id, rect: r,
                image: ThumbnailCache.shared.cachedBestGridThumbnail(for: item, upTo: 4096, decodeMicroOnMiss: false)?.image,
                fadesIn: false, selected: selectedIDs.contains(item.id)
            ))
        }
        let fade = GridCrossfade(cards: copies, scale: k, pivot: pivot,
                                 contentPivot: CGPoint(x: pivot.x, y: pivot.y + landed))
        // Only mount the cards visible during the scale (+ zoom reach) on frame 1 so a 10,000-photo
        // folder builds the exact same ~40-70 cards as a small folder; offscreen scroll buffer expands
        // quietly once the 0.34s crossfade ends.
        let reach = max(0, k - 1) * view.height + 60
        let newVisibleCandidates: [Int]
        if let mode {
            newVisibleCandidates = AssetGalleryLayout.indicesInBand(
                frames: new, mode: mode, columns: newColumns, spacing: 14, masonryPlan: newMasonryPlan,
                low: landed - padY - reach, high: landed - padY + view.height + reach
            )
        } else {
            newVisibleCandidates = Array(0..<new.count)
        }
        var visibleIndices: [Int] = []
        visibleIndices.reserveCapacity(min(96, newVisibleCandidates.count))
        var visibleLarge: [AssetItem] = []
        visibleLarge.reserveCapacity(24)
        for idx in newVisibleCandidates {
            let f = new[idx]
            let y = f.minY + padY - landed
            if f.maxY + padY - landed > -reach && y < view.height + reach {
                visibleIndices.append(idx)
                let item = items[idx]
                if f.maxY + padY - landed > 0 && y < view.height,
                   ThumbnailCache.gridTier(forCard: f.size, aspectRatio: item.aspectRatio, scale: 2) > ThumbnailCache.smallTier {
                    visibleLarge.append(item)
                }
            }
        }
        dragController.recentSizeChangeUntil = ProcessInfo.processInfo.systemUptime + 1.0
        ThumbnailCache.shared.prewarmVisibleLarge(items: visibleLarge)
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
        let cleanupMs = reduceMotion ? 180 : 500
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(cleanupMs))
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
    func glideScroll(to target: CGFloat, contentHeight: CGFloat, animation: Animation?) {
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
    func followGlideScroll(offset: CGFloat, maxOffset: CGFloat) {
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
    func currentContentHeight() -> CGFloat {
        let resolved = dragController.resolveLayout(
            items: library.filteredAssets,
            mode: library.viewMode,
            columns: library.renderedGridColumns,
            width: library.gridLayoutWidth,
            library: library,
            makeActive: false
        )
        return resolved.result.totalHeight + 40
    }

    /// Where a picture sits in the grid's layout right now (nil if it isn't shown).
    func layoutFrame(of id: String) -> CGRect? {
        let items = library.filteredAssets
        guard !items.isEmpty else { return nil }
        // The current column count, read fresh: this runs from closures the grid handed out when it
        // appeared, whose own `columns` is frozen at that moment. Using it scrolled to wrong places after
        // the size slider moved (closing the viewer, Mosaic − and +).
        let resolved = dragController.resolveLayout(
            items: items,
            mode: library.viewMode,
            columns: library.renderedGridColumns,
            width: library.gridLayoutWidth,
            library: library,
            makeActive: false
        )
        guard let idx = resolved.indexByID[id], idx < resolved.result.frames.count else { return nil }
        return resolved.result.frames[idx]
    }

    /// Arrow keys: scroll just enough to show the selected card.
    func scrollSelectionIntoView() {
        guard let id = library.selectedAssetID else { return }
        reveal(id, animated: true)
    }

    /// Scrolls just enough to show a picture's whole card; returns target scroll Y if a scroll started,
    /// or nil if it was already in full view. Its position comes from the same maths as the layout, not
    /// from the card itself, which may only just have been built (asking the card made the scroll jump now and then).
    @discardableResult
    func reveal(_ id: String, animated: Bool) -> CGFloat? {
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
        if animated && !StudioMotion.shouldReduceMotion {
            withAnimation(StudioMotion.easeOut(duration: 0.14)) { scrollPosition.scrollTo(y: target) }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { scrollPosition.scrollTo(y: target) }
        }
        return target
    }
}
