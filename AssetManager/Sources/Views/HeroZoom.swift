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
    let cardRect: CGRect
    /// Changes on every retarget, so an older flight finishing can't remove a newer one.
    var token = UUID()

    /// Critically damped (no overshoot: nothing was flicked) and interruptible: a new target picks up
    /// from where the picture is on screen, carrying its speed. Apple's "move" spring is 0.4s.
    static let spring = Animation.spring(duration: 0.32, bounce: 0)
    /// The viewer's dark background fades with a strong ease-out, so it's mostly there by mid-flight.
    static let backdropFade = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.25)

    static var isAllowed: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Where the viewer draws a picture: fit to the stage minus its margins. `LightboxView.mediaStage`
    /// uses the same numbers, so the flight lands exactly on the real picture.
    static func fittedRect(in stage: CGRect, aspect rawAspect: CGFloat, chromeless: Bool) -> CGRect {
        let padV: CGFloat = chromeless ? 0 : 10
        let padH: CGFloat = chromeless ? 0 : 56
        let availW = max(100, stage.width - padH * 2)
        let availH = max(100, stage.height - padV * 2)
        let aspect = max(0.1, rawAspect)
        let h = min(availH, availW / aspect)
        let w = h * aspect
        return CGRect(x: stage.midX - w / 2, y: stage.midY - h / 2, width: w, height: h)
    }

    static func == (a: HeroZoom, b: HeroZoom) -> Bool {
        a.token == b.token && a.rect == b.rect && a.cornerRadius == b.cornerRadius
    }
}

/// An open that waits for the viewer's first layout, to know where the picture lands.
struct PendingHeroOpen {
    let assetID: String
    let image: NSImage
    let from: CGRect
}

/// Grid cards' click views, so a card's place on screen can be read at the moment of opening or
/// closing, without cards tracking their position every frame (see "Smoothness rules").
@MainActor
enum TileFrames {
    private final class Box { weak var view: NSView? }
    private static var boxes: [String: Box] = [:]

    static func register(_ view: NSView, for id: String) {
        if boxes.count > 400 { boxes = boxes.filter { $0.value.view != nil } }
        let box = Box()
        box.view = view
        boxes[id] = box
    }

    /// The card's frame in window coordinates, if at least `share` of it is showing below the top bar.
    static func visibleFrame(for id: String, share: CGFloat = 0.5) -> CGRect? {
        guard let view = boxes[id]?.view,
              (view as? TileIdentifying)?.tileID == id,
              let content = view.window?.contentView else { return nil }
        let r = view.convert(view.bounds, to: nil)
        let frame = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
        let gridArea = CGRect(x: 0, y: 48, width: content.bounds.width, height: content.bounds.height - 48)
        let shown = frame.intersection(gridArea)
        guard !shown.isNull, shown.width * shown.height >= frame.width * frame.height * share else { return nil }
        return frame
    }
}

/// A card's click view says which picture it currently shows (views are reused as you scroll).
@MainActor
protocol TileIdentifying: AnyObject {
    var tileID: String? { get }
}

extension LibraryStore {
    /// Open the viewer zooming out of the picture's card (fades instead if the card isn't on screen).
    func openLightboxZooming(_ item: AssetItem, cardImage: NSImage?) {
        selectedAssetID = item.id
        if HeroZoom.isAllowed, item.mediaType != .video,
           let image = ThumbnailCache.shared.syncPreviewImage(for: item) ?? cardImage
               ?? ThumbnailCache.shared.cachedGridThumbnail(for: item, upTo: ThumbnailCache.gridTiers.last ?? 560),
           let from = TileFrames.visibleFrame(for: item.id) {
            pendingHeroOpen = PendingHeroOpen(assetID: item.id, image: image, from: from)
        }
        lightboxAssetID = item.id
    }

    /// Called by the viewer once it knows its stage, to start the flight into it.
    func beginHeroOpen(stage: CGRect) {
        guard let pending = pendingHeroOpen, pending.assetID == lightboxAssetID else { return }
        pendingHeroOpen = nil
        let size = pending.image.size
        let to = HeroZoom.fittedRect(in: stage, aspect: size.width / max(1, size.height), chromeless: false)
        flyHero(assetID: pending.assetID, image: pending.image, from: pending.from, to: to, corner: 0,
                drawSize: to.size, cardRect: pending.from)
    }

    /// Close the viewer, shrinking the picture back into its card. The grid first scrolls (hidden behind
    /// the viewer) so the whole card shows, as Apple Photos does; flying into a half-hidden card drew the
    /// hidden part over the top bar, and a card scrolled away only faded.
    func closeLightbox() {
        guard let id = lightboxAssetID, !isClosingLightbox else { return }
        let flies = HeroZoom.isAllowed && !lightboxBlocksZoomBack && heroZoom?.assetID != id
            && lightboxAsset?.mediaType != .video
        let scrolled = drag.revealPicture?(id) ?? false
        guard flies, scrolled else {
            finishClosingLightbox(id)
            return
        }
        // Wait for the card to be built and placed at its new spot (a few frames at most).
        isClosingLightbox = true
        func attempt(_ left: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                guard self.lightboxAssetID == id else { self.isClosingLightbox = false; return }
                if TileFrames.visibleFrame(for: id, share: 0.99) != nil || left == 0 {
                    self.isClosingLightbox = false
                    self.finishClosingLightbox(id)
                } else {
                    attempt(left - 1)
                }
            }
        }
        attempt(8)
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
                      let image = ThumbnailCache.shared.syncPreviewImage(for: asset) {
                let aspect = image.size.width / max(1, image.size.height)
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
        guard heroZoom != nil || heroHiddenID != nil else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            heroZoom = nil
            heroHiddenID = nil
        }
    }

    /// Start a flight, or retarget the one in the air (it continues from its on-screen position).
    private func flyHero(assetID: String, image: NSImage, from: CGRect, to: CGRect, corner: CGFloat,
                         drawSize: CGSize, cardRect: CGRect) {
        if heroZoom?.assetID != assetID {
            let startCorner: CGFloat = corner == 0 ? StudioTheme.radiusCard : 0
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                heroZoom = HeroZoom(assetID: assetID, image: image, rect: from, cornerRadius: startCorner,
                                    drawSize: drawSize, cardRect: cardRect)
                heroHiddenID = assetID
            }
        }
        // Next turn of the run loop, so the start position is drawn before it moves.
        DispatchQueue.main.async { [weak self] in
            guard let self, var zoom = self.heroZoom, zoom.assetID == assetID else { return }
            let token = UUID()
            zoom.rect = to
            zoom.cornerRadius = corner
            zoom.token = token
            // Only a flight back into the grid can be scrolled under (the viewer covers it on the way out).
            self.heroScrollStart = self.lightboxAssetID == nil ? self.drag.scrollOffsetY : nil
            // Logically complete, not removed: a spring takes a long tail to fully settle, and the copy
            // lingered over the card that long, showing when you scrolled.
            withAnimation(HeroZoom.spring, completionCriteria: .logicallyComplete) {
                self.heroZoom = zoom
            } completion: { [weak self] in
                guard let self, self.heroZoom?.token == token else { return }
                self.heroScrollStart = nil
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    self.heroZoom = nil
                    self.heroHiddenID = nil
                }
            }
        }
    }
}

/// Draws the flying picture above the whole window. It keeps one drawn size and is only scaled,
/// moved and cropped, so each frame is a cheap graphics-card transform (no redraw, no layout).
struct HeroZoomLayer: View {
    let zoom: HeroZoom

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let draw = CGSize(width: max(1, zoom.drawSize.width), height: max(1, zoom.drawSize.height))
            // Fill the target rectangle (a card crops its picture), then crop to it.
            let scale = max(zoom.rect.width / draw.width, zoom.rect.height / draw.height)
            let s = max(scale, 0.0001)
            Image(nsImage: zoom.image)
                .resizable()
                .interpolation(.high)
                .frame(width: draw.width, height: draw.height)
                .mask {
                    RoundedRectangle(cornerRadius: zoom.cornerRadius / s)
                        .frame(width: zoom.rect.width / s, height: zoom.rect.height / s)
                }
                .scaleEffect(s)
                .position(x: zoom.rect.midX - origin.x, y: zoom.rect.midY - origin.y)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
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
