import AppKit
import Foundation
import QuartzCore

/// Exact Core Animation curve table mirroring `GridMotion` (SwiftUI) mathematically so every native grid
/// animation (layout glide, column crossfade, reorder, Mosaic −/+, folder reveal) shares identical feel.
@MainActor
enum NativeGridMotionCurves {
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// SwiftUI `.spring(response: r, dampingFraction: d)` -> exact `CASpringAnimation` stiffness/damping.
    nonisolated static func springConstants(response: Double, dampingFraction: Double) -> (stiffness: CGFloat, damping: CGFloat) {
        let r = max(0.05, response)
        let stiffness = pow(2.0 * Double.pi / r, 2.0)
        let damping = 4.0 * Double.pi * dampingFraction / r
        return (CGFloat(stiffness), CGFloat(damping))
    }

    static func makeSpring(keyPath: String, response: Double, dampingFraction: Double) -> CASpringAnimation {
        let (stiffness, damping) = springConstants(response: response, dampingFraction: dampingFraction)
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1.0
        anim.stiffness = stiffness
        anim.damping = damping
        anim.initialVelocity = 0.0
        anim.duration = anim.settlingDuration
        return anim
    }

    /// Layout switch glide (CSS ease, 0.55s).
    static let layoutEase = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
    static let layoutDuration: CFTimeInterval = 0.55

    /// Strong ease-out (Emil Kowalski / layout fade, 0.55s).
    static let layoutFadeCurve = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

    /// Folder reveal curve (0.18s).
    static let revealCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    static let revealDuration: CFTimeInterval = 0.18

    /// Column crossfade spring (response: 0.34, dampingFraction: 1.0 — critically damped).
    static let crossfadeResponse: Double = 0.34
    static let crossfadeDamping: Double = 1.0

    /// Reorder & Mosaic −/+ spring (response: 0.40, dampingFraction: 0.90).
    static let reflowResponse: Double = 0.40
    static let reflowDamping: Double = 0.90
}

/// Manages viewport-pinned Core Animation ghosts and tile-layer animations for `NativeGridScrollView`,
/// retaining any borrowed `IOSurface` leases until the transition completes or cancels.
@MainActor
final class NativeGridTransitionController {
    let overlayLayer: CALayer = {
        let l = CALayer()
        l.actions = NativeGridTileLayer.noActions
        l.masksToBounds = true
        l.isGeometryFlipped = true
        l.zPosition = 400
        return l
    }()

    private var retainedGhostLeases: [MetalASTCDecoder.SurfaceLease] = []
    private nonisolated(unsafe) var cleanupWorkItem: DispatchWorkItem?
    private var activeCrossfadeTarget: CALayer?
    var isCrossfading: Bool = false

    deinit {
        cleanupWorkItem?.cancel()
    }

    func updateOverlayBounds(_ rect: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.frame = rect
        CATransaction.commit()
    }

    func cancelAll() {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        isCrossfading = false
        if let target = activeCrossfadeTarget {
            target.removeAnimation(forKey: "nativeCrossfadeScale")
            target.transform = CATransform3DIdentity
            activeCrossfadeTarget = nil
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        CATransaction.commit()

        let leases = retainedGhostLeases
        retainedGhostLeases.removeAll(keepingCapacity: true)
        for lease in leases {
            lease.releaseAfterTransaction()
        }
    }

    /// Runs the Apple Photos–style column crossfade: outgoing snapshot scales `1 -> scale` around `plan.pivot`
    /// while smoothly dissolving `1 -> 0`, and the live `tilesContainerLayer` scales `1/scale -> 1` around
    /// `contentPivot` on the exact same critically damped spring (zero brightness dip).
    func runCrossfade(
        ghostSnapshots: [(layer: CALayer, lease: MetalASTCDecoder.SurfaceLease?)],
        plan: CrossfadePlan,
        contentPivot: CGPoint,
        tilesContainerLayer: CALayer,
        viewportSize: CGSize
    ) {
        cancelAll()
        guard plan.shouldAnimate, !ghostSnapshots.isEmpty else {
            for snap in ghostSnapshots { snap.lease?.releaseAfterTransaction() }
            return
        }

        if NativeGridMotionCurves.reduceMotion {
            // Reduce Motion: brief calm opacity dissolve with zero scaling.
            let container = CALayer()
            container.actions = NativeGridTileLayer.noActions
            container.frame = CGRect(origin: .zero, size: viewportSize)
            for snap in ghostSnapshots {
                container.addSublayer(snap.layer)
                if let lease = snap.lease { retainedGhostLeases.append(lease) }
            }
            overlayLayer.addSublayer(container)
            isCrossfading = true

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1.0
            fade.toValue = 0.0
            fade.duration = 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            container.add(fade, forKey: "reduceCrossfade")
            scheduleCleanup(after: 0.18)
            return
        }

        let container = CALayer()
        container.actions = NativeGridTileLayer.noActions
        container.frame = CGRect(origin: .zero, size: viewportSize)
        for snap in ghostSnapshots {
            container.addSublayer(snap.layer)
            if let lease = snap.lease { retainedGhostLeases.append(lease) }
        }
        overlayLayer.addSublayer(container)
        isCrossfading = true
        activeCrossfadeTarget = tilesContainerLayer

        let k = max(0.2, min(5.0, plan.scale))
        let outTransformEnd = scaleAboutPivot(pivot: plan.pivot, scale: k, layerBounds: container.bounds)
        let inTransformStart = scaleAboutPivot(pivot: contentPivot, scale: 1.0 / k, layerBounds: tilesContainerLayer.bounds)

        let outScale = NativeGridMotionCurves.makeSpring(
            keyPath: "transform",
            response: NativeGridMotionCurves.crossfadeResponse,
            dampingFraction: NativeGridMotionCurves.crossfadeDamping
        )
        outScale.fromValue = CATransform3DIdentity
        outScale.toValue = outTransformEnd
        outScale.fillMode = .forwards
        outScale.isRemovedOnCompletion = false

        // Smoothstep dissolve matching `CrossfadePlan.outgoingOpacity` (holds briefly, melts cleanly).
        let outOpacity = CAKeyframeAnimation(keyPath: "opacity")
        let steps = 12
        var values: [Double] = []
        var times: [NSNumber] = []
        for s in 0...steps {
            let t = CGFloat(s) / CGFloat(steps)
            values.append(CrossfadePlan.outgoingOpacity(progress: t))
            times.append(NSNumber(value: Double(t)))
        }
        outOpacity.values = values
        outOpacity.keyTimes = times
        outOpacity.duration = min(0.45, outScale.settlingDuration * 0.72)
        outOpacity.fillMode = .forwards
        outOpacity.isRemovedOnCompletion = false

        let inScale = NativeGridMotionCurves.makeSpring(
            keyPath: "transform",
            response: NativeGridMotionCurves.crossfadeResponse,
            dampingFraction: NativeGridMotionCurves.crossfadeDamping
        )
        inScale.fromValue = inTransformStart
        inScale.toValue = CATransform3DIdentity

        container.add(outScale, forKey: "crossfadeOutScale")
        container.add(outOpacity, forKey: "crossfadeOutOpacity")
        tilesContainerLayer.add(inScale, forKey: "nativeCrossfadeScale")

        scheduleCleanup(after: min(0.55, max(0.36, outScale.settlingDuration)))
    }

    /// Layout mode glide: cards present on screen both before and after glide smoothly from old frame to
    /// new frame (0.55s CSS ease); outgoing-only cards fade out in place inside `overlayLayer`.
    func runModeGlide(
        outgoingGhosts: [(layer: CALayer, lease: MetalASTCDecoder.SurfaceLease?)],
        glidingTiles: [(tile: NativeGridTileLayer, oldFrameInDoc: CGRect, newFrameInDoc: CGRect)],
        incomingOnlyTiles: [NativeGridTileLayer],
        viewportSize: CGSize
    ) {
        cancelAll()
        if NativeGridMotionCurves.reduceMotion {
            for snap in outgoingGhosts { snap.lease?.releaseAfterTransaction() }
            return
        }

        if !outgoingGhosts.isEmpty {
            let container = CALayer()
            container.actions = NativeGridTileLayer.noActions
            container.frame = CGRect(origin: .zero, size: viewportSize)
            for snap in outgoingGhosts {
                container.addSublayer(snap.layer)
                if let lease = snap.lease { retainedGhostLeases.append(lease) }
            }
            overlayLayer.addSublayer(container)

            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = NativeGridMotionCurves.layoutDuration
            fadeOut.timingFunction = NativeGridMotionCurves.layoutFadeCurve
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false
            container.add(fadeOut, forKey: "modeFadeOut")
        }

        for entry in glidingTiles {
            let oldCenter = CGPoint(x: entry.oldFrameInDoc.midX, y: entry.oldFrameInDoc.midY)
            let newCenter = CGPoint(x: entry.newFrameInDoc.midX, y: entry.newFrameInDoc.midY)
            if hypot(oldCenter.x - newCenter.x, oldCenter.y - newCenter.y) > 0.5 {
                let pos = CABasicAnimation(keyPath: "position")
                pos.fromValue = NSValue(point: oldCenter)
                pos.toValue = NSValue(point: newCenter)
                pos.duration = NativeGridMotionCurves.layoutDuration
                pos.timingFunction = NativeGridMotionCurves.layoutEase
                entry.tile.add(pos, forKey: "modeGlidePos")
            }
            let sx = entry.oldFrameInDoc.width / max(1, entry.newFrameInDoc.width)
            let sy = entry.oldFrameInDoc.height / max(1, entry.newFrameInDoc.height)
            if abs(sx - 1) > 0.005 || abs(sy - 1) > 0.005 {
                // Scale the entire tile layer as one GPU piece so imageLayer, corners, and border
                // grow/shrink smoothly together instead of snapping to the final size on Frame 0.
                let scaleAnim = CABasicAnimation(keyPath: "transform")
                scaleAnim.fromValue = CATransform3DMakeScale(sx, sy, 1)
                scaleAnim.toValue = CATransform3DIdentity
                scaleAnim.duration = NativeGridMotionCurves.layoutDuration
                scaleAnim.timingFunction = NativeGridMotionCurves.layoutEase
                entry.tile.add(scaleAnim, forKey: "modeGlideScale")
            }
        }

        for tile in incomingOnlyTiles {
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = tile.isHiddenCard ? 0.0 : 1.0
            fadeIn.duration = NativeGridMotionCurves.layoutDuration * 0.65
            fadeIn.timingFunction = NativeGridMotionCurves.layoutFadeCurve
            tile.add(fadeIn, forKey: "modeFadeIn")
        }

        if !outgoingGhosts.isEmpty {
            scheduleCleanup(after: NativeGridMotionCurves.layoutDuration + 0.04)
        }
    }

    /// Smooth spring reflow for drag reorder and Mosaic −/+ size stepping.
    func animateSpringReflow(movedTiles: [(tile: NativeGridTileLayer, oldFrame: CGRect, newFrame: CGRect)]) {
        guard !NativeGridMotionCurves.reduceMotion, !movedTiles.isEmpty else { return }
        for entry in movedTiles {
            let dx = entry.oldFrame.midX - entry.newFrame.midX
            let dy = entry.oldFrame.midY - entry.newFrame.midY
            if hypot(dx, dy) > 0.5 {
                let anim = NativeGridMotionCurves.makeSpring(
                    keyPath: "position",
                    response: NativeGridMotionCurves.reflowResponse,
                    dampingFraction: NativeGridMotionCurves.reflowDamping
                )
                anim.fromValue = NSValue(point: CGPoint(x: entry.oldFrame.midX, y: entry.oldFrame.midY))
                anim.toValue = NSValue(point: CGPoint(x: entry.newFrame.midX, y: entry.newFrame.midY))
                entry.tile.add(anim, forKey: "springReflowPos")
            }
            let sx = entry.oldFrame.width / max(1, entry.newFrame.width)
            let sy = entry.oldFrame.height / max(1, entry.newFrame.height)
            if abs(sx - 1) > 0.005 || abs(sy - 1) > 0.005 {
                let anim = NativeGridMotionCurves.makeSpring(
                    keyPath: "transform",
                    response: NativeGridMotionCurves.reflowResponse,
                    dampingFraction: NativeGridMotionCurves.reflowDamping
                )
                anim.fromValue = CATransform3DMakeScale(sx, sy, 1)
                anim.toValue = CATransform3DIdentity
                entry.tile.add(anim, forKey: "springReflowScale")
            }
        }
    }

    /// Whole-grid folder/sort reveal animation matching `GridRevealModifier`.
    func runReveal(on tilesContainerLayer: CALayer) {
        let reduce = NativeGridMotionCurves.reduceMotion
        let op = CABasicAnimation(keyPath: "opacity")
        op.fromValue = reduce ? 0.65 : 0.28
        op.toValue = 1.0
        op.duration = reduce ? 0.12 : NativeGridMotionCurves.revealDuration
        op.timingFunction = reduce ? CAMediaTimingFunction(name: .easeOut) : NativeGridMotionCurves.revealCurve
        tilesContainerLayer.add(op, forKey: "gridRevealOpacity")

        if !reduce {
            let rise = CABasicAnimation(keyPath: "transform.translation.y")
            rise.fromValue = 4.0
            rise.toValue = 0.0
            rise.duration = NativeGridMotionCurves.revealDuration
            rise.timingFunction = NativeGridMotionCurves.revealCurve
            tilesContainerLayer.add(rise, forKey: "gridRevealRise")
        }
    }

    private func scheduleCleanup(after seconds: TimeInterval) {
        cleanupWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.cancelAll()
        }
        cleanupWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// Computes a `CATransform3D` scaling around `pivot` in the layer's coordinate space (accounting for
    /// `CALayer`'s default `(0.5, 0.5)` anchor point).
    private func scaleAboutPivot(pivot: CGPoint, scale: CGFloat, layerBounds: CGRect) -> CATransform3D {
        let center = CGPoint(x: layerBounds.midX, y: layerBounds.midY)
        let dx = pivot.x - center.x
        let dy = pivot.y - center.y
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, dx, dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -dx, -dy, 0)
        return t
    }
}
