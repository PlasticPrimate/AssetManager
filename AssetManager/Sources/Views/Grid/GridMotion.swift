import SwiftUI

/// A copy of a card that fades instead of gliding, at its place on screen (before or after).
struct GhostCard: Identifiable, Equatable {
    let id: String
    let rect: CGRect
    let image: NSImage?
    let fadesIn: Bool
    let selected: Bool

    nonisolated static func == (lhs: GhostCard, rhs: GhostCard) -> Bool {
        lhs.id == rhs.id
            && lhs.rect == rhs.rect
            && lhs.image === rhs.image
            && lhs.fadesIn == rhs.fadesIn
            && lhs.selected == rhs.selected
    }
}

/// Static card layer for `GhostCards`, isolated via `Equatable` so 60–120fps opacity frames never
/// rebuild or diff `ForEach(cards)`.
private struct GhostCardsStaticLayer: View, Equatable {
    let cards: [GhostCard]
    let fadesIn: Bool
    let revision: Int?

    nonisolated static func == (lhs: GhostCardsStaticLayer, rhs: GhostCardsStaticLayer) -> Bool {
        if let lr = lhs.revision, let rr = rhs.revision {
            return lr == rr && lhs.fadesIn == rhs.fadesIn
        }
        return lhs.fadesIn == rhs.fadesIn && lhs.cards == rhs.cards
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(cards) { card in
                if card.fadesIn == fadesIn {
                    Group {
                        if let image = card.image {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            StudioTheme.bgSurface
                        }
                    }
                    .frame(width: card.rect.width, height: card.rect.height)
                    .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                            .stroke(card.selected ? StudioTheme.accentFocus : Color.white.opacity(0.06),
                                    lineWidth: card.selected ? 2 : 1)
                    )
                    .offset(x: card.rect.minX, y: card.rect.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The copies, pinned to the screen so the grid's scrolling and shifting can't move them: outgoing
/// ones fade out where they were, incoming ones fade in where they land. When the glide ends the real
/// cards take over at the same spots. Moving fading cards inside the grid against its shift went out
/// of step whenever the scroll view moved late, and they slid in from above (v0.5.131).
struct GhostCards: View, Animatable {
    let cards: [GhostCard]
    var phase: Double
    let target: Double
    var revision: Int? = nil
    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    var body: some View {
        let t = 1 - min(1, max(0, target - phase))
        ZStack(alignment: .topLeading) {
            GhostCardsStaticLayer(cards: cards, fadesIn: false, revision: revision)
                .equatable()
                .opacity(1 - t)
            // In quickly (no hole while it fades in), out at the glide's pace.
            GhostCardsStaticLayer(cards: cards, fadesIn: true, revision: revision)
                .equatable()
                .opacity(min(1, 1.8 * t))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

/// Draws the grid shifted down by `delta` × (target − phase); only the phase animates (see glideScroll).
struct GlideShift: ViewModifier, Animatable {
    var phase: Double
    let target: Double
    let delta: CGFloat
    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    func body(content: Content) -> some View {
        content.offset(y: delta * CGFloat(min(1, max(0, target - phase))))
    }
}

/// One column change's crossfade: the copied cards (screen positions), how much the cards grow (new
/// width ÷ old), and the point both layers scale around, on screen and in the grid's own coordinates.
struct GridCrossfade {
    let id = UUID()
    let cards: [GhostCard]
    let scale: CGFloat
    let pivot: CGPoint
    let contentPivot: CGPoint
}

/// Pure decision for a column-count crossfade: scales around the anchor card when its width changes,
/// or runs a neutral-scale (1×) crossfade whenever any other visible card changed (e.g. Mosaic/Justified
/// where the top row kept the same width while lower rows resized). Skips animation only if zero visible
/// cards changed frame.
struct CrossfadePlan: Equatable {
    let shouldAnimate: Bool
    let scale: CGFloat
    let pivot: CGPoint

    static func compute(
        old: [CGRect],
        new: [CGRect],
        anchorIndex i: Int,
        oldScroll: CGFloat,
        newScroll: CGFloat,
        padX: CGFloat,
        padY: CGFloat,
        viewportHeight: CGFloat
    ) -> CrossfadePlan {
        guard i >= 0, i < old.count, old.count == new.count else {
            return CrossfadePlan(shouldAnimate: false, scale: 1, pivot: .zero)
        }
        let o = old[i].offsetBy(dx: padX, dy: padY - oldScroll)
        let n = new[i].offsetBy(dx: padX, dy: padY - newScroll)
        let k = n.width / max(o.width, 1)
        if abs(1 - k) > 0.01 {
            let pivot = CGPoint(
                x: (n.minX - k * o.minX) / (1 - k),
                y: (n.minY - k * o.minY) / (1 - k)
            )
            return CrossfadePlan(shouldAnimate: true, scale: k, pivot: pivot)
        }
        @inline(__always)
        func cardChangedInViewport(_ idx: Int) -> Bool {
            let a = old[idx].offsetBy(dx: padX, dy: padY - oldScroll)
            let b = new[idx].offsetBy(dx: padX, dy: padY - newScroll)
            let visibleBefore = a.maxY > 0 && a.minY < viewportHeight
            let visibleAfter = b.maxY > 0 && b.minY < viewportHeight
            guard visibleBefore || visibleAfter else { return false }
            return abs(a.minX - b.minX) > 0.5
                || abs(a.minY - b.minY) > 0.5
                || abs(a.width - b.width) > 0.5
                || abs(a.height - b.height) > 0.5
        }
        // Check a local window around the anchor card first so deep-scroll folders return in O(1).
        let localStart = max(0, i - 64)
        let localEnd = min(old.count, i + 256)
        for idx in localStart..<localEnd where cardChangedInViewport(idx) {
            return CrossfadePlan(shouldAnimate: true, scale: 1, pivot: .zero)
        }
        for idx in 0..<localStart where cardChangedInViewport(idx) {
            return CrossfadePlan(shouldAnimate: true, scale: 1, pivot: .zero)
        }
        for idx in localEnd..<old.count where cardChangedInViewport(idx) {
            return CrossfadePlan(shouldAnimate: true, scale: 1, pivot: .zero)
        }
        return CrossfadePlan(shouldAnimate: false, scale: 1, pivot: .zero)
    }

    /// Vertical offscreen margin (in pt) for outgoing snapshot cards so shrinking (`scale < 1`)
    /// never pulls an empty bottom or top edge into the viewport mid-dissolve.
    static func ghostReach(scale: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard scale < 1 else { return 60 }
        let needed = ((1 / max(scale, 0.25)) - 1) * viewportHeight + 80
        return min(max(60, needed), viewportHeight * 1.2)
    }

    /// Smoothstep dissolve for the outgoing snapshot layer: holds solid briefly as scale starts,
    /// melts smoothly through the middle with zero brightness dip, and lands at 0.
    static func outgoingOpacity(progress t: CGFloat) -> Double {
        let clamped = min(1, max(0, t))
        let smooth = clamped * clamped * (3 - 2 * clamped)
        return Double(1 - smooth)
    }
}

/// How far a crossfade has got (0 → 1) from an up-counting phase (see GlideShift).
private func crossfadeProgress(phase: Double, target: Double) -> CGFloat {
    CGFloat(1 - min(1, max(0, target - phase)))
}

private func scaled(about p: CGPoint, by s: CGFloat) -> CGAffineTransform {
    CGAffineTransform(translationX: p.x, y: p.y).scaledBy(x: s, y: s).translatedBy(x: -p.x, y: -p.y)
}

/// The real grid during a crossfade: stays at 100% full opacity from frame 0 underneath the dissolving
/// outgoing snapshot (zero brightness dip / flash), scaling from `1 ÷ growth` to `1` in lockstep.
struct GridFadeIn: ViewModifier, Animatable {
    var phase: Double
    let target: Double
    let scale: CGFloat
    let pivot: CGPoint
    let active: Bool
    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    func body(content: Content) -> some View {
        let t = crossfadeProgress(phase: phase, target: target)
        let s = (1 + (scale - 1) * t) / scale
        content
            .transformEffect(active && scale != 1 ? scaled(about: pivot, by: s) : .identity)
    }
}

/// Static snapshot cards for `GhostGrid`, isolated via `Equatable` (O(1) UUID check) so every 60–120fps
/// scale/dissolve frame updates only `.transformEffect` and `.opacity` with zero `ForEach` rebuilds.
private struct GhostGridCardsLayer: View, Equatable {
    let id: UUID
    let cards: [GhostCard]

    nonisolated static func == (lhs: GhostGridCardsLayer, rhs: GhostGridCardsLayer) -> Bool {
        lhs.id == rhs.id
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(cards) { card in
                Group {
                    if let image = card.image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        StudioTheme.bgSurface
                    }
                }
                .frame(width: card.rect.width, height: card.rect.height)
                .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                        .stroke(card.selected ? StudioTheme.accentFocus : Color.white.opacity(0.06),
                                lineWidth: card.selected ? 2 : 1)
                )
                .offset(x: card.rect.minX, y: card.rect.minY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The copy of the old grid, pinned over the screen as one solid composited sheet (opaque canvas
/// behind the old cards so new cards never bleed through gaps): scales in lockstep and dissolves away.
struct GhostGrid: View, Animatable {
    let fade: GridCrossfade
    var phase: Double
    let target: Double
    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    var body: some View {
        let t = crossfadeProgress(phase: phase, target: target)
        GhostGridCardsLayer(id: fade.id, cards: fade.cards)
            .equatable()
            .transformEffect(fade.scale == 1 ? .identity : scaled(about: fade.pivot, by: 1 + (fade.scale - 1) * t))
            .background(StudioTheme.bgCanvas)
            .compositingGroup()
            .opacity(CrossfadePlan.outgoingOpacity(progress: t))
            .clipped()
    }
}

/// Motion shared by everything that changes the layout (menu, shortcut, the grid's own glide and scroll).
enum GridMotion {
    /// A layout switch glides: cards ease in briefly, then decelerate over a long, soft landing (CSS's
    /// standard "ease" curve, 0.55s). Not a strong ease-in-out: it holds still, then whips through the
    /// middle at ~3× average speed and brakes, which the owner felt as "a bungee cord snapping" (v0.5.137).
    /// No bounce: the menu's springy animation (damping 0.78) once overshot by tens of points (v0.5.122),
    /// and a critically damped spring started at full speed. With Reduce Motion on, the switch is instant.
    static var layoutChange: Animation {
        reduceMotion ? .linear(duration: 0) : .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.55)
    }
    /// Cards that fade during a layout switch: entering and leaving take a strong ease-out, same length.
    static var layoutFade: Animation {
        reduceMotion ? .linear(duration: 0) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.55)
    }
    private static var reduceMotion: Bool { StudioMotion.shouldReduceMotion }
    /// A column change's scale and crossfade: quick and calm, no overshoot (iPhone Photos' is about 0.3s).
    /// Under Reduce Motion, dissolves opacity calmly over 0.16s with zero scale (matching `NativeGridTransitions.swift`).
    static var crossfade: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 1)
    }

    /// Emil Kowalski strong ease-out (140ms) for sidebar target highlights, destination outlines,
    /// and bottom-center drop action pills. Instantaneous / fade-only under Reduce Motion.
    static var dragHighlight: Animation {
        reduceMotion ? .easeOut(duration: 0.10) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.14)
    }

    /// Card pickup elevation (180ms strong ease-out). Disabled under Reduce Motion.
    static var dragPickup: Animation? {
        reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.18)
    }

    /// Smooth, interruptible shrink/bloom when dragging a card across the sidebar edge.
    /// Critically damped (no overshoot, zero starting snap) while mouse tracking stays 1:1 instant.
    static var sidebarShrink: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 1.0)
    }

    /// Calm, zero-overshoot landing when releasing a carried card back onto the board (CSS ease, 400ms).
    /// Replaces the snappy underdamped `reorderMotion` spring on release so the 1.5° lift tilt glides
    /// smoothly to 0° all the way into touchdown instead of snapping straight mid-air (v0.5.338).
    static let dragSettleDuration: Double = 0.40
    static var dragSettle: Animation {
        reduceMotion ? .linear(duration: 0) : .timingCurve(0.25, 0.1, 0.25, 1, duration: dragSettleDuration)
    }

    /// Calm 160ms arrival fade when dropped items appear in a destination window.
    static var dropArrival: Animation {
        reduceMotion ? .easeOut(duration: 0.10) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.16)
    }

    /// Spring-loaded hover dwell before expanding a collapsed sidebar folder (macOS standard).
    static let springLoadDwellMilliseconds: Int = 650
}
