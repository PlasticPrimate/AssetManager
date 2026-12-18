import SwiftUI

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
    /// Precomputed Mosaic slice-tree sections & prefix height terms for O(1)/O(visible) Mosaic resizes.
    var mosaicPlan: MosaicResizePlan? = nil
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
        /// Ordered item indices per column (strictly increasing in Y within each column),
        /// enabling exact O(log(N/cols)) hit-testing and band queries even with uneven remembered columns.
        let columnIndices: [[Int]]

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

        /// Queries each Masonry column independently via binary search so uneven remembered columns
        /// (not globally Y-sorted by index) always return the exact overlapping indices at `containerWidth`.
        func indicesInBand(low: CGFloat, high: CGFloat, containerWidth: CGFloat) -> [Int] {
            guard !slots.isEmpty, high >= low, containerWidth.isFinite, containerWidth > 0 else { return [] }
            let cw = colWidth(for: containerWidth)
            var out: [Int] = []
            out.reserveCapacity(128)
            for colList in columnIndices where !colList.isEmpty {
                var lo = 0, hi = colList.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    let s = slots[colList[mid]]
                    let maxY = cw * (s.invSumAbove + s.invRatio) + spacing * CGFloat(s.countAbove)
                    if maxY < low { lo = mid + 1 } else { hi = mid }
                }
                var pos = lo
                while pos < colList.count {
                    let idx = colList[pos]
                    let s = slots[idx]
                    let minY = cw * s.invSumAbove + spacing * CGFloat(s.countAbove)
                    if minY > high { break }
                    out.append(idx)
                    pos += 1
                }
            }
            out.sort()
            return out
        }
    }

    /// Returns all item indices whose frame overlaps `[low, high]` (sorted ascending) in O(1)/O(log N)
    /// across all 4 layout modes, matching a brute-force `f.maxY >= low && f.minY <= high` scan exactly.
    static func indicesInBand(
        frames: [CGRect],
        mode: GridViewMode,
        columns: Int,
        spacing: CGFloat = 14,
        masonryPlan: MasonryResizePlan? = nil,
        low: CGFloat,
        high: CGFloat
    ) -> [Int] {
        let count = frames.count
        guard count > 0, high >= low else { return [] }
        let colCount = max(1, columns)

        if mode == .uniform, let first = frames.first, first.height > 0 {
            let stepY = first.height + spacing
            let firstRow = max(0, Int(floor((low - first.height) / max(1, stepY))))
            let lastRow = max(firstRow, Int(floor(high / max(1, stepY))))
            let start = min(count, firstRow * colCount)
            let end = min(count, (lastRow + 1) * colCount)
            var out: [Int] = []
            out.reserveCapacity(max(0, end - start))
            for i in start..<end {
                let f = frames[i]
                if f.maxY >= low && f.minY <= high { out.append(i) }
            }
            return out
        }

        if mode == .masonry, let plan = masonryPlan, plan.slots.count == count {
            var out: [Int] = []
            out.reserveCapacity(128)
            for colList in plan.columnIndices where !colList.isEmpty {
                // Binary search first item in this column with maxY >= low.
                var lo = 0, hi = colList.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if frames[colList[mid]].maxY < low { lo = mid + 1 } else { hi = mid }
                }
                var k = lo
                while k < colList.count {
                    let idx = colList[k]
                    let f = frames[idx]
                    if f.minY > high { break }
                    if f.maxY >= low { out.append(idx) }
                    k += 1
                }
            }
            out.sort()
            return out
        }

        if mode == .justified || mode == .mosaic {
            // Justified rows are strictly non-decreasing in Y; Mosaic sections (<=12 items) are strictly
            // non-decreasing in Y across sections, so a ±16 slack around the binary-search bounds covers
            // every overlapping item.
            var lo = 0, hi = count - 1
            while lo < hi {
                let mid = (lo + hi) >> 1
                if frames[mid].maxY < low { lo = mid + 1 } else { hi = mid }
            }
            let topIdx = lo
            lo = topIdx; hi = count - 1
            while lo < hi {
                let mid = (lo + hi + 1) >> 1
                if frames[mid].minY > high { hi = mid - 1 } else { lo = mid }
            }
            let botIdx = lo
            let slack = mode == .mosaic ? 16 : 0
            let scanStart = max(0, topIdx - slack)
            let scanEnd = min(count - 1, botIdx + slack)
            var out: [Int] = []
            out.reserveCapacity(max(0, scanEnd - scanStart + 1))
            for i in scanStart...scanEnd {
                let f = frames[i]
                if f.maxY >= low && f.minY <= high { out.append(i) }
            }
            return out
        }

        // Fallback (e.g. Masonry without a MasonryResizePlan).
        var out: [Int] = []
        out.reserveCapacity(128)
        for i in 0..<count {
            let f = frames[i]
            if f.maxY >= low && f.minY <= high { out.append(i) }
        }
        return out
    }

    /// Returns the index of the frame containing `point` in O(1)/O(log N) across all 4 layout modes.
    static func hitTestFrame(
        at point: CGPoint,
        frames: [CGRect],
        mode: GridViewMode,
        columns: Int,
        spacing: CGFloat = 14,
        masonryPlan: MasonryResizePlan? = nil,
        hintIndex: Int? = nil
    ) -> Int? {
        let count = frames.count
        guard count > 0, point.x >= 0, point.y >= 0 else { return nil }
        @inline(__always) func contains(_ f: CGRect, _ pt: CGPoint) -> Bool {
            pt.y >= f.minY && pt.y <= f.maxY && pt.x >= f.minX && pt.x <= f.maxX
        }
        if let hint = hintIndex, hint >= 0, hint < count, contains(frames[hint], point) {
            return hint
        }
        let colCount = max(1, columns)

        if mode == .uniform, let first = frames.first, first.width > 0, first.height > 0 {
            let stepX = first.width + spacing
            let stepY = first.height + spacing
            let col = Int(floor(point.x / stepX))
            let row = Int(floor(point.y / stepY))
            guard col >= 0, col < colCount, row >= 0 else { return nil }
            let idx = row * colCount + col
            return (idx < count && contains(frames[idx], point)) ? idx : nil
        }

        if mode == .masonry, let plan = masonryPlan, plan.slots.count == count,
           let first = frames.first, first.width > 0 {
            let stepX = first.width + spacing
            let col = Int(floor(point.x / stepX))
            guard col >= 0, col < plan.columnIndices.count else { return nil }
            let colList = plan.columnIndices[col]
            guard !colList.isEmpty else { return nil }
            var lo = 0, hi = colList.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if frames[colList[mid]].maxY < point.y { lo = mid + 1 } else { hi = mid }
            }
            if lo < colList.count {
                let idx = colList[lo]
                if contains(frames[idx], point) { return idx }
            }
            return nil
        }

        if mode == .justified || mode == .mosaic {
            var lo = 0, hi = count - 1
            while lo < hi {
                let mid = (lo + hi) >> 1
                if frames[mid].maxY < point.y { lo = mid + 1 } else { hi = mid }
            }
            let topIdx = lo
            lo = topIdx; hi = count - 1
            while lo < hi {
                let mid = (lo + hi + 1) >> 1
                if frames[mid].minY > point.y { hi = mid - 1 } else { lo = mid }
            }
            let botIdx = lo
            let slack = mode == .mosaic ? 16 : 0
            let scanStart = max(0, topIdx - slack)
            let scanEnd = min(count - 1, botIdx + slack)
            for i in scanStart...scanEnd {
                if contains(frames[i], point) { return i }
            }
            return nil
        }

        for i in 0..<count {
            if contains(frames[i], point) { return i }
        }
        return nil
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
        mosaicPlan: MosaicResizePlan? = nil,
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
            let indices = plan.indicesInBand(low: liveTop, high: liveBot, containerWidth: liveWidth)
            if !indices.isEmpty {
                var minSettled = CGFloat.infinity
                var maxSettled: CGFloat = 0
                for k in indices where k >= 0 && k < count {
                    let sf = settledFrames[k]
                    if sf.minY < minSettled { minSettled = sf.minY }
                    if sf.maxY > maxSettled { maxSettled = sf.maxY }
                }
                if minSettled.isFinite && maxSettled >= minSettled {
                    return (minSettled, maxSettled)
                }
            }
            // If viewport is past the bottom of all columns, clamp to the bottom-most settled range.
            let last = settledFrames[count - 1]
            return (last.minY, last.maxY)
        }
        if mode == .mosaic, let plan = mosaicPlan, plan.itemCount == count, liveWidth.isFinite, liveWidth > 40 {
            let indices = plan.indicesInBand(low: liveTop, high: liveBot, containerWidth: liveWidth)
            if !indices.isEmpty {
                var minSettled = CGFloat.infinity
                var maxSettled: CGFloat = 0
                for k in indices where k >= 0 && k < count {
                    let sf = settledFrames[k]
                    if sf.minY < minSettled { minSettled = sf.minY }
                    if sf.maxY > maxSettled { maxSettled = sf.maxY }
                }
                if minSettled.isFinite && maxSettled >= minSettled {
                    return (minSettled, maxSettled)
                }
            }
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

    /// Resize-safe visible band in settled coordinates. During a rapid window resize, SwiftUI can
    /// deliver `contentSize` and `contentOffset` on separate passes; computing the expected live
    /// offset for the active `resizeAnchor` at the *same* `liveWidth` keeps the anchored cards
    /// mounted regardless of pass order (eliminating transient blank-canvas flashes).
    static func resizeSafeSettledBand(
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
        mosaicPlan: MosaicResizePlan? = nil,
        liveFrames: [CGRect]?,
        anchorIndex: Int?,
        anchorRatio: CGFloat
    ) -> (visTop: CGFloat, visBot: CGFloat) {
        let pad: CGFloat = 20
        let viewH = max(300, viewportHeight)
        let count = settledFrames.count
        if let idx = anchorIndex, idx >= 0, idx < count, settledHeight > 0 {
            let liveAnchorFrame: CGRect? = {
                if mode == .uniform, liveWidth.isFinite, liveWidth > 40 {
                    return uniformFrame(at: idx, containerWidth: liveWidth, columns: columns, spacing: spacing)
                }
                if mode == .masonry, let plan = masonryPlan, idx < plan.slots.count, liveWidth.isFinite, liveWidth > 40 {
                    return plan.frame(at: idx, containerWidth: liveWidth)
                }
                if mode == .mosaic, let plan = mosaicPlan, idx < plan.itemCount, liveWidth.isFinite, liveWidth > 40 {
                    return plan.frame(at: idx, containerWidth: liveWidth)
                }
                if let liveFrames, idx < liveFrames.count {
                    return liveFrames[idx]
                }
                return nil
            }()
            if let lf = liveAnchorFrame {
                let rawExpected = lf.minY + anchorRatio * lf.height + pad
                let maxScroll = max(0, liveHeight - viewH)
                let expectedOffsetY = min(max(0, rawExpected), maxScroll)
                return settledVisibleBand(
                    liveOffsetY: expectedOffsetY,
                    viewportHeight: viewH,
                    liveWidth: liveWidth,
                    liveHeight: liveHeight,
                    settledFrames: settledFrames,
                    settledHeight: settledHeight,
                    mode: mode,
                    columns: columns,
                    spacing: spacing,
                    masonryPlan: masonryPlan,
                    mosaicPlan: mosaicPlan,
                    liveFrames: liveFrames
                )
            }
            // Fallback (e.g. Mosaic/Justified before liveFrames is cached at this width):
            // anchor directly on the card's known settled frame so it can never be unmounted.
            let sf = settledFrames[idx]
            let anchorTop = max(0, sf.minY + anchorRatio * sf.height)
            let span = viewH * max(1, settledHeight / max(1, liveHeight))
            return (anchorTop, anchorTop + span)
        }
        return settledVisibleBand(
            liveOffsetY: liveOffsetY,
            viewportHeight: viewH,
            liveWidth: liveWidth,
            liveHeight: liveHeight,
            settledFrames: settledFrames,
            settledHeight: settledHeight,
            mode: mode,
            columns: columns,
            spacing: spacing,
            masonryPlan: masonryPlan,
            mosaicPlan: mosaicPlan,
            liveFrames: liveFrames
        )
    }

    /// Computes the settled Y band `[low, high]` of cards `GridContent` must build.
    /// Avoids linear `settledHeight / window.basis` drift when `previewLayoutWidth` settles after a
    /// resize by switching immediately to the exact `visBand`, and guarantees any active resize
    /// anchor stays mounted so the canvas can never briefly go blank.
    static func effectiveBuildRange(
        window: GridWindow,
        settledHeight: CGFloat,
        visBand: (visTop: CGFloat, visBot: CGFloat),
        anchorSettledFrame: CGRect?,
        viewportHeight: CGFloat
    ) -> (low: CGFloat, high: CGFloat) {
        let visH = max(300, max(viewportHeight, visBand.visBot - visBand.visTop))
        var low: CGFloat
        var high: CGFloat
        if window.basis > 0 && abs(window.basis - settledHeight) >= 1 {
            low = max(0, visBand.visTop - min(visH * 0.45, 650))
            high = visBand.visBot + min(visH * 0.75, 1000)
        } else {
            low = window.low
            high = window.high
        }
        if let anchor = anchorSettledFrame {
            let anchorLow = max(0, anchor.minY - min(visH * 0.45, 650))
            let anchorHigh = anchor.maxY + visH + min(visH * 0.75, 1000)
            // Keep anchor coverage bounded to the active band (never span a huge gap).
            if anchorHigh < low || anchorLow > high {
                low = anchorLow
                high = anchorHigh
            } else {
                low = min(low, anchorLow)
                high = max(high, anchorHigh)
            }
        }
        // Never let a stale deep scroll offset from a taller previous folder push `low` past the bottom
        // of a short folder (e.g. switching from scrolled All Assets into 1-item Favorites).
        if settledHeight > 0 {
            low = min(low, max(0, settledHeight - visH))
            high = max(high, min(settledHeight, low + visH))
        }
        return (low, high)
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
                MasonryResizePlan(
                    columns: colCount, spacing: spacing, slots: [],
                    colTotalInvSum: [], colTotalCount: [], columnIndices: []
                )
            )
        }
        let colWidth = max(40, (containerWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        var frames: [CGRect] = []
        frames.reserveCapacity(count)
        var slots: [MasonryResizePlan.Slot] = []
        slots.reserveCapacity(count)
        var colInvSum = Array(repeating: CGFloat(0), count: colCount)
        var colCountSoFar = Array(repeating: 0, count: colCount)
        var columnIndices = Array(repeating: [Int](), count: colCount)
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
            columnIndices[col].append(idx)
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
            colTotalInvSum: colInvSum, colTotalCount: colCountSoFar,
            columnIndices: columnIndices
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
        precomputedTileRoles: [Int]? = nil,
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
                precomputedTrueRatios: precomputedTrueRatios, precomputedTileRoles: precomputedTileRoles,
                count: count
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
                precomputedTrueRatios: precomputedTrueRatios, precomputedTileRoles: precomputedTileRoles,
                count: count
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
        if mode == .mosaic, let plan = mosaicPlan, plan.itemCount == count {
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
        if mode == .mosaic, bounds.width.isFinite, let plan = mosaicPlan, plan.itemCount == count {
            let indices: [Int] = builtIndices ?? Array(0..<count)
            let placed = plan.framesForIndices(indices, containerWidth: bounds.width)
            for (k, subview) in subviews.enumerated() {
                let idx = builtIndices.map { k < $0.count ? $0[k] : -1 } ?? k
                guard let f = placed[idx] else { continue }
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
