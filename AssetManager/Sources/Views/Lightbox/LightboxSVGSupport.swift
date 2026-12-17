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
            let pixelsPerCell = max(1, Int((Self.checkerScreenPoints * max(1, backingScale)).rounded()))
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
    private var renderTask: Task<Void, Never>?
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

    func attach(scrollView: NSScrollView, imageView: ClickableImageView) {
        self.scrollView = scrollView
        self.imageView = imageView
        if overlayLayer.superlayer !== imageView.imageLayer {
            imageView.imageLayer.addSublayer(overlayLayer)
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
        renderTask?.cancel(); renderTask = nil
        debounce?.cancel(); debounce = nil
        generation += 1
        document = nil
        documentFailed = false
        url = nil
        lastCheckerMagnification = .nan
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.contents = nil
        overlayLayer.isHidden = true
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
        generation += 1
        let token = generation
        renderTask?.cancel()
        renderTask = Task { [weak self] in
            let image = await SVGRenderer.runWithTimeout(SVGRenderer.timeoutSeconds) { () -> SendableCGImage? in
                document.rasterize(pixelWidth: plan.pixelWidth, pixelHeight: plan.pixelHeight, drawRect: plan.drawRect)
                    .map(SendableCGImage.init)
            }
            guard let self, !Task.isCancelled, token == self.generation, let image else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.overlayLayer.contents = image.cgImage
            self.overlayLayer.frame = visible
            self.overlayLayer.contentsScale = backing
            self.overlayLayer.isHidden = false
            CATransaction.commit()
        }
    }

    private func hideOverlay() {
        generation += 1
        renderTask?.cancel()
        guard !overlayLayer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.isHidden = true
        overlayLayer.contents = nil
        CATransaction.commit()
    }
}

struct SendableCGImage: @unchecked Sendable {
    let cgImage: CGImage
}
