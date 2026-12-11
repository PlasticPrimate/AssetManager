import AppKit
import SwiftUI

// Zoom between a grid card and the viewer, like Apple Photos (see ARCHITECTURE "Viewer zoom").
// One picture flies on its own layer above everything; the card and the viewer's own picture hide
// while it flies, so there is never a double. Mouse, Space and Return all zoom (the owner's call).

/// The flying picture. `rect` is in window (SwiftUI global) coordinates.
struct HeroZoom: Equatable {
    /// Unique per new flight (preserved on mid-air retarget) so SwiftUI always mounts a fresh layer
    /// cleanly even when re-opening the exact same photo mid-close.
    let flightID: UUID
    let assetID: String
    let image: NSImage
    var fromRect: CGRect
    var fromCornerRadius: CGFloat
    var rect: CGRect
    var cornerRadius: CGFloat
    /// The card's place, covered by a blank patch while the picture is out of it.
    var cardRect: CGRect
    /// Visible grid viewport so the blank patch over a partially clipped card never paints over the top bar.
    var cardClipRect: CGRect?
    /// Card's bottom title scrim text when opening a hovered/selected card so it fades out smoothly instead of vanishing.
    var titleText: String? = nil
    /// Changes on every retarget, so an older flight finishing can't remove a newer one.
    var token = UUID()
    /// False while sitting at Frame 0 (`from`) before lift-off; true once the GPU flight to `to` begins.
    var isAnimated = false
    var isOpening = true

    /// Critically damped Apple Photos fluid spring run on Core Animation's GPU render server (120Hz off main thread).
    /// Zero initial velocity (v₀ = 0) eliminates Frame-1 teleport whip, zero bounce (ζ = 1.0), and `response = 0.33s`
    /// keeps peak 60Hz per-frame pixel steps inside Apple Photos's smooth visual-fusion range, settling to
    /// 99.91% (< 0.5pt) by `flightDuration = 0.49s`. Shared identically with SwiftUI's `.spring(response:dampingFraction:)`.
    static let springResponse: Double = 0.33
    static let springDampingFraction: Double = 1.0
    static let springMass: CGFloat = 1.0
    static let springStiffness: CGFloat = CGFloat(pow(2.0 * .pi / springResponse, 2.0))
    static let springDamping: CGFloat = CGFloat(2.0 * springDampingFraction * (2.0 * .pi / springResponse))
    static let flightDuration: CFTimeInterval = 0.49

    static func makeSpringAnimation(keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = springMass
        anim.stiffness = springStiffness
        anim.damping = springDamping
        anim.initialVelocity = 0
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        return anim
    }

    /// Single source of truth for viewer chrome & backdrop transition timings shared by
    /// `MainWindowView`, `LightboxView`, and `HeroBackdropHostView` (locked in v0.5.233–234).
    enum ChromeTiming {
        /// Outgoing top-bar content clears fast before incoming top-bar content fades in.
        static let topBarOutDuration: Double = 0.07
        static let topBarInDelay: Double = 0.06
        static let topBarInDuration: Double = 0.13
        /// Opening filmstrip + chevrons ride the exact same critically damped spring as HeroZoom so they land together.
        static let filmstripOpenOffset: CGFloat = 28
        static var openSpringAnimation: Animation {
            .spring(response: HeroZoom.springResponse, dampingFraction: HeroZoom.springDampingFraction)
        }
        /// Close chrome finishes before the spring shrink settles into the grid (~300ms).
        static let navChevronCloseDuration: Double = 0.13
        static let filmstripCloseDuration: Double = 0.20
        static let filmstripCloseOffset: CGFloat = 40
        static let backdropOpenDuration: Double = 0.18
        static let backdropCloseDuration: Double = 0.26
        static let backdropEaseControlPoints: (Double, Double, Double, Double) = (0.22, 1.0, 0.36, 1.0)
        /// Close selection border + bottom title scrim wait until the spring is ~98% settled (card has
        /// cleared neighboring cards and is home in its own slot) before fading softly into place.
        static let closeScrimDelay: CFTimeInterval = 0.30
        static let closeScrimDuration: CFTimeInterval = 0.14
        /// Heavy `ZoomableImageScrollView` mounts only once the 0.49s spring is ~99.5% settled (`410ms`),
        /// keeping `80ms` (~5 frames) ahead of handoff while never dropping a frame during visible glide.
        static let stageMountDelayMs: Int = 410
        /// Neighbor preloading waits until after the 0.49s flight has fully landed.
        static let neighborPreloadDelayMs: Int = 530
        /// 1-frame vsync commit cushion for fresh GPU flights (`fillMode = .backwards`) so a 15–25ms
        /// SwiftUI Lightbox commit never swallows Frames 1–2 and teleports the image 170–180px on launch.
        static let flightBeginLead: CFTimeInterval = 0.016

        static func topBarDissolve(
            showing: Bool,
            reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ) -> Animation {
            showing
                ? .easeOut(duration: topBarInDuration).delay(reduceMotion ? 0 : topBarInDelay)
                : .easeOut(duration: topBarOutDuration)
        }

        static var filmstripCloseAnimation: Animation {
            .timingCurve(
                backdropEaseControlPoints.0,
                backdropEaseControlPoints.1,
                backdropEaseControlPoints.2,
                backdropEaseControlPoints.3,
                duration: filmstripCloseDuration
            )
        }
    }

    /// Opening backdrop fades in smoothly alongside the spring's gentle launch.
    static let backdropFade = Animation.timingCurve(
        ChromeTiming.backdropEaseControlPoints.0,
        ChromeTiming.backdropEaseControlPoints.1,
        ChromeTiming.backdropEaseControlPoints.2,
        ChromeTiming.backdropEaseControlPoints.3,
        duration: ChromeTiming.backdropOpenDuration
    )
    /// Closing backdrop eases out smoothly in lockstep with the spring shrink (97.6% settled at 250ms).
    static let backdropCloseFade = Animation.timingCurve(
        ChromeTiming.backdropEaseControlPoints.0,
        ChromeTiming.backdropEaseControlPoints.1,
        ChromeTiming.backdropEaseControlPoints.2,
        ChromeTiming.backdropEaseControlPoints.3,
        duration: ChromeTiming.backdropCloseDuration
    )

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
        a.flightID == b.flightID && a.token == b.token && a.rect == b.rect
            && a.cornerRadius == b.cornerRadius && a.isAnimated == b.isAnimated
    }

    /// Races `work` against a millisecond cap so fast local decodes return before the zoom starts,
    /// while slow decodes never stall the UI past the cap.
    nonisolated static func awaitWithBudget<T: Sendable>(
        milliseconds: Int,
        work: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(milliseconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// An open that waits for the viewer's first layout, to know where the picture lands.
struct PendingHeroOpen {
    let id = UUID()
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
    let isOpening: Bool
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

    /// The visible grid viewport in window coordinates (used to check visibility and clip `HeroCardGap`).
    static var gridClipArea: CGRect? {
        guard let view = gridView, let content = view.window?.contentView else { return nil }
        return view.gridViewportInWindow
            ?? CGRect(x: 0, y: 48, width: content.bounds.width, height: content.bounds.height - 48)
    }

    /// Exact predicted `LightboxView` stage rect in window coordinates (`48pt` top bar, `68pt` filmstrip,
    /// optional right Inspector) so opening flights can launch immediately on Tick 0 without waiting for
    /// a second `LightboxView.onGeometryChange` layout pass.
    static func predictedStageFrame(inspectorVisible: Bool, inspectorWidth: CGFloat) -> CGRect? {
        guard let content = gridView?.window?.contentView else { return nil }
        let w = content.bounds.width - (inspectorVisible ? inspectorWidth : 0)
        let h = content.bounds.height - 48 - 68
        guard w >= 100, h >= 100 else { return nil }
        return CGRect(x: 0, y: 48, width: w, height: h)
    }

    /// The card's frame in window coordinates, if at least `share` of it is visible in the grid.
    static func visibleFrame(for id: String, share: CGFloat = 0.05) -> CGRect? {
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
    /// For local-drive images not yet in RAM, waits briefly (up to 150 ms) for full-res decode before
    /// launching the zoom so the animation carries the sharp 3,200 px photo from Frame 0.
    /// NAS images always start zooming immediately at 0 ms with their cached preview.
    func openLightboxZooming(_ item: AssetItem, cardImage: NSImage?) {
        // Ignore duplicate opens for the already-open photo (e.g. triple-click or rapid Space/Return).
        guard lightboxAssetID != item.id else { return }
        pendingOpenWaitTask?.cancel()
        pendingOpenWaitTask = nil
        // Cancel any in-flight close animation immediately so it can never clobber this new open.
        endHeroZoomNow()
        selectedAssetID = item.id
        let itemID = item.id

        if let alreadyFull = ThumbnailCache.shared.syncFullImage(for: item) {
            finishOpenLightboxZooming(item, cardImage: cardImage, resolvedFull: alreadyFull)
            return
        }

        if item.mediaType == .image,
           Self.isLocalFastPath(item: item, roots: roots),
           FileManager.default.fileExists(atPath: item.url.path) {
            let expectedViewKey = currentViewKey
            pendingOpenWaitTask = Task { @MainActor [weak self] in
                let decoded = await HeroZoom.awaitWithBudget(milliseconds: 150) {
                    await ThumbnailCache.shared.fullImage(for: item, lane: .viewer)
                }?.nsImage
                guard !Task.isCancelled, let self,
                      self.selectedAssetID == itemID,
                      self.currentViewKey == expectedViewKey else { return }
                self.pendingOpenWaitTask = nil
                self.finishOpenLightboxZooming(item, cardImage: cardImage, resolvedFull: decoded)
            }
            return
        }

        finishOpenLightboxZooming(item, cardImage: cardImage, resolvedFull: nil)
    }

    private func finishOpenLightboxZooming(_ item: AssetItem, cardImage: NSImage?, resolvedFull: NSImage?) {
        let itemID = item.id
        let alreadyFull = resolvedFull ?? ThumbnailCache.shared.syncFullImage(for: item)
        if HeroZoom.isAllowed, item.mediaType != .video,
           let image = alreadyFull
               ?? ThumbnailCache.shared.syncPreviewImage(for: item)
               ?? cardImage
               ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item),
           let from = TileFrames.visibleFrame(for: itemID) {
            let aspect = HeroZoom.aspectRatio(for: item, fallbackImage: image)
            let pending = PendingHeroOpen(assetID: itemID, aspect: aspect, image: image, from: from)
            pendingHeroOpen = pending
            // Mount `heroZoom` stationary at `from` while `LightboxView` finishes its Frame-0 layout pass
            // (`topBar`, `MarkFreeZoomSlider`, `filmstripView`), then launch the GPU spring on Tick 1 via
            // `beginHeroOpen(stage:)` so `LightboxView` mount never swallows Frames 1–2 of the spring.
            let mountToken = UUID()
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                heroZoom = HeroZoom(
                    flightID: UUID(), assetID: itemID, image: image,
                    fromRect: from, fromCornerRadius: StudioTheme.radiusCard,
                    rect: from, cornerRadius: StudioTheme.radiusCard,
                    cardRect: from, cardClipRect: TileFrames.gridClipArea,
                    titleText: displayName(for: item), token: mountToken,
                    isAnimated: false, isOpening: true
                )
                heroHiddenID = itemID
            }
            let pendingID = pending.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                if self.pendingHeroOpen?.id == pendingID
                    || (self.heroZoom?.token == mountToken && self.heroZoom?.isAnimated == false) {
                    self.endHeroZoomNow()
                }
            }
        }
        // If full-res isn't ready yet (NAS or huge >150ms local file), keep decoding and upgrade mid-flight.
        if item.mediaType == .image, alreadyFull == nil {
            let hasLargeRAM = ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: ThumbnailCache.largeTier) != nil
            heroPreloadTask = Task { @MainActor [weak self] in
                let ssdTask: Task<Void, Never>? = !hasLargeRAM ? Task { @MainActor [weak self] in
                    guard let crisp = await ThumbnailCache.shared.thumbnail(
                        for: item, maxPixelSize: CGFloat(ThumbnailCache.largeTier),
                        lane: .viewer, generate: false, highPriority: true
                    )?.nsImage, !Task.isCancelled, let self else { return }
                    self.upgradeHeroZoomImage(for: itemID, image: crisp)
                } : nil
                defer { ssdTask?.cancel() }
                guard let decoded = await ThumbnailCache.shared.fullImage(for: item, lane: .viewer)?.nsImage,
                      !Task.isCancelled, let self else { return }
                ssdTask?.cancel()
                self.upgradeHeroZoomImage(for: itemID, image: decoded)
            }
        }
        lightboxAssetID = itemID
    }

    /// Monotonically upgrades the pre-flight hero texture (e.g. 560px -> 1,600px -> 3,200px) before
    /// lift-off without touching `heroZoom`'s geometry or token. Once the GPU flight is in the air
    /// (`isAnimated == true`), holds one steady texture so mid-air swaps never cause a flash; the
    /// background decode still warms `ThumbnailCache` so `LightboxView` shows full-res on landing.
    func upgradeHeroZoomImage(for assetID: String, image: NSImage) {
        guard heroZoom?.assetID == assetID || pendingHeroOpen?.assetID == assetID else { return }
        if heroZoom?.isAnimated == true { return }
        let current = heroZoomImage ?? heroZoom?.image ?? pendingHeroOpen?.image
        if let current, ThumbnailCache.cost(of: image) <= ThumbnailCache.cost(of: current) {
            return
        }
        heroZoomImage = image
    }

    /// Called by the viewer once it knows its stage, to start the flight into it.
    func beginHeroOpen(stage: CGRect) {
        guard stage.width >= 100, stage.height >= 100,
              let pending = pendingHeroOpen, pending.assetID == lightboxAssetID else { return }
        pendingHeroOpen = nil
        let to = HeroZoom.fittedRect(in: stage, aspect: pending.aspect, chromeless: false)
        flyHero(assetID: pending.assetID, image: pending.image, from: pending.from, to: to, corner: 0,
                cardRect: pending.from, isOpening: true)
    }

    /// Unified close (Option A — Apple Photos style, zero polling):
    /// - Any card still visible on screen shrinks straight back into its current frame immediately
    ///   (partially cut-off opening cards were already scrolled cleanly into view behind the opaque
    ///   viewer once the open glide finished; a mid-open Esc reverses into the exact unmoved card).
    /// - If the card is completely off-screen (e.g. after a big window resize), scroll it into view
    ///   and fade out cleanly instead of stalling in a polling loop.
    func closeLightbox() {
        pendingOpenWaitTask?.cancel()
        pendingOpenWaitTask = nil
        guard let id = lightboxAssetID else { return }
        if heroZoom?.assetID == id, (pendingHeroFlight?.assetID == id || pendingHeroOpen?.assetID == id) {
            // Open flight hasn't left the card yet: cancel cleanly.
            endHeroZoomNow()
            activeLightboxImage = nil
            lightboxAssetID = nil
            return
        }
        var launchedCloseFlight = false
        if HeroZoom.isAllowed, !lightboxBlocksZoomBack,
           let asset = lightboxAsset, asset.mediaType != .video {
            if let to = TileFrames.visibleFrame(for: id) {
                let closeTitle = displayName(for: asset)
                if heroZoom?.assetID == id {
                    let zoom = heroZoom!
                    flyHero(assetID: id, image: zoom.image, from: .zero, to: to, corner: StudioTheme.radiusCard,
                            cardRect: to, titleText: closeTitle, isOpening: false)
                    launchedCloseFlight = true
                } else if let stage = lightboxStageFrame,
                          let image = resolvedCloseImage(for: asset) {
                    let aspect = HeroZoom.aspectRatio(for: asset, fallbackImage: image)
                    let from = HeroZoom.fittedRect(in: stage, aspect: aspect, chromeless: lightboxIsChromeless)
                    flyHero(assetID: id, image: image, from: from, to: to, corner: StudioTheme.radiusCard,
                            cardRect: to, titleText: closeTitle, isOpening: false)
                    launchedCloseFlight = true
                }
            } else {
                _ = drag.revealPicture?(id)
            }
        }
        if !launchedCloseFlight {
            endHeroZoomNow()
        }
        activeLightboxImage = nil
        lightboxAssetID = nil
    }

    /// Picks the image for the close zoom animation: always prefers the exact sharp texture currently
    /// displayed on screen in `LightboxView` before falling back to RAM caches.
    func resolvedCloseImage(for asset: AssetItem) -> NSImage? {
        if let active = activeLightboxImage, active.assetID == asset.id {
            return active.image
        }
        return ThumbnailCache.shared.syncFullImage(for: asset)
            ?? ThumbnailCache.shared.syncPreviewImage(for: asset)
            ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
    }

    /// Ends a flight on the spot: the flying copy and the patch over the card go, and the card shows.
    func endHeroZoomNow() {
        pendingOpenWaitTask?.cancel()
        pendingOpenWaitTask = nil
        heroPreloadTask?.cancel()
        heroPreloadTask = nil
        heroScrollStart = nil
        pendingHeroOpen = nil
        pendingHeroFlight = nil
        heroLayerMountedFlightID = nil
        guard heroZoom != nil || heroHiddenID != nil || heroZoomImage != nil else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            heroZoom = nil
            heroZoomImage = nil
            heroHiddenID = nil
        }
    }

    /// Start a GPU Core Animation flight immediately (no 2-step mount flush needed because
    /// `CASpringAnimation` takes explicit `fromValue`/`toValue`, or reads `presentation()` on mid-air reversals).
    private func flyHero(assetID: String, image: NSImage, from: CGRect, to: CGRect, corner: CGFloat,
                         cardRect: CGRect, titleText: String? = nil, isOpening: Bool) {
        if let existing = heroZoom, existing.assetID == assetID {
            pendingHeroFlight = nil
            animateHeroTo(assetID: assetID, from: existing.rect, fromCorner: existing.cornerRadius,
                          to: to, corner: corner, cardRect: cardRect, titleText: titleText ?? existing.titleText,
                          isOpening: isOpening)
            return
        }
        let startCorner: CGFloat = corner == 0 ? StudioTheme.radiusCard : 0
        let token = UUID()
        pendingHeroFlight = nil
        // Only a flight back into the grid can be scrolled under (the viewer covers it on the way out).
        heroScrollStart = isOpening ? nil : drag.scrollOffsetY
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            heroZoom = HeroZoom(
                flightID: UUID(), assetID: assetID, image: image,
                fromRect: from, fromCornerRadius: startCorner,
                rect: to, cornerRadius: corner,
                cardRect: cardRect, cardClipRect: TileFrames.gridClipArea,
                titleText: titleText, token: token, isAnimated: true, isOpening: isOpening
            )
            heroHiddenID = assetID
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + HeroZoom.flightDuration + 0.12) { [weak self] in
            self?.completeHeroFlight(token: token)
        }
    }

    private func animateHeroTo(assetID: String, from: CGRect, fromCorner: CGFloat,
                               to: CGRect, corner: CGFloat, cardRect: CGRect, titleText: String? = nil,
                               isOpening: Bool) {
        guard var zoom = self.heroZoom, zoom.assetID == assetID else { return }
        let token = UUID()
        zoom.fromRect = from
        zoom.fromCornerRadius = fromCorner
        zoom.rect = to
        zoom.cornerRadius = corner
        zoom.cardRect = cardRect
        if let titleText { zoom.titleText = titleText }
        zoom.token = token
        zoom.isAnimated = true
        zoom.isOpening = isOpening
        // Only a flight back into the grid can be scrolled under (the viewer covers it on the way out).
        self.heroScrollStart = isOpening ? nil : self.drag.scrollOffsetY
        // Hand the flight straight to Core Animation's GPU render server (zero main-thread SwiftUI animation ticks).
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            self.heroZoom = zoom
        }
        // Safety net in case the layer detaches mid-flight before Core Animation's completion block fires.
        DispatchQueue.main.asyncAfter(deadline: .now() + HeroZoom.flightDuration + 0.12) { [weak self] in
            self?.completeHeroFlight(token: token)
        }
    }

    /// Called by `HeroZoomLayer` when Core Animation finishes the GPU flight at exact `0.0px` alignment.
    func completeHeroFlight(token: UUID) {
        guard let zoom = heroZoom, zoom.token == token else { return }
        let settledOpenID = zoom.isOpening && lightboxAssetID == zoom.assetID ? zoom.assetID : nil
        endHeroZoomNow()
        // Once the dark viewer is fully settled on top, quietly scroll any partially-visible
        // opening card into full view behind it so closing flies straight to a settled spot.
        if let settledOpenID {
            _ = drag.revealPicture?(settledOpenID)
        }
    }
}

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
            HeroBackdropLayer(zoom: library.heroZoom)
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
            if let activeLightbox = library.lightboxAsset {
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

    private func setupLayer() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspectFill)
        imageLayer.contentsScale = scale
        imageLayer.masksToBounds = true
        imageLayer.cornerCurve = .continuous
        imageLayer.allowsEdgeAntialiasing = true
        imageLayer.isHidden = true

        titleScrimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        titleScrimLayer.contentsScale = scale
        titleScrimLayer.opacity = 0
        titleScrimLayer.isHidden = true
        titleScrimLayer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]

        titleTextLayer.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleTextLayer.fontSize = 11
        titleTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
        titleTextLayer.truncationMode = .middle
        titleTextLayer.alignmentMode = .left
        titleTextLayer.isWrapped = false
        titleTextLayer.contentsScale = scale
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
        borderLayer.contentsScale = scale
        borderLayer.actions = [
            "opacity": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "frame": NSNull(), "cornerRadius": NSNull(), "borderColor": NSNull(),
            "borderWidth": NSNull(), "hidden": NSNull()
        ]
        layer?.addSublayer(borderLayer)
    }

    /// Hides the persistent GPU layers and releases the full-res image reference between flights.
    func resetToIdle() {
        guard lastFlightID != nil || lastAppliedToken != nil || currentImage != nil || !imageLayer.isHidden else { return }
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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        imageLayer.contentsScale = scale
        borderLayer.contentsScale = scale
        titleScrimLayer.contentsScale = scale
        titleTextLayer.contentsScale = scale
    }

    private func layoutTitleScrim(forWidth width: CGFloat, text: String?) {
        guard let text, !text.isEmpty, width > 30 else {
            titleScrimLayer.isHidden = true
            return
        }
        let barH: CGFloat = 27
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        titleScrimLayer.isHidden = false
        titleScrimLayer.contentsScale = scale
        titleScrimLayer.bounds = CGRect(x: 0, y: 0, width: width, height: barH)
        titleScrimLayer.position = CGPoint(x: width / 2, y: barH / 2)
        titleTextLayer.contentsScale = scale
        titleTextLayer.string = text
        titleTextLayer.frame = CGRect(x: 10, y: 6, width: max(1, width - 20), height: 15)
    }

    /// Directly sets image + corner radius for unit tests and Frame 0 initialization.
    func apply(image: NSImage, cornerRadius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspectFill)
        if currentImage !== image {
            currentImage = image
            imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? image
        }
        imageLayer.masksToBounds = true
        imageLayer.cornerRadius = max(0, cornerRadius)
        imageLayer.cornerCurve = .continuous
        CATransaction.commit()
    }

    func apply(zoom: HeroZoom, image: NSImage, containerSize: CGSize, origin: CGPoint, onComplete: @escaping (UUID) -> Void) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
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
            borderLayer.isHidden = false
            CATransaction.commit()
        }

        // Hold one steady GPU texture during an active flight so nothing can re-upload or flash mid-glide.
        let isFlying = !isNewFlight && imageLayer.animation(forKey: "heroFlight") != nil
        let needsTextureSwap = (currentImage !== image && (!isFlying || currentImage == nil)) || imageLayer.contents == nil
        if needsTextureSwap || imageLayer.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspectFill)
            imageLayer.contentsScale = scale
            if needsTextureSwap {
                currentImage = image
                imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? image
            }
            CATransaction.commit()
        }

        guard lastAppliedToken != zoom.token else { return }
        lastAppliedToken = zoom.token

        let endBorderBounds = Self.borderBounds(for: endBounds)
        let endBorderRadius = Self.borderCornerRadius(for: endRadius)

        if !zoom.isAnimated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.removeAnimation(forKey: "heroFlight")
            borderLayer.removeAnimation(forKey: "borderFlight")
            titleScrimLayer.removeAnimation(forKey: "titleFade")
            imageLayer.bounds = endBounds
            imageLayer.position = endPos
            imageLayer.cornerRadius = endRadius
            imageLayer.borderWidth = 0
            borderLayer.bounds = endBorderBounds
            borderLayer.position = endPos
            borderLayer.cornerRadius = endBorderRadius
            borderLayer.contentsScale = scale
            borderLayer.opacity = zoom.isOpening ? 1.0 : 0.0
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

        // Mid-flight reversal reads live GPU presentation; fresh flights use exact `fromRect` with 0ms delay.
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

        let borderStartBounds: CGRect
        let borderStartPos: CGPoint
        let borderStartRadius: CGFloat
        let borderStartOpacity: Float
        if isReversal, let bp = borderLayer.presentation() {
            borderStartBounds = bp.bounds
            borderStartPos = bp.position
            borderStartRadius = bp.cornerRadius
            borderStartOpacity = bp.opacity
        } else {
            borderStartBounds = Self.borderBounds(for: startBounds)
            borderStartPos = startPos
            borderStartRadius = Self.borderCornerRadius(for: startRadius)
            borderStartOpacity = zoom.isOpening ? 1.0 : 0.0
        }

        let posAnim = HeroZoom.makeSpringAnimation(keyPath: "position", from: NSValue(point: startPos), to: NSValue(point: endPos))
        let boundsAnim = HeroZoom.makeSpringAnimation(keyPath: "bounds", from: NSValue(rect: startBounds), to: NSValue(rect: endBounds))
        let radiusAnim = HeroZoom.makeSpringAnimation(keyPath: "cornerRadius", from: startRadius, to: endRadius)

        let syncBeginTime: CFTimeInterval = isReversal
            ? 0
            : (imageLayer.convertTime(CACurrentMediaTime(), from: nil) + HeroZoom.ChromeTiming.flightBeginLead)

        let group = CAAnimationGroup()
        group.animations = [posAnim, boundsAnim, radiusAnim]
        group.duration = HeroZoom.flightDuration
        if syncBeginTime > 0 {
            group.beginTime = syncBeginTime
            group.fillMode = .backwards
        }
        group.isRemovedOnCompletion = true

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
        imageLayer.borderWidth = 0
        imageLayer.add(group, forKey: "heroFlight")

        // On open lift-off, never fly the bright 2pt white selection ring across neighboring cards:
        // drop it cleanly as the pure borderless photo lifts off (matching Apple Photos).
        // On close, keep the flying photo borderless until it is ~98% home in its own slot (`closeScrimDelay`),
        // then fade the centered 2pt ring softly into place on the exact same GPU spring.
        borderLayer.bounds = endBorderBounds
        borderLayer.position = endPos
        borderLayer.cornerRadius = endBorderRadius
        borderLayer.contentsScale = scale
        if zoom.isOpening {
            borderLayer.opacity = 0
        } else {
            let borderPosAnim = HeroZoom.makeSpringAnimation(keyPath: "position", from: NSValue(point: borderStartPos), to: NSValue(point: endPos))
            let borderBoundsAnim = HeroZoom.makeSpringAnimation(keyPath: "bounds", from: NSValue(rect: borderStartBounds), to: NSValue(rect: endBorderBounds))
            let borderRadiusAnim = HeroZoom.makeSpringAnimation(keyPath: "cornerRadius", from: borderStartRadius, to: endBorderRadius)
            let borderFade = CABasicAnimation(keyPath: "opacity")
            borderFade.fromValue = borderStartOpacity
            borderFade.toValue = Float(1.0)
            borderFade.beginTime = (isReversal && borderStartOpacity > 0.01) ? 0 : HeroZoom.ChromeTiming.closeScrimDelay
            borderFade.duration = HeroZoom.ChromeTiming.closeScrimDuration
            borderFade.fillMode = .both
            borderFade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            borderLayer.opacity = 1
            let borderGroup = CAAnimationGroup()
            borderGroup.animations = [borderPosAnim, borderBoundsAnim, borderRadiusAnim, borderFade]
            borderGroup.duration = HeroZoom.flightDuration
            if syncBeginTime > 0 {
                borderGroup.beginTime = syncBeginTime
                borderGroup.fillMode = .backwards
            }
            borderGroup.isRemovedOnCompletion = true
            borderLayer.add(borderGroup, forKey: "borderFlight")
        }

        // Smoothly dissolve the card's bottom title bar while tracking card width on the exact same spring
        // (fades out on open lift-off, and fades smoothly back in during the second half of close landing).
        if let title = zoom.titleText, !title.isEmpty {
            let barH: CGFloat = 27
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

            let scrimBounds = HeroZoom.makeSpringAnimation(
                keyPath: "bounds",
                from: NSValue(rect: scrimStartBounds),
                to: NSValue(rect: CGRect(x: 0, y: 0, width: endBounds.width, height: barH))
            )
            let scrimPos = HeroZoom.makeSpringAnimation(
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

            let scrimGroup = CAAnimationGroup()
            scrimGroup.animations = [scrimBounds, scrimPos, fade]
            scrimGroup.duration = HeroZoom.flightDuration
            if syncBeginTime > 0 {
                scrimGroup.beginTime = syncBeginTime
                scrimGroup.fillMode = .backwards
            }
            scrimGroup.isRemovedOnCompletion = true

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
        } else {
            nsView.resetToIdle()
        }
    }
}

final class HeroBackdropHostView: NSView {
    let backdropLayer = CALayer()
    private var lastFlightID: UUID?
    private var lastAppliedToken: UUID?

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

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
    }

    func apply(zoom: HeroZoom) {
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
        backdropLayer.isHidden = false
        let currentOpacity: Float = isNewFlight ? 0 : (backdropLayer.presentation()?.opacity ?? backdropLayer.opacity)
        backdropLayer.removeAnimation(forKey: "backdropFade")
        guard zoom.isAnimated else {
            backdropLayer.opacity = 0
            CATransaction.commit()
            return
        }
        if !zoom.isOpening {
            // Normal close uses LightboxView's .transition(.opacity); only animate out here if
            // reversing an open mid-flight while this GPU backdrop was already visible.
            if currentOpacity > 0.01 {
                let fadeOut = CABasicAnimation(keyPath: "opacity")
                fadeOut.fromValue = currentOpacity
                fadeOut.toValue = Float(0.0)
                fadeOut.duration = HeroZoom.ChromeTiming.backdropCloseDuration
                let cp = HeroZoom.ChromeTiming.backdropEaseControlPoints
                fadeOut.timingFunction = CAMediaTimingFunction(
                    controlPoints: Float(cp.0), Float(cp.1), Float(cp.2), Float(cp.3)
                )
                fadeOut.isRemovedOnCompletion = true
                backdropLayer.opacity = 0
                backdropLayer.add(fadeOut, forKey: "backdropFade")
            } else {
                backdropLayer.opacity = 0
            }
            CATransaction.commit()
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = currentOpacity
        fade.toValue = Float(1.0)
        fade.duration = HeroZoom.ChromeTiming.backdropOpenDuration
        if currentOpacity < 0.01 {
            fade.beginTime = backdropLayer.convertTime(CACurrentMediaTime(), from: nil) + HeroZoom.ChromeTiming.flightBeginLead
            fade.fillMode = .backwards
        }
        let cp = HeroZoom.ChromeTiming.backdropEaseControlPoints
        fade.timingFunction = CAMediaTimingFunction(
            controlPoints: Float(cp.0), Float(cp.1), Float(cp.2), Float(cp.3)
        )
        fade.isRemovedOnCompletion = true
        backdropLayer.opacity = 1.0
        backdropLayer.add(fade, forKey: "backdropFade")
        CATransaction.commit()
    }
}
