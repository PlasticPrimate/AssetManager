import AppKit
import SwiftUI

// Zoom between a grid card and the viewer, like Apple Photos (see ARCHITECTURE "Viewer zoom").
// One picture flies on its own layer above everything; the card and the viewer's own picture hide
// while it flies, so there is never a double. Mouse, Space and Return all zoom (the owner's call).

/// The flying picture. `rect` is in window (SwiftUI global) coordinates.
struct HeroZoom: Equatable {
    /// Unique per new flight (preserved on mid-air retarget) so persistent GPU host layers reset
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

    /// Critically damped Apple Photos fluid spring run on Core Animation's GPU render server (native display refresh off main thread).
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
        static let backdropOpenDuration: Double = 0.26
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
        // If full-res isn't ready yet (NAS or >150ms local file), keep decoding off-main-thread
        // to upgrade pre-flight before lift-off or warm `ThumbnailCache` for landing (never mid-air).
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
        if heroZoom?.assetID == id, pendingHeroOpen?.assetID == id {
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
        guard heroZoom != nil || heroHiddenID != nil || heroZoomImage != nil else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            heroZoom = nil
            heroZoomImage = nil
            heroHiddenID = nil
        }
    }

    /// Start a single-step GPU Core Animation flight (used for close flights and mid-air reversals;
    /// fresh opens mount stationary at `from` first and launch on Tick 1 via `beginHeroOpen`).
    private func flyHero(assetID: String, image: NSImage, from: CGRect, to: CGRect, corner: CGFloat,
                         cardRect: CGRect, titleText: String? = nil, isOpening: Bool) {
        if let existing = heroZoom, existing.assetID == assetID {
            animateHeroTo(assetID: assetID, from: existing.rect, fromCorner: existing.cornerRadius,
                          to: to, corner: corner, cardRect: cardRect, titleText: titleText ?? existing.titleText,
                          isOpening: isOpening)
            return
        }
        let startCorner: CGFloat = corner == 0 ? StudioTheme.radiusCard : 0
        let token = UUID()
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
