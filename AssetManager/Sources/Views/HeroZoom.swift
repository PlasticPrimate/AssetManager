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

    /// Apple Photos macOS symmetric ease-in-out zoom curve (~0.26s, measured from macOS Photos),
    /// run on Core Animation's GPU render server (native display refresh off main thread).
    /// Ramps up gently over the first ~4 frames while the background grid is still mostly bright,
    /// crosses peak travel while the background is ~50% visible (softening 60Hz edge contrast),
    /// and lands cleanly at 0.26s right as the background finishes fading.
    static let flightDuration: CFTimeInterval = 0.26
    static let flightCurveControlPoints: (Double, Double, Double, Double) = (0.42, 0.0, 0.58, 1.0)

    static func makeFlightAnimation(keyPath: String, from: Any, to: Any) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = flightDuration
        let cp = flightCurveControlPoints
        anim.timingFunction = CAMediaTimingFunction(
            controlPoints: Float(cp.0), Float(cp.1), Float(cp.2), Float(cp.3)
        )
        return anim
    }

    /// Single source of truth for viewer chrome & backdrop transition timings shared by
    /// `MainWindowView`, `LightboxView`, and `HeroBackdropHostView` (locked in v0.5.233–253).
    enum ChromeTiming {
        /// Outgoing top-bar content clears fast before incoming top-bar content fades in.
        static let topBarOutDuration: Double = 0.06
        static let topBarInDelay: Double = 0.05
        static let topBarInDuration: Double = 0.12
        /// Opening filmstrip + chevrons ride the exact same 0.26s ease-in-out curve as HeroZoom so they land together.
        static let filmstripOpenOffset: CGFloat = 28
        static var openFlightAnimation: Animation {
            let cp = HeroZoom.flightCurveControlPoints
            return .timingCurve(cp.0, cp.1, cp.2, cp.3, duration: HeroZoom.flightDuration)
        }
        /// Close chrome finishes ahead of the 0.26s shrink landing.
        static let navChevronCloseDuration: Double = 0.10
        static let filmstripCloseDuration: Double = 0.15
        static let filmstripCloseOffset: CGFloat = 40
        /// Opening backdrop shares Apple Photos's ease-in-out curve and finishes ~1 frame (20ms) ahead
        /// of the 0.26s photo landing so it is guaranteed 100% opaque before the Lightbox handoff.
        static let backdropOpenDuration: Double = 0.24
        static let backdropCloseDuration: Double = 0.22
        static let backdropEaseControlPoints: (Double, Double, Double, Double) = (0.42, 0.0, 0.58, 1.0)
        /// Close selection border + bottom title scrim wait until the photo is ~90%+ home in its slot
        /// before fading softly into place.
        static let closeScrimDelay: CFTimeInterval = 0.17
        static let closeScrimDuration: CFTimeInterval = 0.08
        /// Heavy `ZoomableImageScrollView` mounts at 200ms (~60ms ahead of the 260ms handoff, after peak motion).
        static let stageMountDelayMs: Int = 200
        /// Neighbor preloading waits until after the 0.26s flight has fully landed.
        static let neighborPreloadDelayMs: Int = 310
        /// 1-frame vsync commit cushion for fresh GPU flights (`fillMode = .backwards`) so a 15–25ms
        /// SwiftUI Lightbox commit never swallows Frames 1–2 and teleports the image on launch.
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

    /// Exact screen rectangle where `AssetPDFView` places Page 1 at Fit Page (Single Page / Continuous):
    /// matches `PDFReaderController.fitPageScale` (`48pt` horizontal / `40pt` vertical clearance) and
    /// PDFKit's top page-break margin so PDF HeroZoom lands at 0.0px alignment.
    static func pdfFittedRect(in stage: CGRect, pageSize: CGSize) -> CGRect {
        let pw = (pageSize.width.isFinite && pageSize.width > 1) ? pageSize.width : 612
        let ph = (pageSize.height.isFinite && pageSize.height > 1) ? pageSize.height : 792
        let availW = max(120, stage.width - AssetPDFView.fitPageHorizontalPadding)
        let availH = max(120, stage.height - AssetPDFView.fitPageVerticalPadding)
        let rawScale = min(availW / pw, availH / ph)
        let scale = max(0.05, min(20.0, rawScale.isFinite ? rawScale : 1.0))
        let w = ((pw * scale) * 2).rounded() / 2
        let h = ((ph * scale) * 2).rounded() / 2
        let topGap = ((AssetPDFView.continuousPageBreakMargins.top * scale) * 2).rounded() / 2
        let x = ((stage.midX - w / 2) * 2).rounded() / 2
        let y = ((stage.minY + topGap) * 2).rounded() / 2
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
    /// Non-nil for PDFs: rotated page-0 dimensions in PDF points so `beginHeroOpen` targets `pdfFittedRect`.
    var pdfPageSize: CGSize? = nil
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
    /// Registers this window's single grid interaction view so HeroZoom reads card frames strictly
    /// from its own window (never colliding with another open window).
    func registerGridFrameProvider(_ view: NSView & GridCardFrameProviding) {
        gridVisibleFrameProvider = { [weak view] id in
            guard let view,
                  let content = view.window?.contentView,
                  let cardRect = view.cardFrameInGrid(for: id) else { return nil }
            let r = view.convert(cardRect, to: nil)
            let frame = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
            let gridArea = view.gridViewportInWindow
                ?? CGRect(x: 0, y: 48, width: content.bounds.width, height: content.bounds.height - 48)
            let shown = frame.intersection(gridArea)
            guard !shown.isNull, shown.width * shown.height >= frame.width * frame.height * 0.05 else { return nil }
            return frame
        }
        gridClipRectProvider = { [weak view] in
            guard let view, let content = view.window?.contentView else { return nil }
            return view.gridViewportInWindow
                ?? CGRect(x: 0, y: 48, width: content.bounds.width, height: content.bounds.height - 48)
        }
    }

    func visibleGridCardFrame(for id: String) -> CGRect? {
        if let provider = gridVisibleFrameProvider {
            return provider(id)
        }
        return TileFrames.visibleFrame(for: id)
    }

    var visibleGridClipArea: CGRect? {
        if let provider = gridClipRectProvider {
            return provider()
        }
        return TileFrames.gridClipArea
    }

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

        if !item.isPDF, let alreadyFull = ThumbnailCache.shared.syncFullImage(for: item) {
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
        let alreadyFull = item.isPDF ? nil : (resolvedFull ?? ThumbnailCache.shared.syncFullImage(for: item))
        if HeroZoom.isAllowed, item.mediaType != .video,
           let image = alreadyFull
               ?? ThumbnailCache.shared.syncPreviewImage(for: item)
               ?? cardImage
               ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item),
           let from = visibleGridCardFrame(for: itemID) {
            let aspect = HeroZoom.aspectRatio(for: item, fallbackImage: image)
            let pdfPageSize: CGSize? = item.isPDF ? {
                if let w = item.pixelWidth, let h = item.pixelHeight, w > 0, h > 0 {
                    return CGSize(width: CGFloat(w), height: CGFloat(h))
                }
                return image.size
            }() : nil
            let pending = PendingHeroOpen(
                assetID: itemID, aspect: aspect, image: image, from: from, pdfPageSize: pdfPageSize
            )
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
                    cardRect: from, cardClipRect: visibleGridClipArea,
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
        lightboxStepDirection = 0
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
        let to: CGRect
        if let pdfPageSize = pending.pdfPageSize {
            to = HeroZoom.pdfFittedRect(in: stage, pageSize: pdfPageSize)
        } else {
            to = HeroZoom.fittedRect(in: stage, aspect: pending.aspect, chromeless: false)
        }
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
            if let to = visibleGridCardFrame(for: id) {
                let closeTitle = displayName(for: asset)
                if heroZoom?.assetID == id {
                    let zoom = heroZoom!
                    flyHero(assetID: id, image: zoom.image, from: .zero, to: to, corner: StudioTheme.radiusCard,
                            cardRect: to, titleText: closeTitle, isOpening: false)
                    launchedCloseFlight = true
                } else if asset.isPDF {
                    if let snapshot = activePDFCloseSnapshot?() {
                        flyHero(assetID: id, image: snapshot.image, from: snapshot.rect, to: to,
                                corner: StudioTheme.radiusCard, cardRect: to, titleText: closeTitle, isOpening: false)
                        launchedCloseFlight = true
                    }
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
            ?? drag.displayedImages[asset.id]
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
                cardRect: cardRect, cardClipRect: visibleGridClipArea,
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
