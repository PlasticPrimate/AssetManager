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
        pixelSizes: [CGSize], seeds: [UInt64] = [], roles overrides: [Int] = [], count: Int, unit: CGFloat
    ) -> [CGFloat] {
        let roleSides: [CGFloat] = [0.62, 1.05, 1.9]
        return mosaicRoles(pixelSizes: pixelSizes, seeds: seeds, overrides: overrides, count: count)
            .map { unit * roleSides[$0] }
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
                if abs(sharpness[a] - sharpness[b]) > 0.05 { return sharpness[a] > sharpness[b] }
                return (seed(a) >> 21) > (seed(b) >> 21)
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
            if s.width > 0 && s.height > 0 { return min(max(s.width / s.height, 0.25), 4) }
            return i < aspectRatios.count ? aspectRatios[i] : 1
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
        count: Int
    ) -> LayoutResult {
        let ratios = trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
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
                let h = (containerWidth - (n - 1) * spacing) / (sum + ratios[end])
                if end > start, abs(h - target) > abs(height - target) { break }
                sum += ratios[end]
                height = h
                end += 1
            }
            if end >= count, height > target { height = target }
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
        sizeSeeds: [UInt64] = [],
        sizeRoles: [Int] = [],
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
        for s in sizeSeeds { hasher.combine(s) }
        for r in sizeRoles { hasher.combine(r) }
        let key = hasher.finalize()

        let sections: [SliceTree]
        if let cached = MosaicCache.shared.trees(for: key) {
            sections = cached
        } else {
            let targets = targetSides(
                pixelSizes: pixelSizes, seeds: sizeSeeds, roles: sizeRoles, count: count, unit: unit
            )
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
