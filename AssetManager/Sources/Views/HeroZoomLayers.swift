import AppKit
import SwiftUI

/// Draws the flying picture above the whole window using a single **persistent** GPU `CALayer`
/// animated by Core Animation (`CAAnimationGroup` on `position`, `bounds`, and `cornerRadius`)
/// completely off the main thread — zero AppKit view allocation/teardown on open or close.
struct HeroZoomLayer: View {
    let zoom: HeroZoom?
    var upgradedImage: NSImage? = nil
    let onComplete: (UUID) -> Void

    var body: some View {
        GeometryReader { geo in
            HeroOverlayRepresentable(
                zoom: zoom,
                image: upgradedImage ?? zoom?.image,
                containerSize: geo.size,
                origin: geo.frame(in: .global).origin,
                onComplete: onComplete
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private struct HeroOverlayRepresentable: NSViewRepresentable {
    let zoom: HeroZoom?
    let image: NSImage?
    let containerSize: CGSize
    let origin: CGPoint
    let onComplete: (UUID) -> Void

    func makeNSView(context: Context) -> HeroLayerHostView {
        let view = HeroLayerHostView()
        if let zoom, let image {
            view.apply(zoom: zoom, image: image, containerSize: containerSize, origin: origin, onComplete: onComplete)
        } else {
            view.resetToIdle()
        }
        return view
    }

    func updateNSView(_ nsView: HeroLayerHostView, context: Context) {
        if let zoom, let image {
            nsView.apply(zoom: zoom, image: image, containerSize: containerSize, origin: origin, onComplete: onComplete)
        } else {
            nsView.resetToIdle()
        }
    }
}

/// Isolated observer containers so `MainWindowView.body` never re-evaluates on `heroZoom` changes
/// and the GPU backdrop + flight host views stay pre-warmed across the lifetime of the window.
struct HeroBackdropOverlay: View {
    let library: LibraryStore

    var body: some View {
        ZStack {
            if let hero = library.heroZoom {
                HeroCardGap(rect: hero.cardRect, clipRect: hero.cardClipRect)
                    .transition(.identity)
            }
            HeroBackdropLayer(zoom: library.heroZoom, keepAliveForLightbox: library.lightboxAssetID != nil)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .allowsHitTesting(false)
    }
}

struct HeroFlightOverlay: View {
    let library: LibraryStore

    var body: some View {
        HeroZoomLayer(
            zoom: library.heroZoom,
            upgradedImage: library.heroZoomImage,
            onComplete: { library.completeHeroFlight(token: $0) }
        )
    }
}

struct LightboxOverlayContainer: View {
    let library: LibraryStore

    var body: some View {
        ZStack {
            if library.lightboxAssetID != nil, let activeLightbox = library.lightboxAsset {
                LightboxView(asset: activeLightbox, library: library)
                    .transition(.opacity)
            }
        }
        .animation(
            library.lightboxAssetID != nil
                ? (library.pendingHeroOpen != nil || library.heroZoom != nil ? HeroZoom.backdropFade : .easeOut(duration: 0.15))
                : (library.heroZoom != nil ? HeroZoom.backdropCloseFade : .easeOut(duration: 0.15)),
            value: library.lightboxAssetID != nil
        )
    }
}

/// Full-window AppKit host holding one `CALayer` (`imageLayer`) animated directly on macOS's
/// Core Animation GPU render server, sharing `ZoomableImageScrollView.configureLayerFiltering`
/// so the flying zoom image and settled viewer image render through the exact same trilinear filter.
final class HeroLayerHostView: NSView {
    static let selectionStrokeWidth: CGFloat = 2.0
    private static let titleScrimHeight: CGFloat = 27
    private static let accentFocusCGColor = NSColor(srgbRed: 232.0 / 255.0, green: 232.0 / 255.0, blue: 238.0 / 255.0, alpha: 1.0).cgColor

    let imageLayer = CALayer()
    /// Sibling overlay layer for the card's `2pt` centered selection stroke (matching SwiftUI's
    /// `RoundedRectangle(cornerRadius: 6).stroke(accentFocus, lineWidth: 2)` — `1pt` outside and `1pt`
    /// inside `imageLayer.bounds`, never clipped by `masksToBounds`, so close handoff has zero border nudge).
    let borderLayer = CALayer()
    private let titleScrimLayer = CALayer()
    private let titleTextLayer = CATextLayer()
    private var currentImage: NSImage?
    private var lastFlightID: UUID?
    private var lastAppliedToken: UUID?
    private var isIdle = true

    static func borderBounds(for imageBounds: CGRect) -> CGRect {
        let expand = selectionStrokeWidth / 2
        return CGRect(x: 0, y: 0, width: imageBounds.width + expand * 2, height: imageBounds.height + expand * 2)
    }

    static func borderCornerRadius(for imageRadius: CGFloat) -> CGFloat {
        imageRadius + selectionStrokeWidth / 2
    }

    /// Snaps the 4 outer edges (`minX`, `maxX`, `minY`, `maxY`) to Retina pixels instead of snapping
    /// `width` and `midX` separately. For odd-pixel widths/heights (e.g. `241.5pt` = `483px`), snapping
    /// `midX` shifts the layer by `+0.5px` right / `−0.5px` up, causing a 1px right-edge catch on landing.
    static func layerGeometry(
        for rect: CGRect,
        containerHeight: CGFloat,
        origin: CGPoint,
        scale: CGFloat
    ) -> (bounds: CGRect, position: CGPoint) {
        let snap: (CGFloat) -> CGFloat = { ($0 * scale).rounded() / scale }
        let minX = snap(rect.minX - origin.x)
        let maxX = snap(rect.maxX - origin.x)
        let minY = snap(containerHeight - (rect.maxY - origin.y))
        let maxY = snap(containerHeight - (rect.minY - origin.y))
        let width = max(1, maxX - minX)
        let height = max(1, maxY - minY)
        return (
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            position: CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        )
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayer()
    }

    private var currentBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func syncBackingScale(_ scale: CGFloat) {
        imageLayer.contentsScale = scale
        borderLayer.contentsScale = scale
        titleScrimLayer.contentsScale = scale
        titleTextLayer.contentsScale = scale
    }

    private static func makeFlightGroup(animations: [CAAnimation], syncBeginTime: CFTimeInterval) -> CAAnimationGroup {
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = HeroZoom.flightDuration
        if syncBeginTime > 0 {
            group.beginTime = syncBeginTime
            group.fillMode = .backwards
        }
        group.isRemovedOnCompletion = true
        return group
    }

    private func setupLayer() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspectFill)
        imageLayer.masksToBounds = true
        imageLayer.cornerCurve = .continuous
        imageLayer.allowsEdgeAntialiasing = true
        imageLayer.isHidden = true

        titleScrimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        titleScrimLayer.opacity = 0
        titleScrimLayer.isHidden = true
        titleScrimLayer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]

        titleTextLayer.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleTextLayer.fontSize = 11
        titleTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
        titleTextLayer.truncationMode = .middle
        titleTextLayer.alignmentMode = .left
        titleTextLayer.isWrapped = false
        titleTextLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]

        titleScrimLayer.addSublayer(titleTextLayer)
        imageLayer.addSublayer(titleScrimLayer)
        layer?.addSublayer(imageLayer)

        borderLayer.backgroundColor = nil
        borderLayer.borderWidth = Self.selectionStrokeWidth
        borderLayer.borderColor = Self.accentFocusCGColor
        borderLayer.cornerCurve = .continuous
        borderLayer.allowsEdgeAntialiasing = true
        borderLayer.opacity = 0
        borderLayer.isHidden = true
        borderLayer.actions = [
            "opacity": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "frame": NSNull(), "cornerRadius": NSNull(), "borderColor": NSNull(),
            "borderWidth": NSNull(), "hidden": NSNull()
        ]
        layer?.addSublayer(borderLayer)
        syncBackingScale(currentBackingScale)
    }

    /// Hides the persistent GPU layers and releases the full-res image reference between flights.
    func resetToIdle() {
        guard !isIdle else { return }
        isIdle = true
        lastFlightID = nil
        lastAppliedToken = nil
        currentImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.removeAllAnimations()
        borderLayer.removeAllAnimations()
        titleScrimLayer.removeAllAnimations()
        imageLayer.isHidden = true
        borderLayer.isHidden = true
        titleScrimLayer.isHidden = true
        borderLayer.opacity = 0
        titleScrimLayer.opacity = 0
        imageLayer.contents = nil
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScale(currentBackingScale)
    }

    private func layoutTitleScrim(forWidth width: CGFloat, text: String?) {
        guard let text, !text.isEmpty, width > 30 else {
            titleScrimLayer.isHidden = true
            return
        }
        let barH = Self.titleScrimHeight
        titleScrimLayer.isHidden = false
        titleScrimLayer.bounds = CGRect(x: 0, y: 0, width: width, height: barH)
        titleScrimLayer.position = CGPoint(x: width / 2, y: barH / 2)
        titleTextLayer.string = text
        titleTextLayer.frame = CGRect(x: 10, y: 6, width: max(1, width - 20), height: 15)
    }

    func apply(zoom: HeroZoom, image: NSImage, containerSize: CGSize, origin: CGPoint, onComplete: @escaping (UUID) -> Void) {
        isIdle = false
        let scale = currentBackingScale
        let endGeom = Self.layerGeometry(for: zoom.rect, containerHeight: containerSize.height, origin: origin, scale: scale)
        let endBounds = endGeom.bounds
        let endPos = endGeom.position
        let endRadius = max(0, zoom.cornerRadius)

        let isNewFlight = lastFlightID != zoom.flightID
        if isNewFlight {
            lastFlightID = zoom.flightID
            lastAppliedToken = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.removeAllAnimations()
            borderLayer.removeAllAnimations()
            titleScrimLayer.removeAllAnimations()
            imageLayer.isHidden = false
            CATransaction.commit()
        }

        // Hold one steady GPU texture during an active flight so nothing can re-upload or flash mid-glide.
        let isFlying = !isNewFlight && imageLayer.animation(forKey: "heroFlight") != nil
        let needsTextureSwap = (currentImage !== image && (!isFlying || currentImage == nil)) || imageLayer.contents == nil
        if needsTextureSwap || imageLayer.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if imageLayer.contentsScale != scale {
                syncBackingScale(scale)
            }
            if needsTextureSwap {
                currentImage = image
                imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? image
            }
            CATransaction.commit()
        }

        guard lastAppliedToken != zoom.token else { return }
        lastAppliedToken = zoom.token

        if !zoom.isAnimated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.removeAnimation(forKey: "heroFlight")
            borderLayer.removeAnimation(forKey: "borderFlight")
            titleScrimLayer.removeAnimation(forKey: "titleFade")
            imageLayer.bounds = endBounds
            imageLayer.position = endPos
            imageLayer.cornerRadius = endRadius
            if zoom.isOpening {
                borderLayer.bounds = Self.borderBounds(for: endBounds)
                borderLayer.position = endPos
                borderLayer.cornerRadius = Self.borderCornerRadius(for: endRadius)
                borderLayer.opacity = 1.0
                borderLayer.isHidden = false
            } else {
                borderLayer.opacity = 0.0
                borderLayer.isHidden = true
            }
            if zoom.isOpening, let title = zoom.titleText {
                layoutTitleScrim(forWidth: endBounds.width, text: title)
                titleScrimLayer.opacity = 1
            } else {
                titleScrimLayer.isHidden = true
                titleScrimLayer.opacity = 0
            }
            CATransaction.commit()
            return
        }

        // Mid-flight reversal reads live GPU presentation; fresh flights use exact `fromRect` with 1-frame lead.
        let isReversal = imageLayer.animation(forKey: "heroFlight") != nil
        let startBounds: CGRect
        let startPos: CGPoint
        let startRadius: CGFloat
        if isReversal, let presentation = imageLayer.presentation() {
            startBounds = presentation.bounds
            startPos = presentation.position
            startRadius = presentation.cornerRadius
        } else {
            let startGeom = Self.layerGeometry(for: zoom.fromRect, containerHeight: containerSize.height, origin: origin, scale: scale)
            startBounds = startGeom.bounds
            startPos = startGeom.position
            startRadius = max(0, zoom.fromCornerRadius)
        }

        let posAnim = HeroZoom.makeFlightAnimation(keyPath: "position", from: NSValue(point: startPos), to: NSValue(point: endPos))
        let boundsAnim = HeroZoom.makeFlightAnimation(keyPath: "bounds", from: NSValue(rect: startBounds), to: NSValue(rect: endBounds))
        let radiusAnim = HeroZoom.makeFlightAnimation(keyPath: "cornerRadius", from: startRadius, to: endRadius)

        let syncBeginTime: CFTimeInterval = isReversal
            ? 0
            : (imageLayer.convertTime(CACurrentMediaTime(), from: nil) + HeroZoom.ChromeTiming.flightBeginLead)

        let group = Self.makeFlightGroup(animations: [posAnim, boundsAnim, radiusAnim], syncBeginTime: syncBeginTime)

        let flightToken = zoom.token
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            DispatchQueue.main.async {
                onComplete(flightToken)
            }
        }
        imageLayer.removeAnimation(forKey: "heroFlight")
        borderLayer.removeAnimation(forKey: "borderFlight")
        imageLayer.bounds = endBounds
        imageLayer.position = endPos
        imageLayer.cornerRadius = endRadius
        imageLayer.add(group, forKey: "heroFlight")

        // On open lift-off, hide the 2pt white selection ring immediately so it never ghosts across
        // neighboring cards (matching Apple Photos). On close, keep the photo borderless until it is
        // ~98% home in its own slot (`closeScrimDelay`), then fade the centered 2pt ring into place.
        if zoom.isOpening {
            borderLayer.opacity = 0
            borderLayer.isHidden = true
        } else {
            let borderStartBounds: CGRect
            let borderStartPos: CGPoint
            let borderStartRadius: CGFloat
            let borderStartOpacity: Float
            if isReversal, !borderLayer.isHidden, let bp = borderLayer.presentation() {
                borderStartBounds = bp.bounds
                borderStartPos = bp.position
                borderStartRadius = bp.cornerRadius
                borderStartOpacity = bp.opacity
            } else {
                borderStartBounds = Self.borderBounds(for: startBounds)
                borderStartPos = startPos
                borderStartRadius = Self.borderCornerRadius(for: startRadius)
                borderStartOpacity = 0.0
            }
            let endBorderBounds = Self.borderBounds(for: endBounds)
            let endBorderRadius = Self.borderCornerRadius(for: endRadius)
            borderLayer.isHidden = false
            borderLayer.bounds = endBorderBounds
            borderLayer.position = endPos
            borderLayer.cornerRadius = endBorderRadius
            borderLayer.opacity = 1
            let borderPosAnim = HeroZoom.makeFlightAnimation(keyPath: "position", from: NSValue(point: borderStartPos), to: NSValue(point: endPos))
            let borderBoundsAnim = HeroZoom.makeFlightAnimation(keyPath: "bounds", from: NSValue(rect: borderStartBounds), to: NSValue(rect: endBorderBounds))
            let borderRadiusAnim = HeroZoom.makeFlightAnimation(keyPath: "cornerRadius", from: borderStartRadius, to: endBorderRadius)
            let borderFade = CABasicAnimation(keyPath: "opacity")
            borderFade.fromValue = borderStartOpacity
            borderFade.toValue = Float(1.0)
            borderFade.beginTime = (isReversal && borderStartOpacity > 0.01) ? 0 : HeroZoom.ChromeTiming.closeScrimDelay
            borderFade.duration = HeroZoom.ChromeTiming.closeScrimDuration
            borderFade.fillMode = .both
            borderFade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            let borderGroup = Self.makeFlightGroup(
                animations: [borderPosAnim, borderBoundsAnim, borderRadiusAnim, borderFade],
                syncBeginTime: syncBeginTime
            )
            borderLayer.add(borderGroup, forKey: "borderFlight")
        }

        // Smoothly dissolve the card's bottom title bar while tracking card width on the exact same spring
        // (fades out on open lift-off, and fades smoothly back in once home in its slot on close).
        if let title = zoom.titleText, !title.isEmpty {
            let barH = Self.titleScrimHeight
            let scrimStartBounds: CGRect
            let scrimStartPos: CGPoint
            let scrimStartOpacity: Float
            if isReversal, let sp = titleScrimLayer.presentation() {
                scrimStartBounds = sp.bounds
                scrimStartPos = sp.position
                scrimStartOpacity = sp.opacity
            } else {
                scrimStartBounds = CGRect(x: 0, y: 0, width: startBounds.width, height: barH)
                scrimStartPos = CGPoint(x: startBounds.width / 2, y: barH / 2)
                scrimStartOpacity = zoom.isOpening ? 1.0 : 0.0
            }
            layoutTitleScrim(forWidth: endBounds.width, text: title)
            titleScrimLayer.removeAnimation(forKey: "titleFade")

            let scrimBounds = HeroZoom.makeFlightAnimation(
                keyPath: "bounds",
                from: NSValue(rect: scrimStartBounds),
                to: NSValue(rect: CGRect(x: 0, y: 0, width: endBounds.width, height: barH))
            )
            let scrimPos = HeroZoom.makeFlightAnimation(
                keyPath: "position",
                from: NSValue(point: scrimStartPos),
                to: NSValue(point: CGPoint(x: endBounds.width / 2, y: barH / 2))
            )

            let fade = CABasicAnimation(keyPath: "opacity")
            if zoom.isOpening {
                fade.fromValue = scrimStartOpacity
                fade.toValue = Float(0.0)
                fade.beginTime = 0
                fade.duration = 0.06
                fade.fillMode = .forwards
                titleScrimLayer.opacity = 0
            } else {
                fade.fromValue = scrimStartOpacity
                fade.toValue = Float(1.0)
                fade.beginTime = (isReversal && scrimStartOpacity > 0.01) ? 0 : HeroZoom.ChromeTiming.closeScrimDelay
                fade.duration = HeroZoom.ChromeTiming.closeScrimDuration
                fade.fillMode = .both
                titleScrimLayer.opacity = 1
            }
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

            let scrimGroup = Self.makeFlightGroup(animations: [scrimBounds, scrimPos, fade], syncBeginTime: syncBeginTime)
            titleScrimLayer.add(scrimGroup, forKey: "titleFade")
        } else {
            titleScrimLayer.removeAnimation(forKey: "titleFade")
            titleScrimLayer.isHidden = true
            titleScrimLayer.opacity = 0
        }
        CATransaction.commit()
    }
}

/// A blank patch over the card while its picture is away, drawn under the viewer and clipped to
/// the grid viewport so partially cut-off cards never paint a dark box over the top bar.
struct HeroCardGap: View {
    let rect: CGRect
    let clipRect: CGRect?

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let raw = rect.insetBy(dx: -2, dy: -2)
            let patch = clipRect.map { raw.intersection($0) } ?? raw
            if !patch.isNull, patch.width > 0, patch.height > 0 {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .fill(StudioTheme.bgCanvas)
                    .frame(width: patch.width, height: patch.height)
                    .position(x: patch.midX - origin.x, y: patch.midY - origin.y)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// GPU-driven darkroom backdrop for opening zoom flights, synced to the exact same Core Animation
/// commit and clock as `HeroLayerHostView`. Eliminates the 1–2 frame lag where SwiftUI's heavier
/// `LightboxView` fade hasn't started yet while the zooming photo is already halfway across bright
/// neighboring cards.
struct HeroBackdropLayer: NSViewRepresentable {
    let zoom: HeroZoom?
    var keepAliveForLightbox: Bool = false

    func makeNSView(context: Context) -> HeroBackdropHostView {
        let view = HeroBackdropHostView()
        if let zoom {
            view.apply(zoom: zoom)
        } else {
            view.resetToIdle()
        }
        return view
    }

    func updateNSView(_ nsView: HeroBackdropHostView, context: Context) {
        if let zoom {
            nsView.apply(zoom: zoom)
        } else if keepAliveForLightbox {
            nsView.scheduleDeferredIdleReset()
        } else {
            nsView.resetToIdle()
        }
    }
}

final class HeroBackdropHostView: NSView {
    let backdropLayer = CALayer()
    private var lastFlightID: UUID?
    private var lastAppliedToken: UUID?
    private var pendingIdleReset: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        backdropLayer.backgroundColor = NSColor(srgbRed: 10.0 / 255.0, green: 10.0 / 255.0, blue: 12.0 / 255.0, alpha: 1).cgColor
        backdropLayer.opacity = 0
        backdropLayer.isHidden = true
        backdropLayer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(backdropLayer)
    }

    func resetToIdle() {
        pendingIdleReset?.cancel()
        pendingIdleReset = nil
        guard lastFlightID != nil || lastAppliedToken != nil || !backdropLayer.isHidden || backdropLayer.opacity != 0 else { return }
        lastFlightID = nil
        lastAppliedToken = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.removeAnimation(forKey: "backdropFade")
        backdropLayer.opacity = 0
        backdropLayer.isHidden = true
        CATransaction.commit()
    }

    /// Keeps the opaque GPU backdrop alive behind `LightboxView` (`zIndex 20`) for ~3 frames on open
    /// landing so `LightboxView`'s own `bgDarkroom` is guaranteed committed before this layer hides
    /// (prevents a 1-frame flash of background grid cards through the darkroom).
    func scheduleDeferredIdleReset() {
        guard !backdropLayer.isHidden && backdropLayer.opacity > 0.01 else {
            resetToIdle()
            return
        }
        pendingIdleReset?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.resetToIdle()
        }
        pendingIdleReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
    }

    private func makeBackdropFade(from: Float, to: Float, duration: CFTimeInterval, beginLead: CFTimeInterval = 0) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        if beginLead > 0 {
            fade.beginTime = backdropLayer.convertTime(CACurrentMediaTime(), from: nil) + beginLead
            fade.fillMode = .backwards
        }
        let cp = HeroZoom.ChromeTiming.backdropEaseControlPoints
        fade.timingFunction = CAMediaTimingFunction(
            controlPoints: Float(cp.0), Float(cp.1), Float(cp.2), Float(cp.3)
        )
        fade.isRemovedOnCompletion = true
        return fade
    }

    func apply(zoom: HeroZoom) {
        pendingIdleReset?.cancel()
        pendingIdleReset = nil
        let isNewFlight = lastFlightID != zoom.flightID
        if isNewFlight {
            lastFlightID = zoom.flightID
            lastAppliedToken = nil
        }
        guard lastAppliedToken != zoom.token else { return }
        lastAppliedToken = zoom.token

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        let currentOpacity: Float = isNewFlight ? 0 : (backdropLayer.presentation()?.opacity ?? backdropLayer.opacity)
        backdropLayer.removeAnimation(forKey: "backdropFade")
        guard zoom.isAnimated else {
            backdropLayer.opacity = 0
            backdropLayer.isHidden = true
            CATransaction.commit()
            return
        }
        if !zoom.isOpening {
            // Normal close uses LightboxView's .transition(.opacity); only animate out here if
            // reversing an open mid-flight while this GPU backdrop was already visible.
            if currentOpacity > 0.01 {
                backdropLayer.isHidden = false
                backdropLayer.opacity = 0
                backdropLayer.add(
                    makeBackdropFade(from: currentOpacity, to: 0.0, duration: HeroZoom.ChromeTiming.backdropCloseDuration),
                    forKey: "backdropFade"
                )
            } else {
                backdropLayer.opacity = 0
                backdropLayer.isHidden = true
            }
            CATransaction.commit()
            return
        }
        backdropLayer.isHidden = false
        backdropLayer.opacity = 1.0
        backdropLayer.add(
            makeBackdropFade(
                from: currentOpacity,
                to: 1.0,
                duration: HeroZoom.ChromeTiming.backdropOpenDuration,
                beginLead: currentOpacity < 0.01 ? HeroZoom.ChromeTiming.flightBeginLead : 0
            ),
            forKey: "backdropFade"
        )
        CATransaction.commit()
    }
}
