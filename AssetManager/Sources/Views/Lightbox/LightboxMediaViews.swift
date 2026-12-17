import AppKit
import AVKit
import SwiftUI

/// Pure GPU layer-backed AppKit `NSScrollView` + `NSImageView` (matching macOS Preview):
/// - Zero SwiftUI `NSHostingView` re-layout or texture re-upload on pinch start (0ms latency)
/// - 120Hz cursor-centered trackpad pinch magnification + native inertia panning
/// - Syncs slider only on pinch end (or throttled when top bar is visible) so SwiftUI never fights pinch
struct ZoomableImageScrollView: NSViewRepresentable {
    let image: NSImage
    @Binding var zoomScale: Double
    let contentSize: CGSize
    let assetID: String
    let isChromeless: Bool
    let brightness: Double
    let contrast: Double
    let saturation: Double
    let rotationDegrees: Double
    /// Set only for vector SVGs: enables sharp zoom re-renders and the chosen background behind the drawing.
    var vectorURL: URL? = nil
    var vectorBackground: SVGViewerBackground = .checkerboard
    /// Set for GIF / WebP / PNG files that may be animated: plays them live, looping (see `AnimatedLayerPlayer`).
    var animatedURL: URL? = nil
    let onToggleChromeless: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(zoomScale: $zoomScale, onToggleChromeless: onToggleChromeless)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ResponsiveZoomScrollView()
        let clipView = CenteringClipView()
        clipView.drawsBackground = false
        scrollView.contentView = clipView

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.5
        scrollView.maxMagnification = 12.0
        scrollView.magnification = CGFloat(zoomScale)
        scrollView.wantsLayer = true

        let imageView = ClickableImageView(frame: NSRect(origin: .zero, size: contentSize))
        imageView.image = image
        imageView.onSingleClick = {
            context.coordinator.onToggleChromeless()
        }
        scrollView.documentView = imageView

        context.coordinator.scrollView = scrollView
        context.coordinator.imageView = imageView
        context.coordinator.lastAssetID = assetID
        context.coordinator.lastAppliedImage = ObjectIdentifier(image)
        context.coordinator.isChromeless = isChromeless
        context.coordinator.startObserving(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.zoomScale = $zoomScale
        context.coordinator.isChromeless = isChromeless
        context.coordinator.onToggleChromeless = onToggleChromeless

        if let imageView = context.coordinator.imageView {
            let imageID = ObjectIdentifier(image)
            let imageChanged = context.coordinator.lastAppliedImage != imageID
            if imageChanged || imageView.image !== image {
                imageView.image = image
                context.coordinator.lastAppliedImage = imageID
            }
            let targetSize = NSSize(width: max(1, contentSize.width), height: max(1, contentSize.height))
            let sizeChanged = abs(targetSize.width - context.coordinator.lastAppliedSize.width) > 0.01
                || abs(targetSize.height - context.coordinator.lastAppliedSize.height) > 0.01
            let rotationChanged = !context.coordinator.lastAppliedRotation.isFinite
                || abs(rotationDegrees - context.coordinator.lastAppliedRotation) > 0.001
            if sizeChanged || rotationChanged || imageChanged {
                Self.applyLayout(to: imageView, targetSize: targetSize, rotationDegrees: rotationDegrees)
                context.coordinator.lastAppliedSize = targetSize
                context.coordinator.lastAppliedRotation = rotationDegrees
                if !context.coordinator.isLiveMagnifying, scrollView.magnification <= 1.001 {
                    let constrained = scrollView.contentView.constrainBoundsRect(scrollView.contentView.bounds)
                    if abs(scrollView.contentView.bounds.origin.x - constrained.origin.x) > 0.25
                        || abs(scrollView.contentView.bounds.origin.y - constrained.origin.y) > 0.25 {
                        scrollView.contentView.scroll(to: constrained.origin)
                    }
                }
            }

            // Apply Core Image filters only when actively adjusting Quick Edit sliders (no blur-up jolt at handoff),
            // reusing one CIFilter instance instead of allocating a fresh one on every slider tick.
            let prevBCS = context.coordinator.lastFilterParams
            let bcsChanged = abs(prevBCS.0 - brightness) > 0.0005
                || abs(prevBCS.1 - contrast) > 0.0005
                || abs(prevBCS.2 - saturation) > 0.0005
            if bcsChanged {
                context.coordinator.lastFilterParams = (brightness, contrast, saturation)
                if abs(brightness) > 0.001 || abs(contrast - 1.0) > 0.001 || abs(saturation - 1.0) > 0.001 {
                    let color: CIFilter?
                    if let existing = context.coordinator.colorFilter {
                        color = existing
                    } else if let created = CIFilter(name: "CIColorControls") {
                        created.name = "quickEditColor"
                        context.coordinator.colorFilter = created
                        color = created
                    } else {
                        color = nil
                    }
                    if let color {
                        if imageView.contentFilters.isEmpty {
                            color.setValue(brightness, forKey: kCIInputBrightnessKey)
                            color.setValue(contrast, forKey: kCIInputContrastKey)
                            color.setValue(saturation, forKey: kCIInputSaturationKey)
                            imageView.contentFilters = [color]
                        } else if let layer = imageView.layer {
                            // Per CALayer.h, update an attached filter's inputs via KVC on the layer
                            // instead of mutating the attached CIFilter directly.
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            layer.setValue(brightness, forKeyPath: "filters.quickEditColor.\(kCIInputBrightnessKey)")
                            layer.setValue(contrast, forKeyPath: "filters.quickEditColor.\(kCIInputContrastKey)")
                            layer.setValue(saturation, forKeyPath: "filters.quickEditColor.\(kCIInputSaturationKey)")
                            CATransaction.commit()
                        } else if let fresh = CIFilter(name: "CIColorControls") {
                            fresh.name = "quickEditColor"
                            fresh.setValue(brightness, forKey: kCIInputBrightnessKey)
                            fresh.setValue(contrast, forKey: kCIInputContrastKey)
                            fresh.setValue(saturation, forKey: kCIInputSaturationKey)
                            context.coordinator.colorFilter = fresh
                            imageView.contentFilters = [fresh]
                        }
                    }
                } else if !imageView.contentFilters.isEmpty {
                    imageView.contentFilters = []
                }
            }
        }

        if vectorURL != nil || context.coordinator.svgSharpener != nil, let imageView = context.coordinator.imageView {
            let sharpener = context.coordinator.svgSharpener ?? SVGZoomSharpener()
            context.coordinator.svgSharpener = sharpener
            sharpener.attach(scrollView: scrollView, imageView: imageView)
            sharpener.configure(url: vectorURL, background: vectorBackground, contentSize: contentSize)
        }

        if animatedURL != nil || context.coordinator.animationPlayer != nil, let imageView = context.coordinator.imageView {
            let player = context.coordinator.animationPlayer ?? AnimatedLayerPlayer()
            context.coordinator.animationPlayer = player
            player.configure(url: animatedURL, imageView: imageView)
        }

        // Photo changed: snap magnification back to 1.0 without animation
        if context.coordinator.lastAssetID != assetID {
            context.coordinator.lastAssetID = assetID
            scrollView.magnification = 1.0
            let constrained = scrollView.contentView.constrainBoundsRect(scrollView.contentView.bounds)
            scrollView.contentView.scroll(to: constrained.origin)
            return
        }

        // Only push SwiftUI zoomScale -> NSScrollView when not actively pinching on trackpad
        if !context.coordinator.isLiveMagnifying {
            let desired = CGFloat(zoomScale)
            if abs(scrollView.magnification - desired) > 0.005 {
                let doc = scrollView.documentView
                let center = NSPoint(
                    x: (doc?.bounds.midX ?? contentSize.width / 2),
                    y: (doc?.bounds.midY ?? contentSize.height / 2)
                )
                scrollView.setMagnification(desired, centeredAt: center)
            }
        }
    }

    /// Shared GPU layer filter configuration used by both `ZoomableImageScrollView` and `HeroZoomLayer`
    /// so the flying zoom image and settled viewer image render through the exact same Core Animation
    /// trilinear minification / linear magnification pipeline (zero crispness pop at handoff).
    static func configureLayerFiltering(_ layer: CALayer, gravity: CALayerContentsGravity) {
        layer.contentsGravity = gravity
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .linear
        if layer.actions == nil {
            layer.actions = [
                "contents": NSNull(),
                "cornerRadius": NSNull(),
                "bounds": NSNull(),
                "position": NSNull(),
                "transform": NSNull()
            ]
        }
    }

    /// Keeps the scroll view's `documentView` axis-aligned at `(0, 0)` with the exact rotated display
    /// size while rotating `ClickableImageView.imageLayer` around its own center `(0.5, 0.5)`.
    /// Never uses `NSView.frameCenterRotation` on a layer-backed scroll document, which shifts
    /// `frame.origin` / swings the backing layer off-screen.
    @MainActor
    static func applyLayout(to imageView: NSView, targetSize: NSSize, rotationDegrees: Double) {
        if abs(imageView.frameCenterRotation) > 0.01 {
            imageView.frameCenterRotation = 0
        }
        let frameNeedsUpdate = abs(imageView.frame.origin.x) > 0.25
            || abs(imageView.frame.origin.y) > 0.25
            || abs(imageView.frame.width - targetSize.width) > 0.25
            || abs(imageView.frame.height - targetSize.height) > 0.25
        if frameNeedsUpdate {
            imageView.frame = NSRect(origin: .zero, size: targetSize)
        }
        if let clickable = imageView as? ClickableImageView {
            clickable.applyRotation(rotationDegrees, containerSize: targetSize)
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObserving()
        coordinator.svgSharpener?.detach()
        coordinator.animationPlayer?.stop()
    }

    @MainActor
    final class Coordinator {
        var zoomScale: Binding<Double>
        var onToggleChromeless: () -> Void
        var isChromeless: Bool = false
        weak var scrollView: NSScrollView?
        var imageView: ClickableImageView?
        var lastAssetID: String = ""
        var lastAppliedSize: NSSize = .zero
        var lastAppliedRotation: Double = .nan
        var lastAppliedImage: ObjectIdentifier? = nil
        var colorFilter: CIFilter?
        var lastFilterParams: (Double, Double, Double) = (0, 1, 1)
        var isLiveMagnifying: Bool = false
        var svgSharpener: SVGZoomSharpener?
        var animationPlayer: AnimatedLayerPlayer?
        private var lastSliderSync: TimeInterval = 0
        private var observers: [NSObjectProtocol] = []

        init(zoomScale: Binding<Double>, onToggleChromeless: @escaping () -> Void) {
            self.zoomScale = zoomScale
            self.onToggleChromeless = onToggleChromeless
        }

        func startObserving(_ scrollView: NSScrollView) {
            let nc = NotificationCenter.default
            observers.append(
                nc.addObserver(forName: NSScrollView.willStartLiveMagnifyNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isLiveMagnifying = true
                    }
                }
            )
            observers.append(
                nc.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let sv = self.scrollView else { return }
                        self.isLiveMagnifying = false
                        var mag = Double(sv.magnification)
                        if abs(mag - 1.0) < 0.05 {
                            mag = 1.0
                            let center = NSPoint(
                                x: sv.documentView?.bounds.midX ?? 0,
                                y: sv.documentView?.bounds.midY ?? 0
                            )
                            sv.animator().setMagnification(1.0, centeredAt: center)
                        }
                        self.zoomScale.wrappedValue = mag
                    }
                }
            )
            // Throttle slider sync during live pinch (and skip completely in Total Full Screen where slider is hidden)
            observers.append(
                nc.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.isLiveMagnifying, !self.isChromeless, let sv = self.scrollView else { return }
                        let now = ProcessInfo.processInfo.systemUptime
                        guard now - self.lastSliderSync >= 0.06 else { return }
                        self.lastSliderSync = now
                        let current = Double(sv.magnification)
                        if abs(self.zoomScale.wrappedValue - current) > 0.015 {
                            self.zoomScale.wrappedValue = current
                        }
                    }
                }
            )
            scrollView.contentView.postsBoundsChangedNotifications = true
        }

        func stopObserving() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            observers.removeAll()
        }
    }
}

private final class ResponsiveZoomScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

final class ClickableImageView: NSView {
    var onSingleClick: () -> Void = {}
    private var downPoint: NSPoint?
    let imageLayer = CALayer()
    private(set) var appliedRotationDegrees: Double = 0
    /// Live frame of an animated GIF/WebP/APNG; shown instead of `image` while set.
    private var animationFrame: CGImage?

    var image: NSImage? {
        didSet {
            guard image !== oldValue else { return }
            applyImageToLayer()
        }
    }

    /// Shows one animation frame (nil returns to the still picture). Same layer, so zoom, pan,
    /// rotation and Quick Edit filters apply unchanged.
    func showAnimationFrame(_ frame: CGImage?) {
        animationFrame = frame
        guard let frame else {
            applyImageToLayer()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = frame
        CATransaction.commit()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    private func configureLayers() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        if let rootLayer = layer {
            rootLayer.masksToBounds = false
            if imageLayer.superlayer !== rootLayer {
                rootLayer.addSublayer(imageLayer)
            }
        }
        imageLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspect)
        applyImageToLayer()
        applyRotation(appliedRotationDegrees, containerSize: bounds.size)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyImageToLayer()
        applyRotation(appliedRotationDegrees, containerSize: bounds.size)
    }

    override func layout() {
        super.layout()
        applyRotation(appliedRotationDegrees, containerSize: bounds.size)
    }

    func applyRotation(_ degrees: Double, containerSize: NSSize) {
        appliedRotationDegrees = degrees
        if let rootLayer = layer, imageLayer.superlayer !== rootLayer {
            rootLayer.addSublayer(imageLayer)
        }
        let w = max(1, containerSize.width)
        let h = max(1, containerSize.height)
        let normalized = ((Int(degrees.rounded()) % 360) + 360) % 360
        let quarterTurn = normalized % 180 != 0
        let contentW = quarterTurn ? h : w
        let contentH = quarterTurn ? w : h
        let radians = -CGFloat(degrees) * .pi / 180.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        imageLayer.position = CGPoint(x: w * 0.5, y: h * 0.5)
        imageLayer.bounds = CGRect(x: 0, y: 0, width: contentW, height: contentH)
        imageLayer.transform = CATransform3DMakeRotation(radians, 0, 0, 1)
        CATransaction.commit()
    }

    private func applyImageToLayer() {
        if let rootLayer = layer, imageLayer.superlayer !== rootLayer {
            rootLayer.addSublayer(imageLayer)
        }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ZoomableImageScrollView.configureLayerFiltering(imageLayer, gravity: .resizeAspect)
        imageLayer.contentsScale = scale
        if let animationFrame {
            imageLayer.contents = animationFrame
        } else if let image {
            imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? image
        } else {
            imageLayer.contents = nil
        }
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        downPoint = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = downPoint else { return }
        downPoint = nil
        let dx = event.locationInWindow.x - start.x
        let dy = event.locationInWindow.y - start.y
        if hypot(dx, dy) < 4 {
            onSingleClick()
        }
    }
}

/// Keeps the document view centered inside the scroll view whenever it is smaller than the viewport.
private final class CenteringClipView: NSClipView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let constrained = constrainBoundsRect(bounds)
        if bounds.origin != constrained.origin {
            scroll(to: constrained.origin)
        }
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let docView = documentView else { return rect }
        let docFrame = docView.frame
        if rect.width > docFrame.width {
            rect.origin.x = ((docFrame.minX + (docFrame.width - rect.width) / 2.0) * 2).rounded() / 2
        }
        if rect.height > docFrame.height {
            rect.origin.y = ((docFrame.minY + (docFrame.height - rect.height) / 2.0) * 2).rounded() / 2
        }
        return rect
    }
}

struct StudioVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.showsSharingServiceButton = false
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

struct FilmstripThumb: View, Equatable {
    let item: AssetItem
    let isActive: Bool
    var deferDiskLoad: Bool = false
    let action: () -> Void

    @ViewState private var thumb: NSImage?

    nonisolated static func == (lhs: FilmstripThumb, rhs: FilmstripThumb) -> Bool {
        lhs.item.id == rhs.item.id
            && lhs.isActive == rhs.isActive
            && lhs.deferDiskLoad == rhs.deferDiskLoad
    }

    init(item: AssetItem, isActive: Bool, deferDiskLoad: Bool = false, action: @escaping () -> Void) {
        self.item = item
        self.isActive = isActive
        self.deferDiskLoad = deferDiskLoad
        self.action = action
        // Synchronously adopt RAM-hot preview so Frame 1 of open never triggers 25–40 @MainActor
        // `@State` mutations right during HeroZoom peak launch acceleration.
        _thumb = SwiftUI.State(initialValue: ThumbnailCache.shared.syncPreviewImage(for: item))
    }

    var body: some View {
        let displayThumb = thumb ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)

        Button(action: action) {
            Color.clear
                .frame(width: isActive ? 68 : 50, height: isActive ? 48 : 38)
                .overlay {
                    if let displayThumb {
                        Image(nsImage: displayThumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .allowsHitTesting(false)
                    } else {
                        StudioTheme.bgSurface
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isActive ? StudioTheme.accentFocus : Color.white.opacity(0.08), lineWidth: isActive ? 2 : 1)
                )
                .opacity(isActive ? 1.0 : 0.62)
                .frame(height: 68)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: "\(item.id)|\(deferDiskLoad)") {
            guard thumb == nil, !deferDiskLoad else { return }
            if let hot = ThumbnailCache.shared.syncPreviewImage(for: item) {
                thumb = hot
                return
            }
            let smallSize = CGFloat(ThumbnailCache.smallTier)
            thumb = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: smallSize, lane: .grid, highPriority: isActive
            )?.nsImage
        }
    }
}


/// The zoom slider, drawn exactly like the grid's size slider but without its size marks.
///
/// macOS gives a slider with size marks a narrower, upright knob than one without. So this is set up
/// with marks, like the grid's slider (same knob), and simply doesn't draw them. It still slides smoothly
/// (it doesn't snap to the marks).
struct MarkFreeZoomSlider: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var onEditingChanged: (Bool) -> Void
    var onDoubleClick: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> ZoomNSSlider {
        let slider = ZoomNSSlider()
        slider.cell = MarkFreeSliderCell()
        slider.controlSize = .mini
        slider.isContinuous = true
        slider.numberOfTickMarks = 7          // same as the grid's slider, so the knob matches
        slider.allowsTickMarkValuesOnly = false
        slider.trackFillColor = NSColor(StudioTheme.textSecondary)
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.coordinator = context.coordinator
        return slider
    }

    func updateNSView(_ slider: ZoomNSSlider, context: Context) {
        context.coordinator.parent = self
        if slider.controlSize != .mini { slider.controlSize = .mini }
        if !slider.isTrackingDrag, abs(slider.doubleValue - value) > 0.0005 {
            slider.doubleValue = value
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: MarkFreeZoomSlider
        init(parent: MarkFreeZoomSlider) { self.parent = parent }

        @objc func changed(_ sender: NSSlider) {
            parent.value = sender.doubleValue
        }
    }

    final class ZoomNSSlider: NSSlider {
        weak var coordinator: Coordinator?
        private(set) var isTrackingDrag = false

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                coordinator?.parent.onDoubleClick()
                return
            }
            isTrackingDrag = true
            coordinator?.parent.onEditingChanged(true)
            defer {
                isTrackingDrag = false
                coordinator?.parent.onEditingChanged(false)
            }
            super.mouseDown(with: event) // tracks the drag until the mouse is released
        }
    }

    /// Draws the bar and knob only (not the size marks) and disables AppKit's magnetic tick-mark
    /// snapping (which still catches at every hidden tick even when `allowsTickMarkValuesOnly = false`).
    final class MarkFreeSliderCell: NSSliderCell {
        override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
            drawBar(inside: barRect(flipped: controlView.isFlipped), flipped: controlView.isFlipped)
            drawKnob()
        }

        override func drawTickMarks() {}

        override func closestTickMarkValue(toValue value: Double) -> Double { value }

        override func indexOfTickMark(at point: NSPoint) -> Int { NSNotFound }
    }
}
