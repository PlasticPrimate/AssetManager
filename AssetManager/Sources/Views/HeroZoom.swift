import AppKit
import SwiftUI

// Zoom between a grid card and the viewer, like Apple Photos (see ARCHITECTURE "Viewer zoom").
// One picture flies on its own layer above everything; the card and the viewer's own picture hide
// while it flies, so there is never a double. Mouse, Space and Return all zoom (the owner's call).

/// The flying picture. `rect` is in window (SwiftUI global) coordinates.
struct HeroZoom: Equatable {
    let assetID: String
    let image: NSImage
    var rect: CGRect
    var cornerRadius: CGFloat
    /// The picture's size in the viewer. It's drawn once at this size and only scaled and moved
    /// (cheap for the graphics card), instead of being redrawn at a new size every frame.
    let drawSize: CGSize
    /// The card's place, covered by a blank patch while the picture is out of it.
    var cardRect: CGRect
    /// Changes on every retarget, so an older flight finishing can't remove a newer one.
    var token = UUID()

    /// Smooth ease-out-quint for opening: matches a 0.32s critically damped spring's feel while
    /// reaching 0.0px residual at exactly 0.34s (no ~1s invisible spring tail holding back full-res).
    static let openCurve = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.34)
    /// Critically damped (no overshoot) and velocity-preserving for closing / mid-open reversals.
    static let spring = Animation.spring(duration: 0.32, bounce: 0)
    /// The viewer's dark background fades with a strong ease-out, so it's mostly there by mid-flight.
    static let backdropFade = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.25)

    static var isAllowed: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Consistent true aspect ratio shared by `HeroZoom` and `LightboxView.mediaStage` so the flying
    /// copy and the real viewer image always target the exact same rectangle (zero sub-pixel handoff jump).
    static func aspectRatio(for asset: AssetItem, fallbackImage: NSImage) -> CGFloat {
        if let w = asset.pixelWidth, let h = asset.pixelHeight, w > 0, h > 0 {
            return CGFloat(w) / CGFloat(h)
        }
        let s = fallbackImage.size
        if s.width > 0, s.height > 0 {
            return s.width / s.height
        }
        return asset.aspectRatio
    }

    /// Where the viewer draws a picture: fit to the stage minus its margins, rounded to exact half-point
    /// Retina pixel boundaries so `HeroZoomLayer` and `ZoomableImageScrollView` align to 0.0 pixels.
    static func fittedRect(in stage: CGRect, aspect rawAspect: CGFloat, chromeless: Bool) -> CGRect {
        let padV: CGFloat = chromeless ? 0 : 10
        let padH: CGFloat = chromeless ? 0 : 56
        let availW = max(100, stage.width - padH * 2)
        let availH = max(100, stage.height - padV * 2)
        let aspect = max(0.1, rawAspect)
        let rawH = min(availH, availW / aspect)
        let rawW = rawH * aspect
        let w = (rawW * 2).rounded() / 2
        let h = (rawH * 2).rounded() / 2
        let x = ((stage.midX - w / 2) * 2).rounded() / 2
        let y = ((stage.midY - h / 2) * 2).rounded() / 2
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func == (a: HeroZoom, b: HeroZoom) -> Bool {
        a.token == b.token && a.rect == b.rect && a.cornerRadius == b.cornerRadius
    }
}

/// An open that waits for the viewer's first layout, to know where the picture lands.
struct PendingHeroOpen {
    let assetID: String
    let aspect: CGFloat
    let image: NSImage
    let from: CGRect
}

/// Target waiting for `HeroZoomLayer` to actually mount at `from` before starting its animated flight.
struct PendingHeroFlight {
    let assetID: String
    let to: CGRect
    let corner: CGFloat
    let cardRect: CGRect
    let token: UUID
}

/// Reads a card's on-screen window frame from the single grid interaction view at open/close,
/// without per-card AppKit views or per-frame geometry tracking (see "Smoothness rules").
@MainActor
enum TileFrames {
    private static weak var gridView: (NSView & GridCardFrameProviding)?

    static func registerGrid(_ view: NSView & GridCardFrameProviding) {
        gridView = view
    }

    /// The card's frame in window coordinates, if at least `share` of it is showing below the top bar.
    static func visibleFrame(for id: String, share: CGFloat = 0.5) -> CGRect? {
        guard let view = gridView,
              let content = view.window?.contentView,
              let cardRect = view.cardFrameInGrid(for: id) else { return nil }
        let r = view.convert(cardRect, to: nil)
        let frame = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
        let gridArea = view.gridViewportInWindow
            ?? CGRect(x: 0, y: 48, width: content.bounds.width, height: content.bounds.height - 48)
        let shown = frame.intersection(gridArea)
        guard !shown.isNull, shown.width * shown.height >= frame.width * frame.height * share else { return nil }
        return frame
    }
}

/// Implemented by the single grid-level interaction view so HeroZoom can read any card's frame on demand.
@MainActor
protocol GridCardFrameProviding: AnyObject {
    var gridViewportInWindow: CGRect? { get }
    func cardFrameInGrid(for id: String) -> CGRect?
}

extension LibraryStore {
    /// Open the viewer zooming out of the picture's card (fades instead if the card isn't on screen).
    func openLightboxZooming(_ item: AssetItem, cardImage: NSImage?) {
        selectedAssetID = item.id
        if HeroZoom.isAllowed, item.mediaType != .video,
           let image = ThumbnailCache.shared.syncFullImage(for: item)
               ?? ThumbnailCache.shared.syncPreviewImage(for: item)
               ?? cardImage,
           let from = TileFrames.visibleFrame(for: item.id) {
            let aspect = HeroZoom.aspectRatio(for: item, fallbackImage: image)
            pendingHeroOpen = PendingHeroOpen(assetID: item.id, aspect: aspect, image: image, from: from)
        }
        lightboxAssetID = item.id
    }

    /// Called by the viewer once it knows its stage, to start the flight into it.
    func beginHeroOpen(stage: CGRect) {
        guard stage.width >= 100, stage.height >= 100,
              let pending = pendingHeroOpen, pending.assetID == lightboxAssetID else { return }
        pendingHeroOpen = nil
        let to = HeroZoom.fittedRect(in: stage, aspect: pending.aspect, chromeless: false)
        flyHero(assetID: pending.assetID, image: pending.image, from: pending.from, to: to, corner: 0,
                drawSize: to.size, cardRect: pending.from)
    }

    /// Close the viewer, shrinking the picture back into its card. If the open flight is still settling,
    /// reverse straight back into its current card without scrolling the grid (scrolling mid-open moved
    /// the card out from under the flying copy). Otherwise, if the card still needs scrolling into view,
    /// wait until the scroll offset actually reaches the target so the landing spot always matches.
    func closeLightbox() {
        guard let id = lightboxAssetID, !isClosingLightbox else { return }
        if heroZoom?.assetID == id {
            if pendingHeroFlight?.assetID == id {
                // Open flight hasn't even left the card yet: cancel cleanly.
                endHeroZoomNow()
                lightboxAssetID = nil
                return
            }
            finishClosingLightbox(id)
            return
        }
        let flies = HeroZoom.isAllowed && !lightboxBlocksZoomBack && lightboxAsset?.mediaType != .video
        guard let targetY = drag.revealPicture?(id), flies else {
            finishClosingLightbox(id)
            return
        }
        // Wait until the scroll view actually reaches `targetY` (never check `share: 0.99`, which passes
        // before small edge scrolls apply and causes a target mismatch).
        isClosingLightbox = true
        func attempt(_ left: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                guard self.lightboxAssetID == id else { self.isClosingLightbox = false; return }
                let reached = abs(self.drag.scrollOffsetY - targetY) < 1.5
                    || (targetY <= 1 && self.drag.scrollOffsetY <= 1)
                    || (targetY >= self.drag.maxScrollOffsetY - 1 && self.drag.scrollOffsetY >= self.drag.maxScrollOffsetY - 1)
                if reached && TileFrames.visibleFrame(for: id) != nil {
                    self.isClosingLightbox = false
                    self.finishClosingLightbox(id)
                } else if left == 0 {
                    // Scroll didn't settle in time: close with a clean fade instead of flying to a stale spot.
                    self.isClosingLightbox = false
                    self.lightboxAssetID = nil
                } else {
                    attempt(left - 1)
                }
            }
        }
        attempt(12)
    }

    private func finishClosingLightbox(_ id: String) {
        if HeroZoom.isAllowed, !lightboxBlocksZoomBack,
           let asset = lightboxAsset, asset.mediaType != .video,
           let to = TileFrames.visibleFrame(for: id) {
            if heroZoom?.assetID == id {
                // Still flying in: turn around from where it is now.
                let zoom = heroZoom!
                flyHero(assetID: id, image: zoom.image, from: .zero, to: to, corner: StudioTheme.radiusCard,
                        drawSize: zoom.drawSize, cardRect: to)
            } else if let stage = lightboxStageFrame,
                      let image = ThumbnailCache.shared.syncPreviewImage(for: asset) ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset) {
                let aspect = HeroZoom.aspectRatio(for: asset, fallbackImage: image)
                let from = HeroZoom.fittedRect(in: stage, aspect: aspect, chromeless: lightboxIsChromeless)
                flyHero(assetID: id, image: image, from: from, to: to, corner: StudioTheme.radiusCard,
                        drawSize: from.size, cardRect: to)
            }
        }
        lightboxAssetID = nil
    }

    /// Ends a flight on the spot: the flying copy and the patch over the card go, and the card shows.
    func endHeroZoomNow() {
        heroScrollStart = nil
        pendingHeroOpen = nil
        pendingHeroFlight = nil
        let waiters = heroFlightWaiters
        heroFlightWaiters.removeAll()
        for cont in waiters.values { cont.resume() }
        guard heroZoom != nil || heroHiddenID != nil else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            heroZoom = nil
            heroHiddenID = nil
        }
    }

    /// Suspends until the active hero open flight has completely settled (cancellation-safe) so heavy
    /// 3,200px GPU uploads and neighbor preloading never stutter mid-animation.
    func waitForHeroFlightToSettle() async {
        guard heroZoom != nil || pendingHeroOpen != nil else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || (heroZoom == nil && pendingHeroOpen == nil) {
                    cont.resume()
                    return
                }
                heroFlightWaiters[id] = cont
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let cont = self?.heroFlightWaiters.removeValue(forKey: id) {
                    cont.resume()
                }
            }
        }
    }

    /// Start a flight, or retarget the one in the air (it continues from its on-screen position).
    private func flyHero(assetID: String, image: NSImage, from: CGRect, to: CGRect, corner: CGFloat,
                         drawSize: CGSize, cardRect: CGRect) {
        if heroZoom?.assetID != assetID {
            let startCorner: CGFloat = corner == 0 ? StudioTheme.radiusCard : 0
            let mountToken = UUID()
            pendingHeroFlight = PendingHeroFlight(
                assetID: assetID, to: to, corner: corner, cardRect: cardRect, token: mountToken
            )
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                heroZoom = HeroZoom(assetID: assetID, image: image, rect: from, cornerRadius: startCorner,
                                    drawSize: drawSize, cardRect: cardRect, token: mountToken)
                heroHiddenID = assetID
            }
            // Wait for `HeroZoomLayer.onAppear` -> `launchPendingHeroFlight(token:)` instead of firing
            // `DispatchQueue.main.async` right away: when `beginHeroOpen` runs inside `.onGeometryChange`,
            // `DispatchQueue.main.async` can run before the next display commit, overwriting `rect` to
            // `to` before `HeroZoomLayer` ever renders at `from` and skipping the animation completely.
            return
        }
        pendingHeroFlight = nil
        animateHeroTo(assetID: assetID, to: to, corner: corner, cardRect: cardRect)
    }

    /// Called by `HeroZoomLayer` once it has mounted at `from`, so SwiftUI always sees a real
    /// `from -> to` transition in the committed view tree.
    func launchPendingHeroFlight(token: UUID) {
        guard let pending = pendingHeroFlight, pending.token == token else { return }
        pendingHeroFlight = nil
        animateHeroTo(assetID: pending.assetID, to: pending.to, corner: pending.corner, cardRect: pending.cardRect)
    }

    private func animateHeroTo(assetID: String, to: CGRect, corner: CGFloat, cardRect: CGRect) {
        guard var zoom = self.heroZoom, zoom.assetID == assetID else { return }
        let token = UUID()
        zoom.rect = to
        zoom.cornerRadius = corner
        zoom.cardRect = cardRect
        zoom.token = token
        // Only a flight back into the grid can be scrolled under (the viewer covers it on the way out).
        let isOpening = self.lightboxAssetID != nil
        self.heroScrollStart = isOpening ? nil : self.drag.scrollOffsetY
        // On open: finite 0.34s ease-out-quint reaches 0.0px residual cleanly with `.removed`,
        // so full-res swaps and neighbor preloading start immediately at 0.34s (no ~1s spring tail).
        // On close: critically damped spring keeps reversals velocity-preserving and snappy.
        let animation = isOpening ? HeroZoom.openCurve : HeroZoom.spring
        let criteria: AnimationCompletionCriteria = isOpening ? .removed : .logicallyComplete
        withAnimation(animation, completionCriteria: criteria) {
            self.heroZoom = zoom
        } completion: { [weak self] in
            guard let self, self.heroZoom?.token == token else { return }
            let settledOpenID = isOpening && self.lightboxAssetID == assetID ? assetID : nil
            self.endHeroZoomNow()
            // Once the dark viewer is fully settled on top, quietly scroll any partially-visible
            // opening card into full view behind it so closing flies straight to a settled spot.
            if let settledOpenID {
                _ = self.drag.revealPicture?(settledOpenID)
            }
        }
    }
}

/// Draws the flying picture above the whole window using a single `Animatable` rect + corner radius
/// and a GPU rounded-rect clip (no offscreen `.mask` pass, no coupled-property aspect warp mid-flight).
struct HeroZoomLayer: View {
    let zoom: HeroZoom
    let onMounted: () -> Void

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            AnimatedHeroImage(
                image: zoom.image,
                drawSize: zoom.drawSize,
                origin: origin,
                rect: zoom.rect,
                cornerRadius: zoom.cornerRadius
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear {
            // Defer past this commit's frame so Core Animation renders `from` before animating to `to`.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) {
                onMounted()
            }
        }
    }
}

private struct AnimatedHeroImage: View, @preconcurrency Animatable {
    let image: NSImage
    let drawSize: CGSize
    let origin: CGPoint
    var rect: CGRect
    var cornerRadius: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(rect.origin.x, rect.origin.y),
                AnimatablePair(AnimatablePair(rect.size.width, rect.size.height), cornerRadius)
            )
        }
        set {
            rect = CGRect(
                x: newValue.first.first,
                y: newValue.first.second,
                width: newValue.second.first.first,
                height: newValue.second.first.second
            )
            cornerRadius = newValue.second.second
        }
    }

    var body: some View {
        let draw = CGSize(width: max(1, drawSize.width), height: max(1, drawSize.height))
        let w = max(1, rect.width)
        let h = max(1, rect.height)
        let s = max(max(w / draw.width, h / draw.height), 0.0001)
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .frame(width: draw.width, height: draw.height)
            .scaleEffect(s)
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: max(0, cornerRadius), style: .continuous))
            .position(x: rect.midX - origin.x, y: rect.midY - origin.y)
    }
}

/// A blank patch over the card while its picture is away, drawn under the viewer. Hiding the card
/// itself would make every card on screen rebuild just as the zoom starts, causing a stutter.
struct HeroCardGap: View {
    let rect: CGRect

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .fill(StudioTheme.bgCanvas)
                .frame(width: rect.width + 4, height: rect.height + 4)
                .position(x: rect.midX - origin.x, y: rect.midY - origin.y)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
