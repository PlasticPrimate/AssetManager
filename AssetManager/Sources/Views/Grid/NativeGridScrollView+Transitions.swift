import AppKit
import Foundation
import QuartzCore

/// Pure scroll-target math shared by `NativeGridContainerNSView` and offline unit tests.
enum NativeGridScrollMath {
    /// Returns the target scroll Y needed to bring `cardFrame` (in layout coordinates, before `padY`)
    /// into full view with a 14 pt margin, or `nil` if the card is already completely visible.
    nonisolated static func revealTarget(
        cardFrame: CGRect,
        padY: CGFloat,
        currentScrollY: CGFloat,
        viewportHeight: CGFloat,
        maxScrollY: CGFloat,
        gap: CGFloat = 14
    ) -> CGFloat? {
        guard viewportHeight > 0 else { return nil }
        let card = cardFrame.offsetBy(dx: 0, dy: padY)
        var target = currentScrollY
        if card.minY - gap < currentScrollY || card.height + gap * 2 > viewportHeight {
            target = card.minY - gap
        } else if card.maxY + gap > currentScrollY + viewportHeight {
            target = card.maxY + gap - viewportHeight
        }
        target = min(max(0, target), max(0, maxScrollY))
        return abs(target - currentScrollY) > 0.5 ? target : nil
    }

    /// Chooses the "moves sideways least" visible anchor card near the top of the viewport and
    /// computes the exact clamped destination scroll Y keeping that card at its vertical screen position
    /// (matching `GridScroller+Transitions.crossfadeLayouts` and keeping `scroll == 0` pinned at top).
    nonisolated static func crossfadeAnchorAndScroll(
        oldFrames: [CGRect],
        newFrames: [CGRect],
        oldScrollY: CGFloat,
        oldTotalHeight: CGFloat,
        newTotalHeight: CGFloat,
        padY: CGFloat,
        viewportHeight: CGFloat,
        mode: GridViewMode,
        oldColumns: Int,
        oldMasonryPlan: AssetGalleryLayout.MasonryResizePlan?
    ) -> (anchorIndex: Int, oldScroll: CGFloat, newScroll: CGFloat) {
        let count = min(oldFrames.count, newFrames.count)
        guard count > 0, viewportHeight > 0 else { return (0, 0, 0) }

        let oldMaxScroll = max(0, oldTotalHeight + 2 * padY - viewportHeight)
        let scroll = min(max(0, oldScrollY), oldMaxScroll)
        let top = scroll - padY

        var candidates = AssetGalleryLayout.indicesInBand(
            frames: oldFrames, mode: mode, columns: oldColumns, spacing: 14, masonryPlan: oldMasonryPlan,
            low: top, high: top + viewportHeight * 0.4
        ).filter { $0 < count && oldFrames[$0].maxY > top && oldFrames[$0].minY < top + viewportHeight * 0.4 }

        if candidates.isEmpty {
            candidates = AssetGalleryLayout.indicesInBand(
                frames: oldFrames, mode: mode, columns: oldColumns, spacing: 14, masonryPlan: oldMasonryPlan,
                low: top, high: top + viewportHeight
            ).filter { $0 < count && oldFrames[$0].maxY > top && oldFrames[$0].minY < top + viewportHeight }
        }

        func cost(_ k: Int) -> CGFloat {
            abs(newFrames[k].minX - oldFrames[k].minX) + 0.25 * max(0, oldFrames[k].minY - top)
        }

        let anchor: Int
        if let picked = candidates.min(by: { cost($0) < cost($1) }) {
            anchor = picked
        } else {
            anchor = (0..<count).min(by: { abs(oldFrames[$0].midY - top) < abs(oldFrames[$1].midY - top) }) ?? 0
        }

        let newMaxScroll = max(0, newTotalHeight + 2 * padY - viewportHeight)
        let rawTarget: CGFloat
        if scroll <= 0.5 {
            rawTarget = 0
        } else {
            rawTarget = newFrames[anchor].minY - (oldFrames[anchor].minY - scroll)
        }
        let landed = min(max(0, rawTarget), newMaxScroll)
        return (anchor, scroll, landed)
    }

    /// Computes the clamped destination scroll Y for a layout-mode switch (keeping `0` at the top,
    /// preserving the top anchor card's exact vertical offset in the middle, and clamping at the bottom).
    nonisolated static func modeSwitchScroll(
        oldAnchorFrame: CGRect?,
        newAnchorFrame: CGRect?,
        oldScrollY: CGFloat,
        newTotalHeight: CGFloat,
        padY: CGFloat,
        viewportHeight: CGFloat
    ) -> CGFloat {
        let newMaxScroll = max(0, newTotalHeight + 2 * padY - viewportHeight)
        guard oldScrollY > 0.5, let oldF = oldAnchorFrame, let newF = newAnchorFrame else {
            return 0
        }
        let rawTarget = newF.minY - (oldF.minY - oldScrollY)
        return min(max(0, rawTarget), newMaxScroll)
    }
}

extension NativeGridContainerNSView {
    // MARK: - Rolling Preheat

    func scheduleThrottledPreheat(offsetY: CGFloat) {
        guard let library, library.lightboxAssetID == nil else { return }
        let drag = library.drag
        let now = ProcessInfo.processInfo.systemUptime
        let scrubbingFast = drag.scrollSpeedGate.isScrubbingFast(at: now)
        drag.preheatTrailingTask?.cancel()
        if now - drag.lastPreheatTime >= 0.033 {
            drag.lastPreheatTime = now
            updateRollingPreheat(offsetY: offsetY, isScrubbingFast: scrubbingFast)
        }
        let trailingMs = scrubbingFast ? 95 : 30
        drag.preheatTrailingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(trailingMs))
            guard let self, !Task.isCancelled, let lib = self.library, lib.lightboxAssetID == nil else { return }
            let settleNow = ProcessInfo.processInfo.systemUptime
            lib.drag.lastPreheatTime = settleNow
            self.updateRollingPreheat(
                offsetY: lib.drag.scrollOffsetY,
                isScrubbingFast: lib.drag.scrollSpeedGate.isScrubbingFast(at: settleNow)
            )
        }
    }

    private func updateRollingPreheat(offsetY: CGFloat, isScrubbingFast: Bool) {
        guard let library, let cached = currentCachedLayout else { return }
        let items = currentItems
        let frames = currentFrames
        guard frames.count == items.count, !items.isEmpty else { return }

        let h = max(600, clipView.bounds.height > 50 ? clipView.bounds.height : 900)
        let top = max(0, offsetY - NativeGridDocumentView.padY)
        let dir = library.drag.scrollDirection
        let visLow = top
        let visHigh = top + h
        let aheadLow = dir >= 0 ? visHigh : max(0, visLow - h * 2.5)
        let aheadHigh = dir >= 0 ? visHigh + h * 2.5 : visLow
        let behindLow = dir >= 0 ? max(0, visLow - h * 1.0) : visHigh
        let behindHigh = dir >= 0 ? visLow : visHigh + h * 1.0

        let candidates = AssetGalleryLayout.indicesInBand(
            frames: frames, mode: cached.key.mode, columns: cached.key.columns,
            spacing: 14, masonryPlan: cached.masonryPlan,
            low: min(visLow, min(aheadLow, behindLow)),
            high: max(visHigh, max(aheadHigh, behindHigh))
        )
        var visibleItems: [AssetItem] = []
        var aheadItems: [AssetItem] = []
        var behindItems: [AssetItem] = []
        for i in candidates {
            let f = frames[i]
            if f.maxY >= visLow && f.minY <= visHigh { visibleItems.append(items[i]) }
            else if f.maxY >= aheadLow && f.minY <= aheadHigh { aheadItems.append(items[i]) }
            else if f.maxY >= behindLow && f.minY <= behindHigh { behindItems.append(items[i]) }
        }
        if dir < 0 { aheadItems.reverse() } else { behindItems.reverse() }
        aheadItems.append(contentsOf: behindItems)
        library.updateVisiblePreheat(visible: visibleItems, ahead: aheadItems, isScrubbingFast: isScrubbingFast)
    }

    // MARK: - Transitions & Navigation Hooks

    func applyReorderWithSpring(_ apply: () -> Void) {
        apply()
        refreshLayoutAndTiles(animateReflow: true)
    }

    /// Mosaic −/+ size step: computes new layout & scroll delta FIRST, shifts each old frame by the
    /// actual scroll change so every card starts from its exact pre-click screen spot (zero jolt!),
    /// and springs cleanly into the new frames.
    func followPicture(id: String, change: () -> Void) {
        guard let library else { change(); return }
        library.drag.recentSizeChangeUntil = ProcessInfo.processInfo.systemUptime + 1.0
        let oldScroll = clipView.bounds.origin.y
        let beforeFrame = currentCachedLayout?.indexByID[id].flatMap { $0 < currentFrames.count ? currentFrames[$0] : nil }
        var previousFramesByID: [String: CGRect] = [:]
        previousFramesByID.reserveCapacity(activeTiles.count)
        for (tileID, tile) in activeTiles {
            previousFramesByID[tileID] = tile.frame
        }

        change()
        refreshLayoutAndTiles(animateReflow: false, forceRecompute: true)

        var actualScrollDelta: CGFloat = clipView.bounds.origin.y - oldScroll
        if let beforeFrame,
           let afterFrame = currentCachedLayout?.indexByID[id].flatMap({ $0 < currentFrames.count ? currentFrames[$0] : nil }) {
            let deltaY = afterFrame.minY - beforeFrame.minY
            if abs(deltaY) > 0.5 {
                let landed = scrollImmediately(toY: oldScroll + deltaY, clearResizeAnchor: true, preserveHover: true)
                actualScrollDelta = landed - oldScroll
            } else if library.drag.hoveredID != nil {
                library.drag.hoverViewportVersion &+= 1
            }
        }

        if !previousFramesByID.isEmpty {
            var moved: [(tile: NativeGridTileLayer, oldFrame: CGRect, newFrame: CGRect)] = []
            moved.reserveCapacity(activeTiles.count)
            for (tileID, tile) in activeTiles {
                if let oldF = previousFramesByID[tileID] {
                    // Compensate by actual scroll delta so cards animate smoothly from their exact on-screen start.
                    let visualOld = oldF.offsetBy(dx: 0, dy: actualScrollDelta)
                    moved.append((tile, visualOld, tile.frame))
                }
            }
            transitions.animateSpringReflow(movedTiles: moved)
        }
    }

    func keepTopCard(fromWidth: CGFloat, toWidth: CGFloat, columns cols: Int) {
        guard let library, fromWidth > 150, toWidth > 150,
              library.drag.draggingID == nil, library.heroZoom == nil,
              abs(fromWidth - toWidth) > 0.25 else { return }
        let items = library.filteredAssets
        guard !items.isEmpty else { return }
        let drag = library.drag
        let pad = NativeGridDocumentView.padY
        let mode = library.viewMode
        let viewH = max(300, clipView.bounds.height > 50 ? clipView.bounds.height : bounds.height)

        if drag.resizeAnchor == nil {
            let oldLayout = drag.resolveLayout(
                items: items, mode: mode, columns: cols, width: fromWidth, library: library, makeActive: false
            )
            let top = drag.scrollOffsetY - pad
            guard top > 0, top < oldLayout.result.totalHeight else { return }
            let band = AssetGalleryLayout.indicesInBand(
                frames: oldLayout.result.frames, mode: mode, columns: cols, spacing: 14,
                masonryPlan: oldLayout.masonryPlan, low: top, high: top + viewH
            )
            guard let anchorIdx = band.first(where: { oldLayout.result.frames[$0].maxY > top }),
                  anchorIdx < items.count else { return }
            let f = oldLayout.result.frames[anchorIdx]
            let ratio = max(0, min(1, (top - f.minY) / max(f.height, 1)))
            drag.resizeAnchor = (id: items[anchorIdx].id, ratio: ratio)
        }

        guard let anchor = drag.resizeAnchor else { return }
        let newLayout = drag.resolveLayout(
            items: items, mode: mode, columns: cols, width: toWidth, library: library, makeActive: true
        )
        guard let idx = newLayout.indexByID[anchor.id], idx < newLayout.result.frames.count else { return }
        let nf = newLayout.result.frames[idx]
        let targetY = max(0, nf.minY + nf.height * anchor.ratio + pad)
        drag.lastResizeScrollY = targetY
        documentView.updateContentSize(width: max(100, bounds.width), contentHeight: newLayout.result.totalHeight, viewportHeight: viewH)
        _ = scrollImmediately(toY: targetY, clearResizeAnchor: false)

        // Clear the resize anchor 450ms after width stops changing so later programmatic scrolls
        // (arrow keys, Inspector close) never jump back to an old resize spot.
        resizeAnchorClearWorkItem?.cancel()
        let clearItem = DispatchWorkItem { [weak self] in
            guard let self, let lib = self.library, !lib.isWindowLiveResizing else { return }
            lib.drag.resizeAnchor = nil
            lib.drag.lastResizeScrollY = nil
        }
        resizeAnchorClearWorkItem = clearItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450), execute: clearItem)
    }

    func keepTopCardAcrossMode(from oldMode: GridViewMode) {
        guard let library else { return }
        let items = library.filteredAssets
        guard !items.isEmpty else { return }
        let width = max(100, bounds.width - NativeGridDocumentView.padX * 2)
        let oldScroll = max(0, clipView.bounds.origin.y)
        let viewH = max(300, clipView.bounds.height > 50 ? clipView.bounds.height : bounds.height)
        let padX = NativeGridDocumentView.padX
        let padY = NativeGridDocumentView.padY

        let oldVisibleRect = CGRect(x: 0, y: max(0, oldScroll - padY), width: width, height: viewH)
        var oldFramesByID: [String: CGRect] = [:]
        var oldSnapshotsByID: [String: (layer: CALayer, lease: MetalASTCDecoder.SurfaceLease?)] = [:]
        for (id, tile) in activeTiles {
            if tile.frame.intersects(oldVisibleRect) {
                oldFramesByID[id] = tile.frame
                let inVP = tile.frame.offsetBy(dx: padX, dy: padY - oldScroll)
                oldSnapshotsByID[id] = tile.makeGhostSnapshot(frameInViewport: inVP)
            }
        }

        let top = max(0, oldScroll - padY)
        let oldAnchorIdx = currentFrames.indices.first(where: { currentFrames[$0].maxY > top })
        let anchorID = oldAnchorIdx.flatMap { $0 < currentItems.count ? currentItems[$0].id : nil }
        let oldAnchorFrame = oldAnchorIdx.flatMap { $0 < currentFrames.count ? currentFrames[$0] : nil }

        refreshLayoutAndTiles(animateReflow: false, forceRecompute: true)
        let newAnchorFrame = anchorID.flatMap { id -> CGRect? in
            guard let newIdx = currentCachedLayout?.indexByID[id], newIdx < currentFrames.count else { return nil }
            return currentFrames[newIdx]
        }
        let targetScroll = NativeGridScrollMath.modeSwitchScroll(
            oldAnchorFrame: oldAnchorFrame,
            newAnchorFrame: newAnchorFrame,
            oldScrollY: oldScroll,
            newTotalHeight: currentCachedLayout?.result.totalHeight ?? 0,
            padY: padY,
            viewportHeight: viewH
        )
        let actualNewScroll = scrollImmediately(toY: targetScroll, clearResizeAnchor: true)

        let newVisibleRect = CGRect(x: 0, y: max(0, actualNewScroll - padY), width: width, height: viewH)
        var gliding: [(tile: NativeGridTileLayer, oldFrameInDoc: CGRect, newFrameInDoc: CGRect)] = []
        var incomingOnly: [NativeGridTileLayer] = []
        var survivingIDs = Set<String>()

        for (id, tile) in activeTiles where tile.frame.intersects(newVisibleRect) {
            if let oldF = oldFramesByID[id] {
                let visualOldInNewDoc = oldF.offsetBy(dx: 0, dy: actualNewScroll - oldScroll)
                gliding.append((tile, visualOldInNewDoc, tile.frame))
                survivingIDs.insert(id)
            } else {
                incomingOnly.append(tile)
            }
        }

        var outgoingGhosts: [(layer: CALayer, lease: MetalASTCDecoder.SurfaceLease?)] = []
        for (id, snap) in oldSnapshotsByID {
            if survivingIDs.contains(id) {
                snap.lease?.releaseAfterTransaction()
            } else {
                outgoingGhosts.append(snap)
            }
        }

        transitions.runModeGlide(
            outgoingGhosts: outgoingGhosts,
            glidingTiles: gliding,
            incomingOnlyTiles: incomingOnly,
            viewportSize: bounds.size
        )
        _ = oldMode
    }

    func crossfadeColumns(from oldCols: Int, to newCols: Int, change: () -> Void) {
        guard let library, oldCols != newCols else { change(); return }
        let items = library.filteredAssets
        guard !items.isEmpty else { change(); return }
        let drag = library.drag
        drag.recentSizeChangeUntil = ProcessInfo.processInfo.systemUptime + 1.0

        let width = max(100, bounds.width - NativeGridDocumentView.padX * 2)
        let padX = NativeGridDocumentView.padX
        let padY = NativeGridDocumentView.padY
        let rawScroll = Date() < drag.glideUntil ? drag.glideToY : clipView.bounds.origin.y
        let viewH = max(300, clipView.bounds.height > 50 ? clipView.bounds.height : bounds.height)
        let mode = library.viewMode

        let oldLayout = drag.resolveLayout(
            items: items, mode: mode, columns: oldCols, width: width, library: library, makeActive: false
        )
        let newLayout = drag.resolveLayout(
            items: items, mode: mode, columns: newCols, width: width, library: library, makeActive: false
        )

        let calc = NativeGridScrollMath.crossfadeAnchorAndScroll(
            oldFrames: oldLayout.result.frames,
            newFrames: newLayout.result.frames,
            oldScrollY: rawScroll,
            oldTotalHeight: oldLayout.result.totalHeight,
            newTotalHeight: newLayout.result.totalHeight,
            padY: padY,
            viewportHeight: viewH,
            mode: mode,
            oldColumns: oldCols,
            oldMasonryPlan: oldLayout.masonryPlan
        )
        let oldScroll = calc.oldScroll
        let plannedNewScroll = calc.newScroll

        let plan = CrossfadePlan.compute(
            old: oldLayout.result.frames,
            new: newLayout.result.frames,
            anchorIndex: calc.anchorIndex,
            oldScroll: oldScroll,
            newScroll: plannedNewScroll,
            padX: padX,
            padY: padY,
            viewportHeight: viewH
        )

        let reach = CrossfadePlan.ghostReach(scale: plan.scale, viewportHeight: viewH)
        let ghostLow = max(0, oldScroll - padY - reach)
        let ghostHigh = oldScroll - padY + viewH + reach
        var ghostSnaps: [(layer: CALayer, lease: MetalASTCDecoder.SurfaceLease?)] = []
        for (_, tile) in activeTiles {
            if tile.frame.maxY >= ghostLow && tile.frame.minY <= ghostHigh {
                let inVP = tile.frame.offsetBy(dx: padX, dy: padY - oldScroll)
                ghostSnaps.append(tile.makeGhostSnapshot(frameInViewport: inVP))
            }
        }

        if newCols <= 3 {
            let visBand = AssetGalleryLayout.indicesInBand(
                frames: newLayout.result.frames, mode: mode, columns: newCols, spacing: 14,
                masonryPlan: newLayout.masonryPlan, low: max(0, plannedNewScroll - padY), high: max(0, plannedNewScroll - padY) + viewH
            )
            ThumbnailCache.shared.prewarmVisibleLarge(items: visBand.prefix(24).map { items[$0] })
        }

        renderedColumns = newCols
        change()
        refreshLayoutAndTiles(animateReflow: false, forceRecompute: true)
        let actualNewScroll = scrollImmediately(toY: plannedNewScroll, clearResizeAnchor: true)
        drag.glideToY = actualNewScroll
        drag.glideUntil = Date().addingTimeInterval(0.45)

        // Recompute pivot against actual clamped scroll so bottom-edge crossfades never jump.
        let finalPlan = abs(actualNewScroll - plannedNewScroll) > 0.5
            ? CrossfadePlan.compute(
                old: oldLayout.result.frames,
                new: newLayout.result.frames,
                anchorIndex: calc.anchorIndex,
                oldScroll: oldScroll,
                newScroll: actualNewScroll,
                padX: padX,
                padY: padY,
                viewportHeight: viewH
            )
            : plan

        let contentPivot = CGPoint(x: finalPlan.pivot.x - padX, y: finalPlan.pivot.y + actualNewScroll - padY)
        transitions.runCrossfade(
            ghostSnapshots: ghostSnaps,
            plan: finalPlan,
            contentPivot: contentPivot,
            tilesContainerLayer: documentView.tilesContainerLayer,
            viewportSize: bounds.size
        )
    }

    /// Scrolls just enough to show a picture's whole card; returns target scroll Y if scrolled, or `nil`
    /// if the card is already fully in view (matches `GridScroller+Transitions.reveal` so opening HeroZoom
    /// never shifts the grid behind the photo).
    @discardableResult
    func reveal(id: String) -> CGFloat? {
        guard let idx = currentCachedLayout?.indexByID[id], idx < currentFrames.count else { return nil }
        let frame = currentFrames[idx]
        let viewH = clipView.bounds.height > 50 ? clipView.bounds.height : bounds.height
        let maxY = max(0, documentView.frame.height - clipView.bounds.height)
        guard let targetY = NativeGridScrollMath.revealTarget(
            cardFrame: frame,
            padY: NativeGridDocumentView.padY,
            currentScrollY: clipView.bounds.origin.y,
            viewportHeight: viewH,
            maxScrollY: maxY
        ) else {
            return nil
        }
        return scrollImmediately(toY: targetY, clearResizeAnchor: true)
    }

    func scrollSelectionIntoView() {
        // Use the active selection endpoint (`selectedAssetID`), never unordered `selectedAssetIDs.first`.
        guard let id = library?.selectedAssetID else { return }
        _ = reveal(id: id)
    }
}
