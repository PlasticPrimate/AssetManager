import Foundation

/// Justified and Mosaic: every picture whole at its true shape. See ARCHITECTURE "Justified" and "Mosaic".
extension AssetGalleryLayout {

    // MARK: Size targets

    /// How wide a square version of each picture should be. Pictures go in groups of 6–8 (in order), and
    /// each group gets a hierarchy: its sharpest picture is the big one (1.9 columns), the next two are
    /// medium (1.05) and the rest small (0.62), so every area mixes one focus with supporting pictures,
    /// like a magazine page. Ties (same camera) are settled by each picture's fixed seed (date added and
    /// file size), so a rename never changes its role. A group of low-resolution pictures (icons) gets no
    /// big one, so nothing is blown up past its pixels.
    /// Tried first: sizing by pixel size alone (about 3× range) left runs of similar cards; nudging each
    /// picture a step up or down (v0.5.112) made lots of big cards that still looked alike.
    static func targetSides(
        pixelSizes: [CGSize], seeds: [UInt64] = [], roles overrides: [Int] = [],
        precomputedTileRoles: [Int]? = nil, count: Int, unit: CGFloat
    ) -> [CGFloat] {
        let roleSides: [CGFloat] = [0.62, 1.05, 1.9]
        let resolvedRoles = (precomputedTileRoles?.count == count)
            ? precomputedTileRoles!
            : mosaicRoles(pixelSizes: pixelSizes, seeds: seeds, overrides: overrides, count: count)
        return resolvedRoles.map { unit * roleSides[$0] }
    }

    /// Each picture's Mosaic role: 0 small, 1 medium, 2 big. `overrides` holds the sizes chosen with the
    /// card's − and + buttons (-1 = automatic). A chosen big takes the group's big spot and a chosen
    /// medium one of its two medium spots; the automatic pictures share what's left.
    static func mosaicRoles(pixelSizes: [CGSize], seeds: [UInt64] = [], overrides: [Int] = [], count: Int) -> [Int] {
        var logs = [CGFloat?](repeating: nil, count: count)
        for i in 0..<min(count, pixelSizes.count) where pixelSizes[i].width > 0 && pixelSizes[i].height > 0 {
            logs[i] = log(sqrt(pixelSizes[i].width * pixelSizes[i].height))
        }
        let known = logs.compactMap { $0 }.sorted()
        let lo: CGFloat = known.isEmpty ? 0 : known[Int(Double(known.count - 1) * 0.05)]
        let hi: CGFloat = known.isEmpty ? 0 : known[Int(Double(known.count - 1) * 0.95)]
        let sharpness: [CGFloat] = logs.map { l in
            guard let l, hi - lo > 0.01 else { return 0.5 }
            return min(max((l - lo) / (hi - lo), 0), 1)
        }
        func seed(_ i: Int) -> UInt64 { i < seeds.count ? seeds[i] : UInt64(i) &* 0x9E37_79B9_7F4A_7C15 }
        func chosen(_ i: Int) -> Int? {
            guard i < overrides.count, (0...2).contains(overrides[i]) else { return nil }
            return overrides[i]
        }
        var roles = [Int](repeating: 0, count: count)
        let lengths = [7, 6, 8]
        var start = 0, group = 0
        while start < count {
            let end = min(count, start + lengths[group % lengths.count])
            group += 1
            var bigFree = true
            var mediumFree = 2
            for i in start..<end {
                guard let role = chosen(i) else { continue }
                roles[i] = role
                if role == 2 { bigFree = false }
                if role == 1 { mediumFree -= 1 }
            }
            let ranked = (start..<end).filter { chosen($0) == nil }.sorted { a, b in
                // Quantize sharpness into discrete 0.05 bands so `<` is a strict weak ordering
                // (comparing `abs(a - b) > 0.05` violates transitivity in Swift's sort).
                let ba = Int((sharpness[a] * 20).rounded())
                let bb = Int((sharpness[b] * 20).rounded())
                if ba != bb { return ba > bb }
                let sa = seed(a) >> 21, sb = seed(b) >> 21
                if sa != sb { return sa > sb }
                return a < b
            }
            for i in ranked {
                if bigFree, sharpness[i] >= 0.25 {
                    roles[i] = 2
                    bigFree = false
                } else if mediumFree > 0 {
                    roles[i] = 1
                    mediumFree -= 1
                } else {
                    roles[i] = 0
                }
                // Only the sharpest automatic picture may take the big spot.
                bigFree = false
            }
            start = end
        }
        return roles
    }

    /// The picture's true shape (width ÷ height), kept within reason so a panorama stays usable.
    static func trueRatios(pixelSizes: [CGSize], aspectRatios: [CGFloat], count: Int) -> [CGFloat] {
        (0..<count).map { i in
            let s = i < pixelSizes.count ? pixelSizes[i] : .zero
            if s.width.isFinite, s.height.isFinite, s.width > 0, s.height > 0 {
                return min(max(s.width / s.height, 0.25), 4)
            }
            let r = i < aspectRatios.count ? aspectRatios[i] : 1
            return (r.isFinite && r > 0) ? min(max(r, 0.25), 4) : 1
        }
    }

    // MARK: Justified (rows)

    /// Justified (Flickr, Google Photos): rows that fill the width exactly, every picture whole, all
    /// pictures in a row the same height. Pictures join a row until its height comes closest to the
    /// target (a bit under a column's width, so the size slider still works); the last row keeps the
    /// target height instead of stretching. Order reads like text.
    static func justifiedFrames(
        containerWidth: CGFloat,
        unit: CGFloat,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        precomputedTrueRatios: [CGFloat]? = nil,
        count: Int
    ) -> LayoutResult {
        let ratios = (precomputedTrueRatios?.count == count)
            ? precomputedTrueRatios!
            : trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
        let target = unit * 0.85
        var frames = [CGRect](repeating: .zero, count: count)
        var y: CGFloat = 0
        var start = 0
        while start < count {
            var end = start
            var sum: CGFloat = 0
            var height = CGFloat.infinity
            while end < count {
                let n = CGFloat(end - start + 1)
                let availW = containerWidth - (n - 1) * spacing
                let h = availW / max(0.01, sum + ratios[end])
                if end > start, (!h.isFinite || h <= 0 || abs(h - target) > abs(height - target)) { break }
                sum += ratios[end]
                height = h
                end += 1
            }
            if !height.isFinite || height <= 0 { height = max(1, target) }
            if end >= count, height > target { height = max(1, target) }
            var x: CGFloat = 0
            for i in start..<end {
                let w = height * ratios[i]
                frames[i] = CGRect(x: x, y: y, width: w, height: height)
                x += w + spacing
            }
            y += height + spacing
            start = end
        }
        return LayoutResult(frames: frames, totalHeight: max(0, y - spacing))
    }

    // MARK: Mosaic (slicing tree)

    /// Precomputed Mosaic slice-tree sections and prefix height terms (`H = a·W + b`), so live window
    /// resizes compute total height in O(1), visible indices in O(log S + visible), and card frames
    /// only for the ~8–20 visible sections with zero O(N) `[CGRect]` allocation.
    struct MosaicResizePlan: Sendable {
        private struct SectionTerm: Sendable {
            let a: CGFloat
            let b: CGFloat
        }

        let itemCount: Int
        let spacing: CGFloat
        private let sections: [SliceTree]
        private let trueRatios: [CGFloat]
        private let sectionTerms: [SectionTerm]
        private let prefixA: [CGFloat]
        private let prefixB: [CGFloat]
        private let sectionOfItem: [Int]
        /// Minimum container width at which every section satisfies `a·W + b >= 1`, making the O(1)
        /// prefix-sum formula exact against `SliceTree.place`'s `max(1, rawTotal)` clamp.
        private let minLinearWidth: CGFloat

        init(sections: [SliceTree], trueRatios: [CGFloat], spacing: CGFloat, itemCount: Int) {
            self.itemCount = itemCount
            self.spacing = spacing
            self.sections = sections
            self.trueRatios = trueRatios
            let sectionCount = sections.count
            var terms: [SectionTerm] = []
            terms.reserveCapacity(sectionCount)
            var pA = [CGFloat](repeating: 0, count: sectionCount + 1)
            var pB = [CGFloat](repeating: 0, count: sectionCount + 1)
            var itemToSection = [Int](repeating: -1, count: max(0, itemCount))
            var termsBuf: [(a: CGFloat, b: CGFloat)] = []
            termsBuf.reserveCapacity(32)
            var minLinW: CGFloat = 1

            for (s, tree) in sections.enumerated() {
                let rt = SliceTree.rootTerms(
                    nodes: tree.nodes, root: tree.root,
                    ratios: trueRatios, spacing: spacing, termsBuf: &termsBuf
                )
                let a = (rt.a.isFinite && rt.a > 0) ? rt.a : 1
                let b = rt.b.isFinite ? rt.b : 0
                terms.append(SectionTerm(a: a, b: b))
                pA[s + 1] = pA[s] + a
                pB[s + 1] = pB[s] + b
                let thresholdW = (1 - b) / max(1e-6, a)
                if thresholdW.isFinite && thresholdW > minLinW {
                    minLinW = thresholdW
                }
                let lo = max(0, tree.range.lowerBound)
                let hi = min(itemCount, tree.range.upperBound)
                if lo < hi {
                    for i in lo..<hi {
                        itemToSection[i] = s
                    }
                }
            }

            self.sectionTerms = terms
            self.prefixA = pA
            self.prefixB = pB
            self.sectionOfItem = itemToSection
            self.minLinearWidth = minLinW
        }

        @inline(__always)
        private func sectionHeight(_ s: Int, safeWidth: CGFloat) -> CGFloat {
            let t = sectionTerms[s]
            let raw = t.a * safeWidth + t.b
            return max(1, raw.isFinite ? raw : 1)
        }

        @inline(__always)
        private func sectionTopY(_ s: Int, safeWidth: CGFloat) -> CGFloat {
            guard s > 0 else { return 0 }
            if safeWidth >= minLinearWidth {
                return max(0, prefixA[s] * safeWidth + prefixB[s] + CGFloat(s) * spacing)
            }
            var y: CGFloat = 0
            for i in 0..<s {
                y += sectionHeight(i, safeWidth: safeWidth) + spacing
            }
            return y
        }

        func totalHeight(for containerWidth: CGFloat) -> CGFloat {
            guard itemCount > 0, !sections.isEmpty, containerWidth.isFinite, containerWidth > 0 else { return 0 }
            let safeW = max(1, containerWidth)
            let count = sections.count
            if safeW >= minLinearWidth {
                return max(0, prefixA[count] * safeW + prefixB[count] + CGFloat(max(0, count - 1)) * spacing)
            }
            var y: CGFloat = 0
            for i in 0..<count {
                y += sectionHeight(i, safeWidth: safeW) + spacing
            }
            return max(0, y - spacing)
        }

        func frame(at index: Int, containerWidth: CGFloat) -> CGRect {
            guard index >= 0, index < sectionOfItem.count,
                  containerWidth.isFinite, containerWidth > 0 else { return .zero }
            let s = sectionOfItem[index]
            guard s >= 0, s < sections.count else { return .zero }
            let tree = sections[s]
            let safeW = max(1, containerWidth)
            let y = sectionTopY(s, safeWidth: safeW)
            let len = tree.range.count
            var sectionFrames = [CGRect](repeating: .zero, count: len)
            var termsBuf: [(a: CGFloat, b: CGFloat)] = []
            termsBuf.reserveCapacity(tree.nodes.count)
            tree.place(
                width: safeW, x: 0, y: y, ratios: trueRatios, spacing: spacing,
                into: &sectionFrames, offset: tree.range.lowerBound, termsBuf: &termsBuf
            )
            let slot = index - tree.range.lowerBound
            return (slot >= 0 && slot < sectionFrames.count) ? sectionFrames[slot] : .zero
        }

        func indicesInBand(low: CGFloat, high: CGFloat, containerWidth: CGFloat) -> [Int] {
            guard itemCount > 0, !sections.isEmpty, high >= low,
                  containerWidth.isFinite, containerWidth > 0 else { return [] }
            let safeW = max(1, containerWidth)
            let sCount = sections.count
            if safeW < minLinearWidth {
                var out: [Int] = []
                out.reserveCapacity(64)
                var y: CGFloat = 0
                for s in 0..<sCount {
                    let h = sectionHeight(s, safeWidth: safeW)
                    if y > high { break }
                    if y + h >= low {
                        out.append(contentsOf: sections[s].range)
                    }
                    y += h + spacing
                }
                return out
            }
            // Binary search for the first section whose bottom >= low.
            var lo = 0, hi = sCount
            while lo < hi {
                let mid = (lo + hi) >> 1
                let top = sectionTopY(mid, safeWidth: safeW)
                let bot = top + sectionHeight(mid, safeWidth: safeW)
                if bot < low {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            var out: [Int] = []
            out.reserveCapacity(96)
            var s = lo
            while s < sCount {
                let top = sectionTopY(s, safeWidth: safeW)
                if top > high { break }
                out.append(contentsOf: sections[s].range)
                s += 1
            }
            return out
        }

        func framesForIndices(_ indices: [Int], containerWidth: CGFloat) -> [Int: CGRect] {
            guard !indices.isEmpty, itemCount > 0, !sections.isEmpty,
                  containerWidth.isFinite, containerWidth > 0 else { return [:] }
            let safeW = max(1, containerWidth)
            var seenSections = Set<Int>()
            seenSections.reserveCapacity(min(indices.count, 32))
            var uniqueSections: [Int] = []
            uniqueSections.reserveCapacity(min(indices.count, 32))
            for idx in indices {
                guard idx >= 0, idx < sectionOfItem.count else { continue }
                let s = sectionOfItem[idx]
                if s >= 0, s < sections.count, seenSections.insert(s).inserted {
                    uniqueSections.append(s)
                }
            }
            guard !uniqueSections.isEmpty else { return [:] }

            var topYBySection: [Int: CGFloat]? = nil
            if safeW < minLinearWidth {
                let maxS = uniqueSections.max() ?? 0
                var map: [Int: CGFloat] = [:]
                map.reserveCapacity(uniqueSections.count)
                var y: CGFloat = 0
                for s in 0...maxS {
                    if seenSections.contains(s) { map[s] = y }
                    y += sectionHeight(s, safeWidth: safeW) + spacing
                }
                topYBySection = map
            }

            var out: [Int: CGRect] = [:]
            out.reserveCapacity(indices.count + 16)
            var termsBuf: [(a: CGFloat, b: CGFloat)] = []
            termsBuf.reserveCapacity(32)
            var sectionFrames = [CGRect](repeating: .zero, count: 16)
            for s in uniqueSections {
                let tree = sections[s]
                let len = tree.range.count
                if sectionFrames.count < len {
                    sectionFrames = [CGRect](repeating: .zero, count: len)
                }
                let y = topYBySection?[s] ?? sectionTopY(s, safeWidth: safeW)
                tree.place(
                    width: safeW, x: 0, y: y, ratios: trueRatios, spacing: spacing,
                    into: &sectionFrames, offset: tree.range.lowerBound, termsBuf: &termsBuf
                )
                for i in 0..<len {
                    out[tree.range.lowerBound + i] = sectionFrames[i]
                }
            }
            return out
        }
    }

    private static func resolveMosaicSections(
        containerWidth: CGFloat,
        columns: Int?,
        unit: CGFloat,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        sizeSeeds: [UInt64],
        sizeRoles: [Int],
        fastCacheKey: Int?,
        precomputedTrueRatios: [CGFloat]?,
        precomputedTileRoles: [Int]?,
        count: Int
    ) -> (sections: [SliceTree], ratios: [CGFloat]) {
        let ratios = (precomputedTrueRatios?.count == count)
            ? precomputedTrueRatios!
            : trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
        let key: Int
        if let fastCacheKey {
            key = fastCacheKey
        } else {
            // Choosing the cuts is the slow part, so it's remembered for this set of pictures and column
            // count; laying the cuts out at any width (e.g. while a pane slides) is quick.
            var hasher = Hasher()
            hasher.combine(count)
            let approxCols = containerWidth.isFinite && unit.isFinite && unit > 0
                ? Int(min(100, max(1, (containerWidth / unit).rounded())))
                : 4
            hasher.combine(columns ?? approxCols)
            for r in ratios {
                hasher.combine(r.isFinite ? Int(min(100_000, max(0, r * 1000))) : 1000)
            }
            for s in pixelSizes {
                hasher.combine(s.width.isFinite ? Int(min(100_000, max(0, s.width))) : 0)
                hasher.combine(s.height.isFinite ? Int(min(100_000, max(0, s.height))) : 0)
            }
            for s in sizeSeeds { hasher.combine(s) }
            for r in sizeRoles { hasher.combine(r) }
            key = hasher.finalize()
        }

        let sections: [SliceTree]
        if let cached = MosaicCache.shared.trees(for: key, itemCount: count) {
            sections = cached
        } else {
            let targets = targetSides(
                pixelSizes: pixelSizes, seeds: sizeSeeds, roles: sizeRoles,
                precomputedTileRoles: precomputedTileRoles, count: count, unit: unit
            )
            sections = chooseSections(
                ratios: ratios, targets: targets, width: containerWidth, unit: unit, spacing: spacing
            )
            MosaicCache.shared.store(sections, for: key, itemCount: count)
        }
        return (sections, ratios)
    }

    /// Computes both the full Mosaic layout at `containerWidth` and a width-independent `MosaicResizePlan`
    /// (exact counterpart to `computeMasonryWithPlan`) for O(1) live-resize height & O(visible) placement.
    static func computeMosaicWithPlan(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        sizeSeeds: [UInt64] = [],
        sizeRoles: [Int] = [],
        fastMosaicCacheKey: Int? = nil,
        precomputedTrueRatios: [CGFloat]? = nil,
        precomputedTileRoles: [Int]? = nil,
        count: Int
    ) -> (result: LayoutResult, plan: MosaicResizePlan) {
        guard count > 0 else {
            return (
                LayoutResult(frames: [], totalHeight: 0),
                MosaicResizePlan(sections: [], trueRatios: [], spacing: spacing, itemCount: 0)
            )
        }
        let safeWidth: CGFloat
        if !containerWidth.isFinite {
            safeWidth = 1000
        } else if containerWidth <= 0 {
            return (
                LayoutResult(frames: [], totalHeight: 0),
                MosaicResizePlan(sections: [], trueRatios: [], spacing: spacing, itemCount: 0)
            )
        } else {
            safeWidth = containerWidth
        }
        let colCount = max(1, columns)
        let unit = max(40, (safeWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        let (sections, ratios) = resolveMosaicSections(
            containerWidth: safeWidth,
            columns: colCount,
            unit: unit,
            spacing: spacing,
            aspectRatios: aspectRatios,
            pixelSizes: pixelSizes,
            sizeSeeds: sizeSeeds,
            sizeRoles: sizeRoles,
            fastCacheKey: fastMosaicCacheKey,
            precomputedTrueRatios: precomputedTrueRatios,
            precomputedTileRoles: precomputedTileRoles,
            count: count
        )
        let plan = MosaicResizePlan(sections: sections, trueRatios: ratios, spacing: spacing, itemCount: count)
        var frames = [CGRect](repeating: .zero, count: count)
        var termsBuf: [(a: CGFloat, b: CGFloat)] = []
        termsBuf.reserveCapacity(32)
        var y: CGFloat = 0
        for tree in sections {
            let h = tree.place(
                width: safeWidth, x: 0, y: y, ratios: ratios, spacing: spacing,
                into: &frames, termsBuf: &termsBuf
            )
            y += h + spacing
        }
        return (LayoutResult(frames: frames, totalHeight: max(0, y - spacing)), plan)
    }

    /// Mosaic: the width is cut again and again, side by side or top to bottom, until every picture has
    /// its own slice, so tiles always fill the space with no gaps and every picture is whole (the method
    /// behind HP's photo collages). Pictures go in sections of 5–10, each the full width; for each
    /// section the app tries about 80 cut patterns per length and keeps the one where pictures come closest
    /// to the size their pixel size asks for. Order is kept.
    static func mosaicFrames(
        containerWidth: CGFloat,
        columns: Int? = nil,
        unit: CGFloat,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        sizeSeeds: [UInt64] = [],
        sizeRoles: [Int] = [],
        fastCacheKey: Int? = nil,
        precomputedTrueRatios: [CGFloat]? = nil,
        precomputedTileRoles: [Int]? = nil,
        count: Int
    ) -> LayoutResult {
        let (sections, ratios) = resolveMosaicSections(
            containerWidth: containerWidth,
            columns: columns,
            unit: unit,
            spacing: spacing,
            aspectRatios: aspectRatios,
            pixelSizes: pixelSizes,
            sizeSeeds: sizeSeeds,
            sizeRoles: sizeRoles,
            fastCacheKey: fastCacheKey,
            precomputedTrueRatios: precomputedTrueRatios,
            precomputedTileRoles: precomputedTileRoles,
            count: count
        )

        var frames = [CGRect](repeating: .zero, count: count)
        var termsBuf: [(a: CGFloat, b: CGFloat)] = []
        termsBuf.reserveCapacity(32)
        var y: CGFloat = 0
        for tree in sections {
            let h = tree.place(
                width: containerWidth, x: 0, y: y, ratios: ratios, spacing: spacing,
                into: &frames, termsBuf: &termsBuf
            )
            y += h + spacing
        }
        return LayoutResult(frames: frames, totalHeight: max(0, y - spacing))
    }

    /// Precomputes Mosaic slice trees into the thread-safe cache off the main thread so dragging the
    /// size slider in a big Mosaic folder hits cache in <1ms instead of searching hundreds of thousands
    /// of trees synchronously on the main thread.
    nonisolated static func prewarmMosaicCache(
        containerWidth: CGFloat,
        columns: Int,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        sizeSeeds: [UInt64],
        sizeRoles: [Int],
        fastCacheKey: Int,
        precomputedTrueRatios: [CGFloat]? = nil,
        precomputedTileRoles: [Int]? = nil,
        count: Int
    ) {
        guard count > 0, containerWidth.isFinite, containerWidth > 0 else { return }
        if MosaicCache.shared.trees(for: fastCacheKey, itemCount: count) != nil { return }
        let colCount = max(1, columns)
        let unit = max(40, (containerWidth - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
        let ratios = (precomputedTrueRatios?.count == count)
            ? precomputedTrueRatios!
            : trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
        let targets = targetSides(
            pixelSizes: pixelSizes, seeds: sizeSeeds, roles: sizeRoles,
            precomputedTileRoles: precomputedTileRoles, count: count, unit: unit
        )
        let sections = chooseSections(
            ratios: ratios, targets: targets, width: containerWidth, unit: unit, spacing: spacing
        )
        MosaicCache.shared.store(sections, for: fastCacheKey, itemCount: count)
    }

    private static func chooseSections(
        ratios: [CGFloat],
        targets: [CGFloat],
        width: CGFloat,
        unit: CGFloat,
        spacing: CGFloat
    ) -> [SliceTree] {
        let count = ratios.count
        var sections: [SliceTree] = []
        sections.reserveCapacity(max(1, count / 6))
        // Reusable scratch buffers eliminate ~1.5M heap allocations per 10k-photo folder while
        // producing the exact same RNG sequence and trees as allocating fresh per trial.
        var trialNodes: [SliceTree.Node] = []
        trialNodes.reserveCapacity(32)
        var trialTerms: [(a: CGFloat, b: CGFloat)] = []
        trialTerms.reserveCapacity(32)
        var trialFrames: [CGRect] = []
        trialFrames.reserveCapacity(16)
        let minSide = unit * 0.22
        var start = 0
        while start < count {
            let remaining = count - start
            // A short tail joins the section before it, so the last pictures aren't blown up to full width.
            let lengths: [Int] = remaining <= 12 ? [remaining] : Array(5...10).filter { remaining - $0 >= 4 }
            var best: (tree: SliceTree, score: CGFloat)? = nil
            for length in lengths {
                var rng = SeededRandom(seed: UInt64(start) &* 7919 &+ UInt64(length))
                let tries = length <= 2 ? 2 : 80
                let range = start..<(start + length)
                for _ in 0..<tries {
                    let root = SliceTree.buildRandom(range: range, rng: &rng, into: &trialNodes)
                    guard let error = SliceTree.sizeError(
                        nodes: trialNodes, root: root, range: range,
                        width: width, ratios: ratios, targets: targets, spacing: spacing, minSide: minSide,
                        termsBuf: &trialTerms, framesBuf: &trialFrames
                    ) else { continue }
                    let score = error / CGFloat(length)
                    if best == nil || score < best!.score {
                        best = (SliceTree(nodes: trialNodes, root: root, range: range), score)
                    }
                }
            }
            let chosen: SliceTree
            if let best {
                chosen = best.tree
            } else {
                let fallbackRange = start..<(start + (lengths.first ?? remaining))
                // Local deterministic RNG (never shared mutable global state across threads).
                var fallbackRNG = SeededRandom(seed: UInt64(start) &* 2_654_435_761 &+ UInt64(fallbackRange.count))
                let root = SliceTree.buildRandom(range: fallbackRange, rng: &fallbackRNG, into: &trialNodes)
                chosen = SliceTree(nodes: trialNodes, root: root, range: fallbackRange)
            }
            sections.append(chosen)
            start = chosen.range.upperBound
        }
        return sections
    }
}

// MARK: - Pieces

/// A Mosaic section: a tree of cuts over a run of pictures, in order. A leaf is one picture; `side`
/// puts two parts side by side at one height, `stack` puts them one above the other at one width.
/// Each part of height H at width W obeys H = a·W + b, which makes laying it out at any width exact.
struct SliceTree: Sendable {
    enum Kind: Sendable { case leaf, side, stack }
    struct Node: Sendable {
        var kind: Kind
        var item = 0
        var left = 0
        var right = 0
    }
    var nodes: [Node] = []
    var root = 0
    var range: Range<Int>

    /// Builds a random tree into a reusable scratch `nodes` buffer and returns its root index.
    static func buildRandom(range: Range<Int>, rng: inout SeededRandom, into nodes: inout [Node]) -> Int {
        nodes.removeAll(keepingCapacity: true)
        func build(_ lo: Int, _ hi: Int) -> Int {
            if lo == hi {
                nodes.append(Node(kind: .leaf, item: lo))
                return nodes.count - 1
            }
            let mid = lo + Int(rng.next() % UInt64(hi - lo))
            let l = build(lo, mid)
            let r = build(mid + 1, hi)
            nodes.append(Node(kind: rng.next() % 2 == 0 ? .side : .stack, left: l, right: r))
            return nodes.count - 1
        }
        return build(range.lowerBound, range.upperBound - 1)
    }

    /// Height = a·width + b for every node (children come before parents in `nodes`).
    private static func fillTerms(
        nodes: [Node], ratios: [CGFloat], spacing: CGFloat, into t: inout [(a: CGFloat, b: CGFloat)]
    ) {
        t.removeAll(keepingCapacity: true)
        for n in nodes {
            switch n.kind {
            case .leaf:
                let r = n.item >= 0 && n.item < ratios.count ? ratios[n.item] : 1
                let safeR = (r.isFinite && r > 0) ? min(max(r, 0.25), 4) : 1
                t.append((1 / safeR, 0))
            case .stack:
                let l = t[n.left], r = t[n.right]
                t.append((l.a + r.a, l.b + r.b + spacing))
            case .side:
                let l = t[n.left], r = t[n.right]
                let a = 1 / (1 / l.a + 1 / r.a)
                t.append((a, a * (-spacing + l.b / l.a + r.b / r.a)))
            }
        }
    }

    /// Returns the width-independent root height terms `(a, b)` where `H = a·W + b`.
    static func rootTerms(
        nodes: [Node], root: Int, ratios: [CGFloat], spacing: CGFloat,
        termsBuf: inout [(a: CGFloat, b: CGFloat)]
    ) -> (a: CGFloat, b: CGFloat) {
        fillTerms(nodes: nodes, ratios: ratios, spacing: spacing, into: &termsBuf)
        guard root >= 0, root < termsBuf.count else { return (1, 0) }
        return termsBuf[root]
    }

    /// Lays the section out at `width` using a reusable `termsBuf`; returns its height.
    /// `frames` is indexed by picture minus `offset` (a trial layout only holds its own section).
    @discardableResult
    static func place(
        nodes: [Node], root: Int, width: CGFloat, x: CGFloat, y: CGFloat,
        ratios: [CGFloat], spacing: CGFloat, into frames: inout [CGRect], offset: Int = 0,
        termsBuf: inout [(a: CGFloat, b: CGFloat)]
    ) -> CGFloat {
        fillTerms(nodes: nodes, ratios: ratios, spacing: spacing, into: &termsBuf)
        func go(_ k: Int, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
            let safeW = max(1, w.isFinite ? w : 1)
            let n = nodes[k]
            switch n.kind {
            case .leaf:
                let slot = n.item - offset
                let r = n.item >= 0 && n.item < ratios.count ? ratios[n.item] : 1
                let safeR = (r.isFinite && r > 0) ? min(max(r, 0.25), 4) : 1
                if slot >= 0, slot < frames.count {
                    frames[slot] = CGRect(x: x, y: y, width: safeW, height: max(1, safeW / safeR))
                }
            case .stack:
                let rawHL = termsBuf[n.left].a * safeW + termsBuf[n.left].b
                let hl = max(1, rawHL.isFinite ? rawHL : 1)
                go(n.left, x, y, safeW)
                go(n.right, x, y + hl + spacing, safeW)
            case .side:
                let rawH = termsBuf[k].a * safeW + termsBuf[k].b
                let h = max(1, rawH.isFinite ? rawH : 1)
                let rawWL = (h - termsBuf[n.left].b) / max(0.0001, termsBuf[n.left].a)
                // Keep both sides strictly positive even when a cached tree is narrowed far below its build width.
                let maxLeft = max(1, safeW - spacing - 1)
                let wl = min(max(1, rawWL.isFinite ? rawWL : safeW * 0.5), maxLeft)
                let wr = max(1, safeW - wl - spacing)
                go(n.left, x, y, wl)
                go(n.right, x + wl + spacing, y, wr)
            }
        }
        let safeWidth = max(1, width.isFinite ? width : 1)
        go(root, x, y, safeWidth)
        let rawTotal = termsBuf[root].a * safeWidth + termsBuf[root].b
        return max(1, rawTotal.isFinite ? rawTotal : 1)
    }

    @discardableResult
    func place(width: CGFloat, x: CGFloat, y: CGFloat, ratios: [CGFloat], spacing: CGFloat,
               into frames: inout [CGRect], offset: Int = 0,
               termsBuf: inout [(a: CGFloat, b: CGFloat)]) -> CGFloat {
        Self.place(
            nodes: nodes, root: root, width: width, x: x, y: y,
            ratios: ratios, spacing: spacing, into: &frames, offset: offset, termsBuf: &termsBuf
        )
    }

    /// How far pictures land from their target size (sum of log differences), or nil if a tile would be
    /// unusably small. Uses caller-owned scratch buffers to avoid per-trial heap allocations.
    static func sizeError(
        nodes: [Node], root: Int, range: Range<Int>,
        width: CGFloat, ratios: [CGFloat], targets: [CGFloat], spacing: CGFloat, minSide: CGFloat,
        termsBuf: inout [(a: CGFloat, b: CGFloat)], framesBuf: inout [CGRect]
    ) -> CGFloat? {
        let len = range.count
        if framesBuf.count < len {
            framesBuf = [CGRect](repeating: .zero, count: len)
        }
        place(
            nodes: nodes, root: root, width: width, x: 0, y: 0,
            ratios: ratios, spacing: spacing, into: &framesBuf, offset: range.lowerBound,
            termsBuf: &termsBuf
        )
        var error: CGFloat = 0
        for i in range {
            let f = framesBuf[i - range.lowerBound]
            guard f.width >= minSide, f.height >= minSide else { return nil }
            error += abs(log((f.width * f.height).squareRoot() / targets[i]))
        }
        return error
    }
}

/// Same pictures in, same layout out: a fixed-seed generator, so Mosaic never reshuffles on its own.
struct SeededRandom: Sendable {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}

/// Remembers Mosaic's chosen cuts for the last few picture sets, verified by item count so
/// two separate stores or datasets sharing a version tuple can never collide out of bounds.
/// Bounded by both entry count (<= 16) and total cached items (<= 120,000), and trims on macOS memory pressure.
private final class MosaicCache: @unchecked Sendable {
    static let shared = MosaicCache()
    private static let maxEntries = 16
    private static let maxTotalItems = 120_000

    private let lock = NSLock()
    private var entries: [(key: Int, itemCount: Int, trees: [SliceTree])] = []
    private var totalItems: Int = 0
    private var pressureSource: DispatchSourceMemoryPressure?

    private init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        self.pressureSource = source
        source.setEventHandler { [weak self] in
            guard let self, let event = self.pressureSource?.data else { return }
            if event.contains(.critical) {
                self.trim(maxEntries: 0)
            } else if event.contains(.warning) {
                self.trim(maxEntries: 4)
            }
        }
        source.resume()
    }

    deinit {
        pressureSource?.cancel()
    }

    func trees(for key: Int, itemCount: Int) -> [SliceTree]? {
        lock.lock(); defer { lock.unlock() }
        guard let idx = entries.firstIndex(where: { $0.key == key && $0.itemCount == itemCount }) else {
            return nil
        }
        if idx > 0 {
            let hit = entries.remove(at: idx)
            entries.insert(hit, at: 0)
        }
        return entries[0].trees
    }

    func store(_ trees: [SliceTree], for key: Int, itemCount: Int) {
        lock.lock(); defer { lock.unlock() }
        var removedItems = 0
        entries.removeAll { entry in
            if entry.key == key && entry.itemCount == itemCount {
                removedItems += entry.itemCount
                return true
            }
            return false
        }
        totalItems = max(0, totalItems - removedItems)
        entries.insert((key, itemCount, trees), at: 0)
        totalItems += itemCount
        while entries.count > 1 && (entries.count > Self.maxEntries || totalItems > Self.maxTotalItems) {
            let evicted = entries.removeLast()
            totalItems = max(0, totalItems - evicted.itemCount)
        }
    }

    private func trim(maxEntries: Int) {
        lock.lock(); defer { lock.unlock() }
        if maxEntries <= 0 {
            entries.removeAll(keepingCapacity: false)
            totalItems = 0
            return
        }
        while entries.count > maxEntries {
            let evicted = entries.removeLast()
            totalItems = max(0, totalItems - evicted.itemCount)
        }
    }
}
