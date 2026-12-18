import SwiftUI

extension GridDragController {
    /// Pointer position (global), from where the tile was grabbed plus how far it has travelled.
    private var pointerGlobal: CGPoint {
        CGPoint(x: liftStartOrigin.x + grabPoint.x + dragDelta.width,
                y: liftStartOrigin.y + grabPoint.y + dragDelta.height)
    }

    private func startEdgeScrolling() {
        stopEdgeScrolling()
        guard let window = hostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        // One step per screen refresh, in step with the display (a plain timer drifts against the
        // refresh and judders). Common run-loop modes: the system drag runs its own tracking loop.
        let target = EdgeScrollLinkTarget { [weak self] dt in self?.edgeScrollTick(dt: dt) }
        let link = window.displayLink(target: target, selector: #selector(EdgeScrollLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        edgeLinkTarget = target
        edgeLink = link
    }

    func resumeEdgeScrollingIfNeeded() {
        guard edgeLink == nil, draggingID != nil, settleTarget == nil, !isOutsideWindow else { return }
        startEdgeScrolling()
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
        let oldOriginY = layoutOrigin.y
        scrollOffsetY = next
        scrollToY?(next)
        // Native NSScrollView updates `layoutOrigin` synchronously inside `scrollToY`; SwiftUI updates
        // it a frame later, so only compensate with `+ moved` when `layoutOrigin` hasn't moved yet.
        let pendingDelta = abs(layoutOrigin.y - oldOriginY) > 0.01 ? 0 : moved
        updateDrop(at: CGPoint(x: p.x - layoutOrigin.x, y: p.y - layoutOrigin.y + pendingDelta))
    }

    func beginDrag(
        itemID: String,
        draggedIDs: [String] = [],
        library: LibraryStore,
        image: NSImage?,
        grab: CGPoint
    ) {
        clearDropAbsorbGhost()
        hostWindow = library.hostWindow
        draggedAssetIDs = draggedIDs.isEmpty ? [itemID] : draggedIDs
        let items = library.filteredAssets
        let columns = library.renderedGridColumns
        let mode = library.viewMode
        let width = library.gridLayoutWidth
        let resolved = resolveLayout(
            items: items, mode: mode, columns: columns, width: width, library: library, makeActive: true
        )
        let inputs = layoutInputs(for: items, listVersion: library.listVersion)
        guard let idx = resolved.indexByID[itemID], idx < resolved.result.frames.count else { return }

        // Animate ONLY the selected cards intersecting the visible viewport (including partially
        // visible rows), with no artificial cap and no off-screen pull-in: the closest 4 fan out
        // visibly behind the lead card, and the remaining visible cards tuck cleanly under the deck.
        // Off-screen selected cards are blanked out via `hiddenIDs` without sorting or animating them.
        var companions: [LiftedCompanion] = []
        if draggedAssetIDs.count > 1 {
            let frames = resolved.result.frames
            let leadFrame = frames[idx]
            let leadCenter = CGPoint(x: leadFrame.midX, y: leadFrame.midY)
            var visibleCandidates: [(id: String, idx: Int, frame: CGRect, distSq: CGFloat)] = []
            if gridViewport != .zero {
                let selectedSet = Set(draggedAssetIDs)
                let localViewport = gridViewport.offsetBy(dx: -layoutOrigin.x, dy: -layoutOrigin.y)
                let bandIndices = AssetGalleryLayout.indicesInBand(
                    frames: frames,
                    mode: mode,
                    columns: columns,
                    spacing: 14,
                    masonryPlan: resolved.masonryPlan,
                    low: localViewport.minY,
                    high: localViewport.maxY
                )
                visibleCandidates.reserveCapacity(min(bandIndices.count, draggedAssetIDs.count))
                for cIdx in bandIndices where cIdx < inputs.ids.count && cIdx < frames.count {
                    let otherID = inputs.ids[cIdx]
                    guard otherID != itemID, selectedSet.contains(otherID) else { continue }
                    let cf = frames[cIdx]
                    guard cf.intersects(localViewport) else { continue }
                    let dx = cf.midX - leadCenter.x
                    let dy = cf.midY - leadCenter.y
                    visibleCandidates.append((otherID, cIdx, cf, dx * dx + dy * dy))
                }
            } else {
                // Viewport not yet measured (e.g. headless unit test): include selected items directly.
                for otherID in draggedAssetIDs where otherID != itemID {
                    guard let cIdx = resolved.indexByID[otherID], cIdx < frames.count else { continue }
                    let cf = frames[cIdx]
                    let dx = cf.midX - leadCenter.x
                    let dy = cf.midY - leadCenter.y
                    visibleCandidates.append((otherID, cIdx, cf, dx * dx + dy * dy))
                }
            }
            visibleCandidates.sort { $0.distSq < $1.distSq }
            let fanSlots: [(CGSize, Double)] = [
                (CGSize(width: -11, height: 6), -5.0),
                (CGSize(width: 11, height: 8), 4.5),
                (CGSize(width: -6, height: 13), -2.5),
                (CGSize(width: 7, height: 15), 3.0)
            ]
            companions.reserveCapacity(visibleCandidates.count)
            for (slotIdx, cand) in visibleCandidates.enumerated() {
                let isFanned = slotIdx < fanSlots.count
                let (offset, angle) = isFanned ? fanSlots[slotIdx] : (CGSize.zero, 0.0)
                companions.append(LiftedCompanion(
                    id: cand.id,
                    image: dragImage(for: items[cand.idx]),
                    homeLayoutFrame: cand.frame,
                    stackOffset: offset,
                    stackRotation: angle,
                    tucksUnderDeck: !isFanned
                ))
            }
        }
        liftedCompanions = companions
        companionSourceFrames = companions.map(\.homeLayoutFrame)
        leadWasSelected = library.selectedAssetIDs.contains(itemID)

        beginDragResolved(
            itemID: itemID,
            idx: idx,
            ids: inputs.ids,
            ratios: inputs.ratios,
            trueRatios: resolved.trueRatios,
            sizes: resolved.sizes,
            seeds: resolved.seeds,
            roles: resolved.roles,
            masonryPlan: resolved.masonryPlan,
            frames: resolved.result.frames,
            totalHeight: resolved.result.totalHeight,
            columns: columns,
            mode: mode,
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
        let sizes = mode.wholePictures ? items.map(\.pixelSize) : []
        let trueRatios = mode.wholePictures
            ? AssetGalleryLayout.trueRatios(pixelSizes: sizes, aspectRatios: ratios, count: items.count)
            : []
        let seeds = mode == .mosaic ? items.map(\.layoutSeed) : []
        let layout: AssetGalleryLayout.LayoutResult
        let masonryPlan: AssetGalleryLayout.MasonryResizePlan?
        if mode == .masonry {
            let built = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: width,
                columns: columns,
                spacing: 14,
                aspectRatios: ratios,
                columnHints: columnHints,
                count: items.count
            )
            layout = built.result
            masonryPlan = built.plan
        } else {
            layout = AssetGalleryLayout.computeFrames(
                containerWidth: width,
                columns: columns,
                spacing: 14,
                mode: mode,
                aspectRatios: ratios,
                pixelSizes: sizes,
                sizeSeeds: seeds,
                sizeRoles: sizeRoles,
                columnHints: columnHints,
                precomputedTrueRatios: trueRatios,
                count: items.count
            )
            masonryPlan = nil
        }
        guard let idx = ids.firstIndex(of: itemID), idx < layout.frames.count else { return }
        beginDragResolved(
            itemID: itemID,
            idx: idx,
            ids: ids,
            ratios: ratios,
            trueRatios: trueRatios,
            sizes: sizes,
            seeds: seeds,
            roles: sizeRoles,
            masonryPlan: masonryPlan,
            frames: layout.frames,
            totalHeight: layout.totalHeight,
            columns: columns,
            mode: mode,
            width: width,
            image: image,
            grab: grab
        )
    }

    private func beginDragResolved(
        itemID: String,
        idx: Int,
        ids: [String],
        ratios: [CGFloat],
        trueRatios: [CGFloat],
        sizes: [CGSize],
        seeds: [UInt64],
        roles: [Int],
        masonryPlan: AssetGalleryLayout.MasonryResizePlan?,
        frames: [CGRect],
        totalHeight: CGFloat,
        columns: Int,
        mode: GridViewMode,
        width: CGFloat,
        image: NSImage?,
        grab: CGPoint
    ) {
        draggingID = itemID
        hoveredID = nil
        hoveredStep = nil
        snapshotIDs = ids
        snapshotRatios = ratios
        snapshotTrueRatios = trueRatios
        snapshotSizes = sizes
        snapshotSeeds = seeds
        snapshotRoles = roles
        if mode == .masonry, let first = frames.first {
            let step = first.width + 14
            snapshotHints = frames.map { Int(($0.minX / step).rounded()) }
            snapshotMasonryPlan = masonryPlan
        } else {
            snapshotHints = []
            snapshotMasonryPlan = nil
        }
        snapshotFrames = frames
        snapshotMaxY = totalHeight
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
        settleStartOrigin = nil
        settleClip = nil
        isOutsideWindow = false
        liveSidebarProgress = 0
        liveVisualState = nil
        settleStartState = nil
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
        hiddenIDs = Set(draggedAssetIDs.isEmpty ? [itemID] : draggedAssetIDs)
        grabPoint = grab
        startEdgeScrolling()
    }

    /// Successful drop on the grid: the lifted tile flies into its new slot while the rest glide.
    /// Returns the visible IDs and target index to commit, or nil if there is nothing to move.
    /// The new order of the pictures on screen, and in Masonry every picture's column after the move
    /// (only the moved one changes).
    func commitDrop() -> (newOrder: [String], columns: [String: Int]?, columnCount: Int)? {
        guard !isMultiDrag else { return nil }
        guard let id = draggingID, let src = sourceIndex, let position = targetIndex else { return nil }
        guard let landing = landingFrame ?? computeLandingFrame(srcIdx: src, position: position, column: targetColumn) else {
            return nil
        }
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
        let landingInWindow = CGRect(
            x: layoutOrigin.x + landing.minX,
            y: layoutOrigin.y + landing.minY,
            width: landing.width,
            height: landing.height
        )
        settle(into: landing, clip: Self.settleClip(for: landingInWindow, viewport: gridViewport))
        return result
    }

    /// Called when a carried tile is dropped onto a Library folder or Favorites in the sidebar.
    func playDropAbsorb(_ ghost: DropAbsorbGhost) {
        dropAbsorbClearTask?.cancel()
        dropAbsorbGhost = ghost
        let ghostID = ghost.id
        let clearMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 140 : 200
        dropAbsorbClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(clearMs))
            guard !Task.isCancelled, let self, self.dropAbsorbGhost?.id == ghostID else { return }
            self.dropAbsorbGhost = nil
        }
    }

    func clearDropAbsorbGhost() {
        dropAbsorbClearTask?.cancel()
        dropAbsorbClearTask = nil
        if dropAbsorbGhost != nil {
            dropAbsorbGhost = nil
        }
    }

    func completeSidebarDrop() {
        didCommit = true
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            endDrag()
        }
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
        // Home in view: fly back whole (never cut off at the top bar or over the sidebar).
        // Home scrolled out of view: fly toward it and slide under the top/bottom edge of the grid,
        // like a picture being scrolled away, instead of drawing across the top bar.
        settle(into: src, clip: Self.settleClip(for: home, viewport: gridViewport))
    }

    static func settleClip(for targetInWindow: CGRect, viewport: CGRect) -> SettleClip {
        guard viewport != .zero else { return .none }
        return viewport.insetBy(dx: -2, dy: -2).contains(targetInWindow) ? .none : .gridTopAndBottom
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

    func finishSettleIfCurrent(token: UUID) {
        guard settleToken == token, draggingID != nil else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { endDrag() }
    }

    private func settle(into layoutFrame: CGRect, clip: SettleClip) {
        stopEdgeScrolling()
        let fallbackOrigin = CGPoint(
            x: liftStartOrigin.x + dragDelta.width,
            y: liftStartOrigin.y + dragDelta.height
        )
        let capturedStart = liveVisualState ?? DragVisualState(
            rect: CGRect(origin: fallbackOrigin, size: liftSize == .zero ? layoutFrame.size : liftSize),
            cornerRadius: StudioTheme.radiusCard,
            rotationDegrees: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 1.5,
            liftScale: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1.0 : 1.04,
            liftAnchor: liftGrabAnchor,
            shadowAlpha: 0.45,
            shadowRadius: 22,
            shadowY: 14,
            borderAlpha: 0.10,
            borderWidth: 1.0,
            sidebarProgress: liveSidebarProgress,
            fileProgress: 0,
            effectStrength: 1.0,
            tokenScale: SidebarDragGeometry.tokenMetrics(for: compactSize).scale
        )
        settleStartState = capturedStart
        settleStartOrigin = capturedStart.rect.origin
        sourceFrame = nil
        companionSourceFrames = []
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
        // `LiftedTile` observes `settleTarget != nil` and drives a single explicit `settleProgress`
        // (0 -> 1) inside `LiftedTileBody: Animatable` so position, size, tilt, scale, shadow, and
        // selection ring all converge onto the resting tile on the exact same frame.
        settleTarget = target
        let token = settleToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDuration) { [weak self] in
            self?.finishSettleIfCurrent(token: token)
        }
    }

    /// Where the dragged picture would land: its position in the order with it taken out (`targetIndex`),
    /// and in Masonry the column it joins (`targetColumn`).
    /// - Masonry: the column under the pointer; above the first card in it whose middle is below the
    ///   pointer. A gap between two cards means between those two; a card's top half means above it.
    /// - Mosaic and Uniform: the card under (or nearest) the pointer; its left half means before it.
    /// Before this, the nearest card's centre won and the picture took that card's place, so a drop
    /// clearly between two cards could land in the next column or on the far side of a card.
    /// Computes the exact landing frame for a drop once on `commitDrop()` instead of on every pointer move.
    private func computeLandingFrame(srcIdx: Int, position: Int, column: Int?) -> CGRect? {
        let count = snapshotFrames.count
        guard count > 1, position >= 0, position < count else { return nil }
        var order: [Int] = []
        order.reserveCapacity(count)
        for i in 0..<count where i != srcIdx { order.append(i) }
        order.insert(srcIdx, at: min(position, order.count))

        var hints: [Int] = []
        if !snapshotHints.isEmpty {
            hints = order.map { $0 == srcIdx ? (column ?? snapshotHints[srcIdx]) : snapshotHints[$0] }
        }
        let precomputedTrueRatios: [CGFloat]? = (snapshotMode.wholePictures && snapshotTrueRatios.count == order.count)
            ? order.map { snapshotTrueRatios[$0] }
            : nil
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
            precomputedTrueRatios: precomputedTrueRatios,
            count: order.count
        ).frames
        return position < newFrames.count ? newFrames[position] : nil
    }

    func updateDrop(at point: CGPoint) {
        guard !isMultiDrag else { return }
        let count = snapshotFrames.count
        guard settleTarget == nil, let srcIdx = sourceIndex, count > 1 else { return }

        @inline(__always) func otherOffset(_ idx: Int) -> Int { idx < srcIdx ? idx : idx - 1 }

        var position: Int          // index into `others` to insert before (count - 1 = at the end)
        var column: Int? = nil
        if snapshotMode == .masonry, snapshotHints.count == count {
            let colWidth = snapshotFrames[srcIdx].width
            let step = colWidth + 14
            let col = min(max(0, Int(((point.x + 7) / step).rounded(.down))), max(0, snapshotColumns - 1))
            column = col
            let activePlan: AssetGalleryLayout.MasonryResizePlan? = {
                if let p = snapshotMasonryPlan, p.columns == snapshotColumns, p.slots.count == count {
                    return p
                }
                if let p = cachedLayout?.masonryPlan,
                   cachedLayout?.key.mode == .masonry,
                   p.columns == snapshotColumns,
                   p.slots.count == count {
                    return p
                }
                return nil
            }()
            if let plan = activePlan, col < plan.columnIndices.count {
                let colList = plan.columnIndices[col]
                // Binary search first item in `col` whose midY > point.y (strictly increasing in colList).
                var lo = 0, hi = colList.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if snapshotFrames[colList[mid]].midY <= point.y {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                var belowIdx = lo
                if belowIdx < colList.count && colList[belowIdx] == srcIdx {
                    belowIdx += 1
                }
                if belowIdx < colList.count {
                    position = otherOffset(colList[belowIdx])
                } else {
                    var lastIdx: Int? = nil
                    var k = colList.count - 1
                    while k >= 0 {
                        if colList[k] != srcIdx {
                            lastIdx = colList[k]
                            break
                        }
                        k -= 1
                    }
                    if let last = lastIdx {
                        position = otherOffset(last) + 1
                    } else {
                        // Empty column (or only held srcIdx): after the last picture above pointer anywhere.
                        var maxAboveIdx = -1
                        for cList in plan.columnIndices where !cList.isEmpty {
                            var cLo = 0, cHi = cList.count
                            while cLo < cHi {
                                let cMid = (cLo + cHi) >> 1
                                if snapshotFrames[cList[cMid]].minY <= point.y {
                                    cLo = cMid + 1
                                } else {
                                    cHi = cMid
                                }
                            }
                            var cIdx = cLo - 1
                            if cIdx >= 0 && cList[cIdx] == srcIdx {
                                cIdx -= 1
                            }
                            if cIdx >= 0 && cList[cIdx] > maxAboveIdx {
                                maxAboveIdx = cList[cIdx]
                            }
                        }
                        position = (maxAboveIdx >= 0 ? otherOffset(maxAboveIdx) : -1) + 1
                    }
                }
            } else {
                var firstBelow: Int? = nil
                var lastInCol: Int? = nil
                var lastAboveAny: Int? = nil
                for i in 0..<count where i != srcIdx {
                    let f = snapshotFrames[i]
                    if snapshotHints[i] == col {
                        if firstBelow == nil && f.midY > point.y {
                            firstBelow = otherOffset(i)
                            break
                        }
                        lastInCol = otherOffset(i)
                    }
                    if f.minY <= point.y {
                        lastAboveAny = otherOffset(i)
                    }
                }
                if let below = firstBelow {
                    position = below
                } else if let last = lastInCol {
                    position = last + 1
                } else {
                    // Empty column: after the last picture that sits above the pointer anywhere.
                    position = (lastAboveAny ?? -1) + 1
                }
            }
        } else {
            if point.y > snapshotMaxY {
                position = count - 1
            } else {
                var hit = -1
                var bestDistSq = CGFloat.greatestFiniteMagnitude
                let candidates = AssetGalleryLayout.indicesInBand(
                    frames: snapshotFrames,
                    mode: snapshotMode,
                    columns: snapshotColumns,
                    spacing: 14,
                    masonryPlan: nil,
                    low: point.y - 400,
                    high: point.y + 400
                )
                for i in candidates where i != srcIdx {
                    let f = snapshotFrames[i]
                    if f.contains(point) {
                        hit = i
                        break
                    }
                    let dx = f.midX - point.x
                    let dy = f.midY - point.y
                    let distSq = dx * dx + dy * dy
                    if distSq < bestDistSq {
                        bestDistSq = distSq
                        hit = i
                    }
                }
                if hit < 0 {
                    for i in 0..<count where i != srcIdx {
                        let f = snapshotFrames[i]
                        if f.contains(point) {
                            hit = i
                            break
                        }
                        let dx = f.midX - point.x
                        let dy = f.midY - point.y
                        let distSq = dx * dx + dy * dy
                        if distSq < bestDistSq {
                            bestDistSq = distSq
                            hit = i
                        }
                    }
                }
                guard hit >= 0 else { return }
                let hitPos = otherOffset(hit)
                position = point.x < snapshotFrames[hit].midX ? hitPos : hitPos + 1
            }
        }

        let unchanged = (position == srcIdx) && (column == nil || column == snapshotHints[srcIdx])
        if unchanged {
            targetIndex = nil
            targetColumn = nil
            landingFrame = nil
            return
        }
        if targetIndex == position, targetColumn == column { return }
        targetIndex = position
        targetColumn = column
        landingFrame = nil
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
        hiddenIDs = []
        liftedCompanions = []
        companionSourceFrames = []
        liftImage = nil
        settleTarget = nil
        settleStartOrigin = nil
        settleClip = nil
        isOutsideWindow = false
        liveSidebarProgress = 0
        liveVisualState = nil
        settleStartState = nil
        leadWasSelected = false
        dragDelta = .zero
        draggingID = nil
        draggedAssetIDs = []
        sourceFrame = nil
        targetIndex = nil
        targetColumn = nil
        landingFrame = nil
        sourceIndex = nil
        snapshotIDs = []
        snapshotRatios = []
        snapshotTrueRatios = []
        snapshotSizes = []
        snapshotSeeds = []
        snapshotRoles = []
        snapshotHints = []
        snapshotMasonryPlan = nil
        snapshotFrames = []
        snapshotMaxY = 0
    }
}

/// Bridges a display link (which needs an Objective-C target) to the drag controller.
@MainActor
final class EdgeScrollLinkTarget: NSObject {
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
