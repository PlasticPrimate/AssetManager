import Foundation

/// Justified and Mosaic: every picture whole at its true shape. See ARCHITECTURE "Justified" and "Mosaic".
extension AssetGalleryLayout {

    // MARK: Size targets

    /// How wide a square version of each picture should be. Sizes are compared within the folder on a
    /// log scale (5th–95th percentile), so the biggest is about 3× the smallest; true proportion made
    /// icons specks. Each picture is then nudged a fixed step bigger or smaller (by its seed), so fewer
    /// cards sit at the typical size (40% → about 25% within 20% of it) and same-camera photos differ.
    static func targetSides(pixelSizes: [CGSize], seeds: [UInt64] = [], count: Int, unit: CGFloat) -> [CGFloat] {
        var logs = [CGFloat?](repeating: nil, count: count)
        for i in 0..<min(count, pixelSizes.count) where pixelSizes[i].width > 0 && pixelSizes[i].height > 0 {
            logs[i] = log(sqrt(pixelSizes[i].width * pixelSizes[i].height))
        }
        let known = logs.compactMap { $0 }.sorted()
        let lo: CGFloat = known.isEmpty ? 0 : known[Int(Double(known.count - 1) * 0.05)]
        let hi: CGFloat = known.isEmpty ? 0 : known[Int(Double(known.count - 1) * 0.95)]
        return logs.enumerated().map { i, l in
            var t: CGFloat = 0.5
            if let l, hi - lo > 0.01 { t = min(max((l - lo) / (hi - lo), 0), 1) }
            if i < seeds.count {
                // Spreading by rank, small random variations and stretching away from the middle each
                // left ~35% of cards at the typical size; a fixed step either way gets it to ~25%.
                t = min(max(t + ((seeds[i] >> 29) & 1 == 0 ? -0.35 : 0.35), 0), 1)
            }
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
    /// Sizes set with the corner handle (`sizeScales`) re-cut only that picture's section (see
    /// `resizeOptions`); sections are grouped from pixel sizes alone, so resizing never regroups them.
    static func mosaicFrames(
        containerWidth: CGFloat,
        unit: CGFloat,
        spacing: CGFloat,
        aspectRatios: [CGFloat],
        pixelSizes: [CGSize],
        sizeSeeds: [UInt64] = [],
        sizeScales: [CGFloat] = [],
        count: Int
    ) -> LayoutResult {
        let ratios = trueRatios(pixelSizes: pixelSizes, aspectRatios: aspectRatios, count: count)
        let baseTargets = targetSides(pixelSizes: pixelSizes, seeds: sizeSeeds, count: count, unit: unit)
        // Choosing the cuts is the slow part, so it's remembered for this set of pictures and column
        // count; laying the cuts out at any width (e.g. while a pane slides) is quick.
        var hasher = Hasher()
        hasher.combine(count)
        hasher.combine(Int((containerWidth / max(unit, 1)).rounded()))
        for r in ratios { hasher.combine(Int(r * 1000)) }
        for s in pixelSizes { hasher.combine(Int(s.width)); hasher.combine(Int(s.height)) }
        for s in sizeSeeds { hasher.combine(s) }
        let key = hasher.finalize()

        var sections: [SliceTree]
        if let cached = MosaicCache.shared.trees(for: key) {
            sections = cached
        } else {
            sections = chooseSections(
                ratios: ratios, targets: baseTargets, width: containerWidth, unit: unit, spacing: spacing
            )
            MosaicCache.shared.store(sections, for: key)
        }
        let resized = (0..<min(count, sizeScales.count)).filter { abs(sizeScales[$0] - 1) > 0.001 }
        // Last section first, so merging never shifts a section still to be handled.
        var s = sections.count - 1
        while s >= 0 {
            let here = sections[s].range
            guard let primary = resized.filter({ here.contains($0) })
                .max(by: { abs(log(sizeScales[$0])) < abs(log(sizeScales[$1])) }) else { s -= 1; continue }
            // Every size this picture can take is worked out once (when a drag starts) and the drag picks
            // the nearest, so dragging further always gives a bigger (or smaller) picture and what you see
            // while dragging is exactly what you get on letting go.
            let reach = sections[max(0, s - 1)].range.lowerBound..<sections[min(sections.count - 1, s + 1)].range.upperBound
            var optionHasher = Hasher()
            optionHasher.combine(key)
            optionHasher.combine(s)
            optionHasher.combine(reach.upperBound)
            optionHasher.combine(primary)
            optionHasher.combine(sizeScales[primary] > 1)
            for i in resized where reach.contains(i) && i != primary {
                optionHasher.combine(i)
                optionHasher.combine(Int(sizeScales[i] * 1000))
            }
            let optionKey = optionHasher.finalize()
            let options: [ResizeOption]
            if let cached = MosaicCache.shared.options(for: optionKey) {
                options = cached
            } else {
                options = resizeOptions(
                    sections: sections, at: s, primary: primary, ratios: ratios, baseTargets: baseTargets,
                    scales: sizeScales, resized: resized, width: containerWidth, unit: unit, spacing: spacing
                )
                MosaicCache.shared.store(options, for: optionKey)
            }
            let wanted = sizeScales[primary]
            // The picture only takes a size once the pointer reaches it, so its corner never runs ahead
            // of the pointer (snapping to the nearest size made it leap: "boom").
            let reached = wanted > 1
                ? options.filter { $0.scale <= wanted * 1.03 }.max { $0.scale < $1.scale }
                : options.filter { $0.scale >= wanted / 1.03 }.min { $0.scale < $1.scale }
            if let pick = reached, let tree = pick.tree {
                sections.replaceSubrange(pick.first...pick.last, with: [tree])
                s = pick.first - 1
            } else {
                s -= 1
            }
        }

        var frames = [CGRect](repeating: .zero, count: count)
        var y: CGFloat = 0
        for tree in sections {
            let h = tree.place(width: containerWidth, x: 0, y: y, ratios: ratios, spacing: spacing, into: &frames)
            y += h + spacing
        }
        return LayoutResult(frames: frames, totalHeight: max(0, y - spacing))
    }

    /// The sizes one resized picture can take, from its normal size outward in steps of at least 12%,
    /// until nothing fits. Each step may join the picture's section with the one before and/or after it,
    /// since a section of 5–10 has too little room around a big picture. Other resized pictures nearby
    /// keep to their side of normal; the rest stay between half and 1.8× their own size (a small icon was
    /// once blown up to the full width).
    private static func resizeOptions(
        sections: [SliceTree],
        at s: Int,
        primary: Int,
        ratios: [CGFloat],
        baseTargets: [CGFloat],
        scales: [CGFloat],
        resized: [Int],
        width: CGFloat,
        unit: CGFloat,
        spacing: CGFloat
    ) -> [ResizeOption] {
        let growing = scales[primary] > 1
        var options = [ResizeOption(first: s, last: s, tree: nil, scale: 1)]
        var level: CGFloat = 1
        while true {
            level = growing ? level * 1.12 : level / 1.12
            if growing ? level > 4.2 : level < 0.33 { break }
            // First look for a size just past this step (within 20%), so the drag has in-between sizes
            // (without this it once leapt from 1.4× straight to 3.9×); only if none fits, any bigger size.
            func search(capped: Bool) -> (option: ResizeOption, score: CGFloat)? {
            var best: (option: ResizeOption, score: CGFloat)? = nil
            for first in [s, s - 1] where first >= 0 {
                for last in [s, s + 1] where last < sections.count {
                    let range = sections[first].range.lowerBound..<sections[last].range.upperBound
                    var normal = [CGRect](repeating: .zero, count: range.count)
                    var y: CGFloat = 0
                    for tree in sections[first...last] {
                        y += tree.place(width: width, x: 0, y: y, ratios: ratios, spacing: spacing,
                                        into: &normal, offset: range.lowerBound) + spacing
                    }
                    func side(_ f: CGRect) -> CGFloat { (f.width * f.height).squareRoot() }
                    var targets = baseTargets
                    var limits: [Int: ClosedRange<CGFloat>] = [:]
                    for i in resized where range.contains(i) && i != primary {
                        let own = side(normal[i - range.lowerBound])
                        targets[i] *= scales[i]
                        limits[i] = scales[i] > 1 ? own * 0.999...CGFloat.greatestFiniteMagnitude : 0...own * 1.001
                    }
                    let own = side(normal[primary - range.lowerBound])
                    targets[primary] = own * level
                    if growing {
                        limits[primary] = own * level...(capped ? own * level * 1.2 : CGFloat.greatestFiniteMagnitude)
                    } else {
                        limits[primary] = (capped ? own * level / 1.2 : 0)...own * level
                    }
                    // Prefer cuts that keep the picture near its old left edge: the grid scrolls to keep
                    // its height on screen, so a sideways move is all that's left to follow.
                    let near = StayNear(index: primary, x: normal[primary - range.lowerBound].minX,
                                        weight: StayNear.defaultWeight)
                    guard let found = solveSection(
                        range: range, ratios: ratios, targets: targets,
                        width: width, unit: unit, spacing: spacing, tries: 1000, emphasis: limits, stayNear: near
                    ) else { continue }
                    if best == nil || found.score < best!.score - 0.0001 {
                        var placed = [CGRect](repeating: .zero, count: range.count)
                        found.tree.place(width: width, x: 0, y: 0, ratios: ratios, spacing: spacing,
                                         into: &placed, offset: range.lowerBound)
                        let scale = side(placed[primary - range.lowerBound]) / max(own, 1)
                        best = (ResizeOption(first: first, last: last, tree: found.tree, scale: scale), found.score)
                    }
                }
            }
            return best
            }
            // A small icon once reached 10× when 4× was asked for, and was picked as the "nearest".
            guard let best = search(capped: true) ?? search(capped: false), best.option.scale <= 4.5, best.option.scale >= 0.3 else { break }
            options.append(best.option)
            // The next step starts beyond what this one reached, so every option differs.
            level = growing ? max(level, best.option.scale) : min(level, best.option.scale)
        }
        return options
    }

    /// The best of `tries` seeded cut patterns for one section (nil if every one had a tile too small).
    private static func solveSection(
        range: Range<Int>,
        ratios: [CGFloat],
        targets: [CGFloat],
        width: CGFloat,
        unit: CGFloat,
        spacing: CGFloat,
        tries wanted: Int = 80,
        emphasis: [Int: ClosedRange<CGFloat>] = [:],
        stayNear: StayNear? = nil
    ) -> (tree: SliceTree, score: CGFloat)? {
        var rng = SeededRandom(seed: UInt64(range.lowerBound) &* 7919 &+ UInt64(range.count))
        let tries = range.count <= 2 ? 2 : wanted
        var best: (tree: SliceTree, score: CGFloat)? = nil
        for _ in 0..<tries {
            let tree = SliceTree.random(range: range, rng: &rng)
            guard let error = tree.sizeError(
                width: width, ratios: ratios, targets: targets, spacing: spacing, minSide: unit * 0.22,
                emphasis: emphasis, stayNear: stayNear
            ) else { continue }
            let score = error / CGFloat(range.count)
            if best == nil || score < best!.score { best = (tree, score) }
        }
        return best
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
                guard let candidate = solveSection(
                    range: start..<(start + length), ratios: ratios, targets: targets,
                    width: width, unit: unit, spacing: spacing
                ) else { continue }
                if best == nil || candidate.score < best!.score { best = candidate }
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
                   minSide: CGFloat, emphasis: [Int: ClosedRange<CGFloat>] = [:],
                   stayNear: StayNear? = nil) -> CGFloat? {
        var frames = [CGRect](repeating: .zero, count: range.count)
        place(width: width, x: 0, y: 0, ratios: ratios, spacing: spacing, into: &frames, offset: range.lowerBound)
        var drift: CGFloat = 0
        if let stayNear {
            drift = abs(frames[stayNear.index - range.lowerBound].minX - stayNear.x) / max(width, 1) * stayNear.weight
        }
        var error: CGFloat = 0
        for i in range {
            let f = frames[i - range.lowerBound]
            guard f.width >= minSide, f.height >= minSide else { return nil }
            let side = (f.width * f.height).squareRoot()
            let miss = abs(log(side / targets[i]))
            if let allowed = emphasis[i] {
                guard allowed.contains(side) else { return nil }
                error += miss * 6
            } else {
                // While another picture in the section is resized, the rest stay within reason
                // (a small icon was blown up to the full width).
                if !emphasis.isEmpty, side > targets[i] * 1.8 || side < targets[i] * 0.5 { return nil }
                error += miss
            }
        }
        return error + drift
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

/// A resized picture's old left edge, and how much moving away from it (per full width) counts against a cut.
struct StayNear: Sendable {
    let index: Int
    let x: CGFloat
    let weight: CGFloat
    static let defaultWeight: CGFloat = 12
}

/// One size a resized picture can take: the sections `first...last` re-cut as `tree` (nil: as normal).
struct ResizeOption: Sendable {
    let first: Int
    let last: Int
    let tree: SliceTree?
    let scale: CGFloat
}

/// Remembers Mosaic's chosen cuts for the last few picture sets, and the sizes on offer around
/// resized pictures.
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

    private var optionEntries: [(key: Int, options: [ResizeOption])] = []

    func options(for key: Int) -> [ResizeOption]? {
        lock.lock(); defer { lock.unlock() }
        return optionEntries.first { $0.key == key }?.options
    }

    func store(_ options: [ResizeOption], for key: Int) {
        lock.lock(); defer { lock.unlock() }
        optionEntries.removeAll { $0.key == key }
        optionEntries.insert((key, options), at: 0)
        if optionEntries.count > 64 { optionEntries.removeLast() }
    }
}
