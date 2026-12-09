import Foundation

/// Mosaic and Pinboard: the two layouts that size each picture by its real pixel size and show it whole.
/// Mosaic never leaves gaps and lets sizes give a little; Pinboard keeps sizes truer and may leave a rare
/// small gap. See ARCHITECTURE "Mosaic and Pinboard".
extension AssetGalleryLayout {

    // MARK: Size targets

    /// How wide a square version of each picture should be. Sizes are compared within the folder on a
    /// log scale (5th–95th percentile), so the biggest is about 3× the smallest; true proportion made
    /// icons specks. A folder where every picture has the same pixel size comes out even.
    static func targetSides(pixelSizes: [CGSize], count: Int, unit: CGFloat) -> [CGFloat] {
        var logs = [CGFloat?](repeating: nil, count: count)
        for i in 0..<min(count, pixelSizes.count) where pixelSizes[i].width > 0 && pixelSizes[i].height > 0 {
            logs[i] = log(sqrt(pixelSizes[i].width * pixelSizes[i].height))
        }
        let known = logs.compactMap { $0 }.sorted()
        let lo: CGFloat = known.isEmpty ? 0 : known[Int(Double(known.count - 1) * 0.05)]
        let hi: CGFloat = known.isEmpty ? 0 : known[Int(Double(known.count - 1) * 0.95)]
        return logs.map { l in
            var t: CGFloat = 0.5
            if let l, hi - lo > 0.01 { t = min(max((l - lo) / (hi - lo), 0), 1) }
            return unit * (0.55 + 1.1 * t)
        }
    }

    /// The picture's true shape (width ÷ height), kept within reason so a panorama stays usable.
    static func trueRatios(pixelSizes: [CGSize], aspectRatios: [CGFloat], count: Int) -> [CGFloat] {
        (0..<count).map { i in
            let s = i < pixelSizes.count ? pixelSizes[i] : .zero
            if s.width > 0 && s.height > 0 { return min(max(s.width / s.height, 0.25), 4) }
            return i < aspectRatios.count ? aspectRatios[i] : 1
        }
    }

    // MARK: Mosaic (slicing tree)

    /// Mosaic: the width is cut again and again, side by side or top to bottom, until every picture has
    /// its own slice, so tiles always fill the space with no gaps and every picture is whole (the method
    /// behind HP's photo collages). Pictures go in sections of 5–10, each the full width; for each
    /// section the app tries about 80 cut patterns per length and keeps the one where pictures come closest
    /// to the size their pixel size asks for. Order is kept.
    static func mosaicFrames(
        containerWidth: CGFloat,
        unit: CGFloat,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        count: Int
    ) -> LayoutResult {
        let ratios = trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
        // Choosing the cuts is the slow part, so it's remembered for this set of pictures and column
        // count; laying the cuts out at any width (e.g. while a pane slides) is quick.
        var hasher = Hasher()
        hasher.combine(count)
        hasher.combine(Int((containerWidth / max(unit, 1)).rounded()))
        for r in ratios { hasher.combine(Int(r * 1000)) }
        for s in pixelSizes { hasher.combine(Int(s.width)); hasher.combine(Int(s.height)) }
        let key = hasher.finalize()

        let sections: [SliceTree]
        if let cached = MosaicCache.shared.trees(for: key) {
            sections = cached
        } else {
            let targets = targetSides(pixelSizes: pixelSizes, count: count, unit: unit)
            sections = chooseSections(
                ratios: ratios, targets: targets, width: containerWidth, unit: unit, spacing: spacing
            )
            MosaicCache.shared.store(sections, for: key)
        }

        var frames = [CGRect](repeating: .zero, count: count)
        var y: CGFloat = 0
        for tree in sections {
            let h = tree.place(width: containerWidth, x: 0, y: y, ratios: ratios, spacing: spacing, into: &frames)
            y += h + spacing
        }
        return LayoutResult(frames: frames, totalHeight: max(0, y - spacing))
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
        var start = 0
        while start < count {
            let remaining = count - start
            // A short tail joins the section before it, so the last pictures aren't blown up to full width.
            let lengths: [Int] = remaining <= 12 ? [remaining] : Array(5...10).filter { remaining - $0 >= 4 }
            var best: (tree: SliceTree, score: CGFloat)? = nil
            for length in lengths {
                var rng = SeededRandom(seed: UInt64(start) &* 7919 &+ UInt64(length))
                let tries = length <= 2 ? 2 : 80
                for _ in 0..<tries {
                    let tree = SliceTree.random(range: start..<(start + length), rng: &rng)
                    guard let error = tree.sizeError(
                        width: width, ratios: ratios, targets: targets, spacing: spacing, minSide: unit * 0.22
                    ) else { continue }
                    let score = error / CGFloat(length)
                    if best == nil || score < best!.score { best = (tree, score) }
                }
            }
            let chosen = best?.tree ?? SliceTree.random(
                range: start..<(start + (lengths.first ?? remaining)),
                rng: &SeededRandomBox.fallback
            )
            sections.append(chosen)
            start = chosen.range.upperBound
        }
        return sections
    }

    // MARK: Pinboard (Tetris-style strip packing)

    /// Pinboard: pictures start at the size their pixel size asks for, then the board is filled like
    /// Tetris ("best fit", Burke, Kendall & Whitwell 2004): always the lowest gap first, filled by
    /// whichever of the next few pictures fits it best, flexed a little (−20% to +25%) to close it
    /// exactly. A picture passed over six times goes in next, so order only shuffles locally. When no
    /// picture fits a gap, the gap is left and raised to its lower neighbour.
    static func pinboardFrames(
        containerWidth: CGFloat,
        unit: CGFloat,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        count: Int
    ) -> LayoutResult {
        let ratios = trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
        let targets = targetSides(pixelSizes: pixelSizes, count: count, unit: unit)
        // Every tile reserves its width plus one gap, so the room is one gap wider than the view.
        let room = containerWidth + spacing
        var skyline = [SkyRun(x: 0, width: room, top: 0)]
        var frames = [CGRect](repeating: .zero, count: count)
        var placed = [Bool](repeating: false, count: count)
        var firstOpen = 0
        var passedOver = 0
        var bottom: CGFloat = 0
        let lookAhead = 6

        func idealWidth(_ i: Int) -> CGFloat { min(containerWidth, targets[i] * ratios[i].squareRoot()) }

        var remaining = count
        while remaining > 0 {
            while firstOpen < count && placed[firstOpen] { firstOpen += 1 }
            // The lowest gap (leftmost on a tie).
            var lowest = 0
            for k in skyline.indices where skyline[k].top < skyline[lowest].top - 0.5 { lowest = k }
            let run = skyline[lowest]
            let gap = run.width - spacing

            // Candidates: the next few unplaced pictures; an old one passed over too often goes now.
            var candidates: [Int] = []
            var i = firstOpen
            while i < count && candidates.count < lookAhead {
                if !placed[i] { candidates.append(i) }
                i += 1
            }
            if passedOver >= 6 { candidates = [firstOpen] }

            // Best fit: one that fills the gap exactly with the least flex; otherwise the widest that fits.
            var choice: (index: Int, width: CGFloat, exact: Bool, flex: CGFloat)? = nil
            for c in candidates {
                let ideal = idealWidth(c)
                if gap >= ideal * 0.8 && gap <= ideal * 1.25 {
                    let flex = abs(log(gap / ideal))
                    if choice == nil || !choice!.exact || flex < choice!.flex { choice = (c, gap, true, flex) }
                } else if ideal < gap, choice == nil || (!choice!.exact && ideal > choice!.width) {
                    // Too narrow to fill it: it goes at the left; it grows if what's left is a useless sliver.
                    var w = ideal
                    let leftover = gap - w - spacing
                    if leftover > 0, leftover < unit * 0.45, w + leftover + spacing <= w * 1.25 { w = gap }
                    choice = (c, w, w >= gap - 0.5, 0)
                }
            }
            if passedOver >= 6, choice == nil {
                // The overdue picture doesn't fit the lowest gap: put it where it sits highest instead.
                choice = (firstOpen, idealWidth(firstOpen), false, 0)
            }

            guard let pick = choice else {
                // Nothing fits this gap: leave it and raise it to its lower neighbour, so it merges.
                let left = lowest > 0 ? skyline[lowest - 1].top : CGFloat.infinity
                let right = lowest + 1 < skyline.count ? skyline[lowest + 1].top : CGFloat.infinity
                let raised = min(left, right)
                if raised.isFinite {
                    skyline[lowest].top = raised
                    skyline = SkyRun.merged(skyline)
                } else {
                    // A single full-width run that nothing fits (shouldn't happen): place the first anyway.
                    passedOver = 6
                }
                continue
            }

            var x = run.x
            var top = run.top
            if passedOver >= 6 && pick.index == firstOpen && pick.width > gap + 0.5 {
                // Overdue and too wide for the lowest gap: the leftmost spot where it sits highest.
                var bestTop = CGFloat.infinity
                for r in skyline where r.x + pick.width + spacing <= room + 0.5 {
                    var t: CGFloat = 0
                    for s in skyline where s.x < r.x + pick.width + spacing - 0.5 && s.x + s.width > r.x + 0.5 {
                        t = max(t, s.top)
                    }
                    if t < bestTop - 0.5 { bestTop = t; x = r.x }
                }
                top = bestTop.isFinite ? bestTop : 0
            }
            let w = pick.width
            let h = w / ratios[pick.index]
            frames[pick.index] = CGRect(x: x, y: top, width: w, height: h)
            placed[pick.index] = true
            remaining -= 1
            bottom = max(bottom, top + h)
            passedOver = pick.index == firstOpen ? 0 : passedOver + 1
            skyline = SkyRun.raise(skyline, from: x, to: x + w + spacing, top: top + h + spacing)
        }
        return LayoutResult(frames: frames, totalHeight: bottom)
    }
}

// MARK: - Pieces

/// One stretch of the Pinboard skyline: from `x`, `width` wide, filled down to `top`.
private struct SkyRun {
    var x: CGFloat
    var width: CGFloat
    var top: CGFloat

    static func raise(_ runs: [SkyRun], from start: CGFloat, to end: CGFloat, top: CGFloat) -> [SkyRun] {
        var next: [SkyRun] = []
        for r in runs {
            if r.x + r.width <= start + 0.01 || r.x >= end - 0.01 { next.append(r); continue }
            if r.x < start { next.append(SkyRun(x: r.x, width: start - r.x, top: r.top)) }
            if r.x + r.width > end { next.append(SkyRun(x: end, width: r.x + r.width - end, top: r.top)) }
        }
        next.append(SkyRun(x: start, width: end - start, top: top))
        next.sort { $0.x < $1.x }
        return merged(next)
    }

    static func merged(_ runs: [SkyRun]) -> [SkyRun] {
        var out: [SkyRun] = []
        for r in runs {
            if let last = out.last, abs(last.top - r.top) < 0.5 {
                out[out.count - 1].width = r.x + r.width - last.x
            } else {
                out.append(r)
            }
        }
        return out
    }
}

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

    static func random(range: Range<Int>, rng: inout SeededRandom) -> SliceTree {
        var tree = SliceTree(range: range)
        func build(_ lo: Int, _ hi: Int) -> Int {
            if lo == hi {
                tree.nodes.append(Node(kind: .leaf, item: lo))
                return tree.nodes.count - 1
            }
            let mid = lo + Int(rng.next() % UInt64(hi - lo))
            let l = build(lo, mid)
            let r = build(mid + 1, hi)
            tree.nodes.append(Node(kind: rng.next() % 2 == 0 ? .side : .stack, left: l, right: r))
            return tree.nodes.count - 1
        }
        tree.root = build(range.lowerBound, range.upperBound - 1)
        return tree
    }

    /// Height = a·width + b for every node (children come before parents in `nodes`).
    private func terms(ratios: [CGFloat], spacing: CGFloat) -> [(a: CGFloat, b: CGFloat)] {
        var t = [(a: CGFloat, b: CGFloat)](repeating: (0, 0), count: nodes.count)
        for (k, n) in nodes.enumerated() {
            switch n.kind {
            case .leaf:
                t[k] = (1 / ratios[n.item], 0)
            case .stack:
                t[k] = (t[n.left].a + t[n.right].a, t[n.left].b + t[n.right].b + spacing)
            case .side:
                let l = t[n.left], r = t[n.right]
                let a = 1 / (1 / l.a + 1 / r.a)
                t[k] = (a, a * (-spacing + l.b / l.a + r.b / r.a))
            }
        }
        return t
    }

    /// Lays the section out at `width`; returns its height.
    @discardableResult
    /// `frames` is indexed by picture minus `offset` (a trial layout only holds its own section).
    func place(width: CGFloat, x: CGFloat, y: CGFloat, ratios: [CGFloat], spacing: CGFloat,
               into frames: inout [CGRect], offset: Int = 0) -> CGFloat {
        let t = terms(ratios: ratios, spacing: spacing)
        func go(_ k: Int, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
            let n = nodes[k]
            switch n.kind {
            case .leaf:
                let slot = n.item - offset
                if slot >= 0, slot < frames.count { frames[slot] = CGRect(x: x, y: y, width: w, height: w / ratios[n.item]) }
            case .stack:
                let hl = t[n.left].a * w + t[n.left].b
                go(n.left, x, y, w)
                go(n.right, x, y + hl + spacing, w)
            case .side:
                let h = t[k].a * w + t[k].b
                let wl = (h - t[n.left].b) / t[n.left].a
                go(n.left, x, y, wl)
                go(n.right, x + wl + spacing, y, w - wl - spacing)
            }
        }
        go(root, x, y, width)
        return t[root].a * width + t[root].b
    }

    /// How far pictures land from their target size (sum of log differences), or nil if a tile would be
    /// unusably small.
    func sizeError(width: CGFloat, ratios: [CGFloat], targets: [CGFloat], spacing: CGFloat,
                   minSide: CGFloat) -> CGFloat? {
        var frames = [CGRect](repeating: .zero, count: range.count)
        place(width: width, x: 0, y: 0, ratios: ratios, spacing: spacing, into: &frames, offset: range.lowerBound)
        var error: CGFloat = 0
        for i in range {
            let f = frames[i - range.lowerBound]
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

private enum SeededRandomBox {
    nonisolated(unsafe) static var fallback = SeededRandom(seed: 1)
}

/// Remembers Mosaic's chosen cuts for the last few picture sets.
private final class MosaicCache: @unchecked Sendable {
    static let shared = MosaicCache()
    private let lock = NSLock()
    private var entries: [(key: Int, trees: [SliceTree])] = []

    func trees(for key: Int) -> [SliceTree]? {
        lock.lock(); defer { lock.unlock() }
        return entries.first { $0.key == key }?.trees
    }

    func store(_ trees: [SliceTree], for key: Int) {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll { $0.key == key }
        entries.insert((key, trees), at: 0)
        if entries.count > 6 { entries.removeLast() }
    }
}
