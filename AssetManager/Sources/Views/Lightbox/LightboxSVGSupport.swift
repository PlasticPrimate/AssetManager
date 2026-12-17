import AppKit
import SwiftUI

/// What the Lightbox shows behind a vector SVG's transparent areas (SVGs only; grid cards keep the card color).
enum SVGViewerBackground: String, CaseIterable, Sendable {
    case checkerboard
    case light
    case dark

    static let defaultsKey = "lightbox.svgBackground"

    static var stored: SVGViewerBackground {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(SVGViewerBackground.init(rawValue:)) ?? .checkerboard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    var next: SVGViewerBackground {
        switch self {
        case .checkerboard: return .light
        case .light: return .dark
        case .dark: return .checkerboard
        }
    }

    var title: String {
        switch self {
        case .checkerboard: return "Checkerboard"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var symbolName: String {
        switch self {
        case .checkerboard: return "checkerboard.rectangle"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    static let lightColor = NSColor.white
    static let darkColor = NSColor(srgbRed: 0x26 / 255.0, green: 0x26 / 255.0, blue: 0x2E / 255.0, alpha: 1)
    static let checkerA = NSColor(srgbRed: 0x3C / 255.0, green: 0x3C / 255.0, blue: 0x44 / 255.0, alpha: 1)
    static let checkerB = NSColor(srgbRed: 0x2C / 255.0, green: 0x2C / 255.0, blue: 0x33 / 255.0, alpha: 1)
    /// On-screen checker square size in points (kept constant across zoom on settle).
    static let checkerScreenPoints: CGFloat = 8

    /// Layer fill for this background; `magnification` keeps checker squares ~8pt on screen.
    @MainActor
    func layerColor(magnification: CGFloat, backingScale: CGFloat) -> CGColor {
        switch self {
        case .light: return Self.lightColor.cgColor
        case .dark: return Self.darkColor.cgColor
        case .checkerboard:
            let mag = max(0.05, magnification.isFinite ? magnification : 1)
            let cell = Self.checkerScreenPoints / mag
            let backing = backingScale.isFinite ? min(max(backingScale, 1), 4) : 2
            let pixelsPerCell = max(1, Int((Self.checkerScreenPoints * backing).rounded()))
            let side = pixelsPerCell * 2
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
                return Self.checkerA.cgColor
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let p = CGFloat(pixelsPerCell)
            Self.checkerA.setFill()
            NSRect(x: 0, y: 0, width: p * 2, height: p * 2).fill()
            Self.checkerB.setFill()
            NSRect(x: 0, y: 0, width: p, height: p).fill()
            NSRect(x: p, y: p, width: p, height: p).fill()
            NSGraphicsContext.restoreGraphicsState()
            rep.size = NSSize(width: cell * 2, height: cell * 2)
            let tile = NSImage(size: rep.size)
            tile.addRepresentation(rep)
            return NSColor(patternImage: tile).cgColor
        }
    }
}

/// Keeps a vector SVG sharp at any Lightbox zoom: once the shown bitmap would be magnified past its own
/// pixels, re-renders just the visible part at screen resolution (debounced, off the main thread, capped at
/// `SVGRenderer.zoomPixelCap`) into an overlay layer above the base image. Also paints the chosen background.
/// Never touches zoom slider/pinch behavior; it only listens to the scroll view's bounds.
@MainActor
final class SVGZoomSharpener {
    private weak var scrollView: NSScrollView?
    private weak var imageView: ClickableImageView?
    private var url: URL?
    private var background: SVGViewerBackground = .checkerboard
    private var document: SVGRenderer.Document?
    private var documentFailed = false
    private var loadTask: Task<Void, Never>?
    /// Token of the one zoom render currently running (nil when idle); newer requests wait and supersede.
    private var inFlightToken: Int?
    private var needsRerender = false
    private var debounce: DispatchWorkItem?
    private var generation = 0
    private var observer: NSObjectProtocol?
    private var lastCheckerMagnification: CGFloat = .nan
    private var lastContentSize: CGSize = .zero
    let overlayLayer: CALayer = {
        let layer = CALayer()
        ZoomableImageScrollView.configureLayerFiltering(layer, gravity: .resize)
        layer.isHidden = true
        return layer
    }()

    static let debounceSeconds: Double = 0.18
    /// One serial lane for every zoom re-render in the app, so at most one region bitmap is drawn at a time.
    private static let renderQueue = DispatchQueue(label: "AssetManager.SVGZoomRender", qos: .userInitiated)

    func attach(scrollView: NSScrollView, imageView: ClickableImageView) {
        self.scrollView = scrollView
        self.imageView = imageView
        // Sibling above the base image (not a sublayer), so the base can be masked out underneath it.
        if let root = imageView.layer, overlayLayer.superlayer !== root {
            overlayLayer.removeFromSuperlayer()
            root.addSublayer(overlayLayer)
        }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.viewportChanged() }
            }
        }
    }

    func detach() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        reset()
    }

    /// Called from `updateNSView` with the current asset (nil URL for non-SVG pictures).
    func configure(url newURL: URL?, background newBackground: SVGViewerBackground, contentSize: CGSize) {
        if newURL != url {
            reset()
            url = newURL
        }
        if contentSize != lastContentSize {
            // The overlay is placed in the old layout's coordinates: drop it until the debounced re-render.
            lastContentSize = contentSize
            hideOverlay()
        }
        if newBackground != background || lastCheckerMagnification.isNaN {
            background = newBackground
            applyBackground(force: true)
        }
        if url != nil { viewportChanged() }
    }

    private func reset() {
        loadTask?.cancel(); loadTask = nil
        inFlightToken = nil
        needsRerender = false
        debounce?.cancel(); debounce = nil
        generation += 1
        document = nil
        documentFailed = false
        url = nil
        lastCheckerMagnification = .nan
        if let base = imageView?.imageLayer { Self.removeTile(base: base, tile: overlayLayer) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageView?.layer?.backgroundColor = nil
        CATransaction.commit()
    }

    func viewportChanged() {
        guard url != nil else { return }
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceSeconds, execute: work)
    }

    private func applyBackground(force: Bool) {
        guard url != nil, let imageView, let layer = imageView.layer else { return }
        let mag = scrollView?.magnification ?? 1
        if !force, background != .checkerboard || abs(mag - lastCheckerMagnification) < 0.01 { return }
        lastCheckerMagnification = mag
        let scale = imageView.window?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = background.layerColor(magnification: mag, backingScale: scale)
        CATransaction.commit()
    }

    private func refresh() {
        guard let url, let scrollView, let imageView else { return }
        applyBackground(force: false)
        let mag = scrollView.magnification
        let backing = imageView.window?.backingScaleFactor ?? 2
        let content = imageView.bounds.size
        let basePixels = imageView.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width ?? 0
        // Base bitmap still has ≥1 pixel per screen pixel: no overlay needed.
        if content.width * mag * backing <= CGFloat(basePixels) * 1.05 {
            hideOverlay()
            return
        }
        let visible = imageView.convert(scrollView.contentView.bounds, from: scrollView.contentView)
            .intersection(imageView.bounds)
        guard !visible.isNull, visible.width > 1, visible.height > 1 else { return }

        guard let document else {
            guard !documentFailed, loadTask == nil else { return }
            loadTask = Task { [weak self] in
                let doc = await SVGRenderer.loadDocumentAsync(url: url)
                guard let self, !Task.isCancelled, self.url == url else { return }
                self.loadTask = nil
                if let doc { self.document = doc; self.refresh() } else { self.documentFailed = true }
            }
            return
        }
        guard let plan = SVGRenderer.regionPlan(
            contentSize: content, drawing: document.size, visible: visible, pointScale: mag * backing
        ) else { return }
        // Only one render in flight: a newer request waits for it, then re-plans from the latest viewport.
        guard inFlightToken == nil else {
            needsRerender = true
            return
        }
        generation += 1
        let token = generation
        inFlightToken = token
        needsRerender = false
        Self.renderQueue.async { [weak self] in
            let image = document.rasterize(
                pixelWidth: plan.pixelWidth, pixelHeight: plan.pixelHeight, drawRect: plan.drawRect
            ).map(SendableCGImage.init)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.inFlightToken == token else { return }
                    self.inFlightToken = nil
                    if self.needsRerender {
                        self.needsRerender = false
                        self.refresh()
                        return
                    }
                    guard token == self.generation, let image, let base = self.imageView?.imageLayer else { return }
                    Self.installTile(base: base, tile: self.overlayLayer, image: image.cgImage, frame: visible, scale: backing)
                }
            }
        }
    }

    private func hideOverlay() {
        generation += 1
        needsRerender = false
        if let base = imageView?.imageLayer { Self.removeTile(base: base, tile: overlayLayer) }
    }

    /// Shows the sharp tile at `frame` (base's superlayer coordinates) and cuts the same rect out of the base
    /// with an even-odd mask, so every pixel is drawn once: semi-transparent fills keep their exact alpha
    /// instead of doubling up (50% over 50% read as 75%).
    static func installTile(base: CALayer, tile: CALayer, image: CGImage, frame: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tile.contents = image
        tile.frame = frame
        tile.contentsScale = scale
        tile.isHidden = false
        let hole = base.superlayer.map { base.convert(frame, from: $0) } ?? frame
        let mask = (base.mask as? CAShapeLayer) ?? CAShapeLayer()
        mask.frame = base.bounds
        mask.fillRule = .evenOdd
        mask.fillColor = CGColor(gray: 0, alpha: 1)
        let path = CGMutablePath()
        path.addRect(base.bounds)
        path.addRect(hole)
        mask.path = path
        mask.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        base.mask = mask
        CATransaction.commit()
    }

    static func removeTile(base: CALayer, tile: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tile.isHidden = true
        tile.contents = nil
        if base.mask != nil { base.mask = nil }
        CATransaction.commit()
    }
}

struct SendableCGImage: @unchecked Sendable {
    let cgImage: CGImage
}
