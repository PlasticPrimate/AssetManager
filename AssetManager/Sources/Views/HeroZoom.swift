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

    /// Smooth Apple-standard ease-out curve run on Core Animation's GPU render server (120Hz off main thread).
    /// Gentler initial slope than quint (~16.7% on frame 1 vs 22.8%) avoids sudden sideways whip on outer cards.
    static let flightDuration: CFTimeInterval = 0.32
    static let timingControlPoints: (Float, Float, Float, Float) = (0.25, 0.85, 0.35, 1.0)
    /// Single source of truth for viewer chrome & backdrop transition timings shared by
    /// `MainWindowView`, `LightboxView`, and `HeroBackdropHostView` (locked in v0.5.233).
    enum ChromeTiming {
        /// Outgoing top-bar content clears fast before incoming top-bar content fades in.
        static let topBarOutDuration: Double = 0.07
        static let topBarInDelay: Double = 0.06
        static let topBarInDuration: Double = 0.13
        /// Close chrome finishes before the steep ease-out shrink visually lands (~180ms).
        static let navChevronCloseDuration: Double = 0.11
        static let filmstripCloseDuration: Double = 0.16
        static let filmstripCloseOffset: CGFloat = 40
        static let backdropCloseDuration: Double = 0.19
        static let backdropCloseControlPoints: (Double, Double, Double, Double) = (0.22, 1.0, 0.36, 1.0)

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
                backdropCloseControlPoints.0,
                backdropCloseControlPoints.1,
                backdropCloseControlPoints.2,
                backdropCloseControlPoints.3,
                duration: filmstripCloseDuration
            )
        }
    }

    /// Opening backdrop fades in with a strong ease-out so the darkroom is mostly there by mid-flight.
    static let backdropFade = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.25)
    /// Closing backdrop eases out smoothly over 0.19s so darkroom finishes unveiling right as the photo lands.
    static let backdropCloseFade = Animation.timingCurve(
        ChromeTiming.backdropCloseControlPoints.0,
        ChromeTiming.backdropCloseControlPoints.1,
        ChromeTiming.backdropCloseControlPoints.2,
        ChromeTiming.backdropCloseControlPoints.3,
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
            // Mount `heroZoom` immediately at `from` in the same frame as `lightboxAssetID` so
            // `HeroZoomLayer` covers the card before the darkroom backdrop begins fading in (zero dim/pop gap).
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
            // Safety net: if the viewer never launches the flight within 250ms, release the hero state
            // so a stuck Frame 0 thumbnail can never cover the darkroom viewer.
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
                if heroZoom?.assetID == id {
                    let zoom = heroZoom!
                    flyHero(assetID: id, image: zoom.image, from: .zero, to: to, corner: StudioTheme.radiusCard,
                            cardRect: to, isOpening: false)
                    launchedCloseFlight = true
                } else if let stage = lightboxStageFrame,
                          let image = resolvedCloseImage(for: asset) {
                    let aspect = HeroZoom.aspectRatio(for: asset, fallbackImage: image)
                    let from = HeroZoom.fittedRect(in: stage, aspect: aspect, chromeless: lightboxIsChromeless)
                    flyHero(assetID: id, image: image, from: from, to: to, corner: StudioTheme.radiusCard,
                            cardRect: to, isOpening: false)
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
    /// `CABasicAnimation` takes explicit `fromValue`/`toValue`, or reads `presentation()` on mid-air reversals).
    private func flyHero(assetID: String, image: NSImage, from: CGRect, to: CGRect, corner: CGFloat,
                         cardRect: CGRect, isOpening: Bool) {
        if let existing = heroZoom, existing.assetID == assetID {
            pendingHeroFlight = nil
            animateHeroTo(assetID: assetID, from: existing.rect, fromCorner: existing.cornerRadius,
                          to: to, corner: corner, cardRect: cardRect, isOpening: isOpening)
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
                token: token, isAnimated: true, isOpening: isOpening
            )
            heroHiddenID = assetID
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + HeroZoom.flightDuration + 0.12) { [weak self] in
            self?.completeHeroFlight(token: token)
        }
    }

    private func animateHeroTo(assetID: String, from: CGRect, fromCorner: CGFloat,
                               to: CGRect, corner: CGFloat, cardRect: CGRect, isOpening: Bool) {
        guard var zoom = self.heroZoom, zoom.assetID == assetID else { return }
        let token = UUID()
        zoom.fromRect = from
        zoom.fromCornerRadius = fromCorner
        zoom.rect = to
        zoom.cornerRadius = corner
        zoom.cardRect = cardRect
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

/// Draws the flying picture above the whole window using a single GPU `CALayer` animated by
/// Core Animation (`CAAnimationGroup` on `position`, `bounds`, and `cornerRadius`) completely off
/// the main thread at locked 120Hz ProMotion — zero SwiftUI per-frame ticks or NSView re-layout.
struct HeroZoomLayer: View {
    let zoom: HeroZoom
    var upgradedImage: NSImage? = nil
    let onComplete: (UUID) -> Void

    var body: some View {
        GeometryReader { geo in
            HeroOverlayRepresentable(
                zoom: zoom,
                image: upgradedImage ?? zoom.image,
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
    let zoom: HeroZoom
    let image: NSImage
    let containerSize: CGSize
    let origin: CGPoint
    let onComplete: (UUID) -> Void

    func makeNSView(context: Context) -> HeroLayerHostView {
        let view = HeroLayerHostView()
        view.apply(zoom: zoom, image: image, containerSize: containerSize, origin: origin, onComplete: onComplete)
        return view
    }

    func updateNSView(_ nsView: HeroLayerHostView, context: Context) {
        nsView.apply(zoom: zoom, image: image, containerSize: containerSize, origin: origin, onComplete: onComplete)
    }
}

/// Full-window AppKit host holding one `CALayer` (`imageLayer`) animated directly on macOS's
/// Core Animation GPU render server, sharing `ZoomableImageScrollView.configureLayerFiltering`
/// so the flying zoom image and settled viewer image render through the exact same trilinear filter.
final class HeroLayerHostView: NSView {
    let imageLayer = CALayer()
    private let titleScrimLayer = CALayer()
    private let titleTextLayer = CATextLayer()
    private var currentImage: NSImage?
    private var lastAppliedToken: UUID?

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

        titleScrimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        titleScrimLayer.contentsScale = scale
        titleScrimLayer.opacity = 0
        titleScrimLayer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]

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
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        imageLayer.contentsScale = scale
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
        let snap: (CGFloat) -> CGFloat = { ($0 * scale).rounded() / scale }
        let endW = snap(max(1, zoom.rect.width))
        let endH = snap(max(1, zoom.rect.height))
        let endBounds = CGRect(x: 0, y: 0, width: endW, height: endH)
        let endPos = CGPoint(
            x: snap(zoom.rect.midX - origin.x),
            y: snap(containerSize.height - (zoom.rect.midY - origin.y))
        )
        let endRadius = max(0, zoom.cornerRadius)

        // Texture upgrade mid-flight: swap CGImage silently without disturbing the running GPU animation.
        if currentImage !== image || imageLayer.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspectFill)
            imageLayer.contentsScale = scale
            if currentImage !== image {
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
            titleScrimLayer.removeAnimation(forKey: "titleFade")
            imageLayer.bounds = endBounds
            imageLayer.position = endPos
            imageLayer.cornerRadius = endRadius
            imageLayer.borderWidth = 0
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
            startBounds = CGRect(x: 0, y: 0, width: snap(max(1, zoom.fromRect.width)), height: snap(max(1, zoom.fromRect.height)))
            startPos = CGPoint(
                x: snap(zoom.fromRect.midX - origin.x),
                y: snap(containerSize.height - (zoom.fromRect.midY - origin.y))
            )
            startRadius = max(0, zoom.fromCornerRadius)
        }

        let posAnim = CABasicAnimation(keyPath: "position")
        posAnim.fromValue = NSValue(point: startPos)
        posAnim.toValue = NSValue(point: endPos)

        let boundsAnim = CABasicAnimation(keyPath: "bounds")
        boundsAnim.fromValue = NSValue(rect: startBounds)
        boundsAnim.toValue = NSValue(rect: endBounds)

        let radiusAnim = CABasicAnimation(keyPath: "cornerRadius")
        radiusAnim.fromValue = startRadius
        radiusAnim.toValue = endRadius

        let cp = HeroZoom.timingControlPoints
        let timing = CAMediaTimingFunction(controlPoints: cp.0, cp.1, cp.2, cp.3)
        let group = CAAnimationGroup()
        group.animations = [posAnim, boundsAnim, radiusAnim]
        group.duration = HeroZoom.flightDuration
        group.timingFunction = timing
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
        imageLayer.bounds = endBounds
        imageLayer.position = endPos
        imageLayer.cornerRadius = endRadius
        imageLayer.borderWidth = 0
        imageLayer.add(group, forKey: "heroFlight")

        // Smoothly dissolve the card's bottom title bar while stretching its width in lockstep with
        // `imageLayer` so the bar stays glued edge-to-edge with zero right-edge tear while expanding.
        if zoom.isOpening, let title = zoom.titleText {
            let barH: CGFloat = 27
            layoutTitleScrim(forWidth: endBounds.width, text: title)
            titleScrimLayer.removeAnimation(forKey: "titleFade")

            let scrimBounds = CABasicAnimation(keyPath: "bounds")
            scrimBounds.fromValue = NSValue(rect: CGRect(x: 0, y: 0, width: startBounds.width, height: barH))
            scrimBounds.toValue = NSValue(rect: CGRect(x: 0, y: 0, width: endBounds.width, height: barH))
            scrimBounds.duration = HeroZoom.flightDuration
            scrimBounds.timingFunction = timing

            let scrimPos = CABasicAnimation(keyPath: "position")
            scrimPos.fromValue = NSValue(point: CGPoint(x: startBounds.width / 2, y: barH / 2))
            scrimPos.toValue = NSValue(point: CGPoint(x: endBounds.width / 2, y: barH / 2))
            scrimPos.duration = HeroZoom.flightDuration
            scrimPos.timingFunction = timing

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = Float(1.0)
            fade.toValue = Float(0.0)
            fade.duration = 0.14
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .forwards

            let scrimGroup = CAAnimationGroup()
            scrimGroup.animations = [scrimBounds, scrimPos, fade]
            scrimGroup.duration = HeroZoom.flightDuration
            scrimGroup.isRemovedOnCompletion = true

            titleScrimLayer.opacity = 0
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
    let zoom: HeroZoom

    func makeNSView(context: Context) -> HeroBackdropHostView {
        let view = HeroBackdropHostView()
        view.apply(zoom: zoom)
        return view
    }

    func updateNSView(_ nsView: HeroBackdropHostView, context: Context) {
        nsView.apply(zoom: zoom)
    }
}

final class HeroBackdropHostView: NSView {
    let backdropLayer = CALayer()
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
        backdropLayer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        layer?.addSublayer(backdropLayer)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
    }

    func apply(zoom: HeroZoom) {
        guard lastAppliedToken != zoom.token else { return }
        lastAppliedToken = zoom.token

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        backdropLayer.removeAnimation(forKey: "backdropFade")
        guard zoom.isAnimated else {
            backdropLayer.opacity = 0
            CATransaction.commit()
            return
        }
        let currentOpacity = backdropLayer.presentation()?.opacity ?? backdropLayer.opacity
        if !zoom.isOpening {
            // Normal close uses LightboxView's .transition(.opacity); only animate out here if
            // reversing an open mid-flight while this GPU backdrop was already visible.
            if currentOpacity > 0.01 {
                let fadeOut = CABasicAnimation(keyPath: "opacity")
                fadeOut.fromValue = currentOpacity
                fadeOut.toValue = Float(0.0)
                fadeOut.duration = HeroZoom.ChromeTiming.backdropCloseDuration
                let cp = HeroZoom.ChromeTiming.backdropCloseControlPoints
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
        fade.duration = 0.22
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
        fade.isRemovedOnCompletion = true
        backdropLayer.opacity = 1.0
        backdropLayer.add(fade, forKey: "backdropFade")
        CATransaction.commit()
    }
}
