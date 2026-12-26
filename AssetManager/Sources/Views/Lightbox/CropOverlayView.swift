import AppKit
import QuartzCore
import SwiftUI

/// Standard aspect ratio presets for the Lightbox crop tool (Apple Photos / Lightroom parity).
enum CropAspectPreset: String, CaseIterable, Identifiable, Equatable {
    case free = "Free"
    case original = "Original"
    case square = "1:1"
    case fourThree = "4:3"
    case threeTwo = "3:2"
    case sixteenNine = "16:9"

    var id: String { rawValue }

    /// Visual width / height ratio for this preset, or `nil` for Freeform.
    func ratio(forImageAspect imageAspect: CGFloat, portrait: Bool = false) -> CGFloat? {
        let base: CGFloat?
        switch self {
        case .free: return nil
        case .original: return max(0.1, imageAspect)
        case .square: base = 1.0
        case .fourThree: base = 4.0 / 3.0
        case .threeTwo: base = 3.0 / 2.0
        case .sixteenNine: base = 16.0 / 9.0
        }
        guard let b = base else { return nil }
        return portrait ? (1.0 / b) : b
    }
}

/// Pure normalized-coordinate crop math (`[0, 1] × [0, 1]`, top-left origin matching UI display).
enum CropGeometry {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    enum Handle: Equatable {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case inside, outside

        var isCorner: Bool {
            switch self {
            case .topLeft, .topRight, .bottomLeft, .bottomRight: return true
            default: return false
            }
        }
    }

    /// Clamps a normalized crop rectangle safely inside `[0, 1] × [0, 1]`.
    static func clamped(_ rect: CGRect, minSize: CGFloat = 0.04) -> CGRect {
        let w = min(1.0, max(minSize, rect.width))
        let h = min(1.0, max(minSize, rect.height))
        let x = min(max(0, rect.minX), 1.0 - w)
        let y = min(max(0, rect.minY), 1.0 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Hit-tests a point in view coordinates against the pixel crop rectangle inside `imageFrame`.
    static func hitTest(
        point: CGPoint,
        imageFrame: CGRect,
        cropRect: CGRect,
        cornerRadius: CGFloat = 15,
        edgeThickness: CGFloat = 10
    ) -> Handle {
        let box = pixelRect(for: cropRect, in: imageFrame)
        let corners: [(Handle, CGPoint)] = [
            (.topLeft, CGPoint(x: box.minX, y: box.minY)),
            (.topRight, CGPoint(x: box.maxX, y: box.minY)),
            (.bottomLeft, CGPoint(x: box.minX, y: box.maxY)),
            (.bottomRight, CGPoint(x: box.maxX, y: box.maxY))
        ]
        var bestCorner: (Handle, CGFloat)?
        for (h, c) in corners {
            let d = hypot(point.x - c.x, point.y - c.y)
            if d <= cornerRadius, bestCorner == nil || d < bestCorner!.1 {
                bestCorner = (h, d)
            }
        }
        if let hit = bestCorner { return hit.0 }

        let inXBand = point.x >= box.minX - edgeThickness && point.x <= box.maxX + edgeThickness
        let inYBand = point.y >= box.minY - edgeThickness && point.y <= box.maxY + edgeThickness
        if inXBand && abs(point.y - box.minY) <= edgeThickness { return .top }
        if inXBand && abs(point.y - box.maxY) <= edgeThickness { return .bottom }
        if inYBand && abs(point.x - box.minX) <= edgeThickness { return .left }
        if inYBand && abs(point.x - box.maxX) <= edgeThickness { return .right }

        if box.contains(point) { return .inside }
        return .outside
    }

    static func pixelRect(for normalized: CGRect, in imageFrame: CGRect) -> CGRect {
        CGRect(
            x: imageFrame.minX + normalized.minX * imageFrame.width,
            y: imageFrame.minY + normalized.minY * imageFrame.height,
            width: normalized.width * imageFrame.width,
            height: normalized.height * imageFrame.height
        )
    }

    /// Fits the largest rectangle of visual ratio `targetRatio` centered inside the full image
    /// (preserving the current center when possible, clamped inside `[0, 1]`).
    static func fittedRect(
        targetRatio: CGFloat,
        around current: CGRect,
        imageAspect: CGFloat
    ) -> CGRect {
        let imgAspect = max(0.05, imageAspect)
        let normRatio = max(0.05, targetRatio / imgAspect) // normalized width / normalized height
        let w: CGFloat
        let h: CGFloat
        if normRatio >= 1.0 {
            w = 1.0
            h = 1.0 / normRatio
        } else {
            h = 1.0
            w = normRatio
        }
        let cx = current.midX
        let cy = current.midY
        return clamped(CGRect(x: cx - w * 0.5, y: cy - h * 0.5, width: w, height: h))
    }

    /// Applies a drag delta (in normalized image units) to `startRect` for a given `handle`.
    /// When `lockedRatio` is non-nil (visual width/height), preserves that exact aspect ratio.
    static func applyDrag(
        handle: Handle,
        startRect: CGRect,
        deltaNormalized delta: CGSize,
        lockedRatio: CGFloat?,
        imageAspect: CGFloat,
        minNormalizedSize: CGFloat = 0.04
    ) -> CGRect {
        switch handle {
        case .inside:
            let nx = min(max(0, startRect.minX + delta.width), 1.0 - startRect.width)
            let ny = min(max(0, startRect.minY + delta.height), 1.0 - startRect.height)
            return CGRect(x: nx, y: ny, width: startRect.width, height: startRect.height)

        case .outside:
            return startRect

        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            return resizeCorner(
                handle: handle,
                startRect: startRect,
                delta: delta,
                lockedRatio: lockedRatio,
                imageAspect: imageAspect,
                minSize: minNormalizedSize
            )

        case .top, .bottom, .left, .right:
            return resizeEdge(
                handle: handle,
                startRect: startRect,
                delta: delta,
                lockedRatio: lockedRatio,
                imageAspect: imageAspect,
                minSize: minNormalizedSize
            )
        }
    }

    /// Builds a normalized crop rect when dragging from `anchor` to `current` in image-normalized coords.
    static func rectFromNewDrag(
        anchor: CGPoint,
        current: CGPoint,
        lockedRatio: CGFloat?,
        imageAspect: CGFloat,
        minNormalizedSize: CGFloat = 0.04
    ) -> CGRect {
        let a = CGPoint(x: min(max(0, anchor.x), 1), y: min(max(0, anchor.y), 1))
        let b = CGPoint(x: min(max(0, current.x), 1), y: min(max(0, current.y), 1))
        let dx = b.x - a.x
        let dy = b.y - a.y
        var w = max(minNormalizedSize, abs(dx))
        var h = max(minNormalizedSize, abs(dy))

        if let ratio = lockedRatio {
            let normRatio = max(0.05, ratio / max(0.05, imageAspect))
            let maxW = dx >= 0 ? (1.0 - a.x) : a.x
            let maxH = dy >= 0 ? (1.0 - a.y) : a.y
            if w / max(0.001, h) > normRatio {
                h = w / normRatio
            } else {
                w = h * normRatio
            }
            if w > maxW {
                w = maxW
                h = w / normRatio
            }
            if h > maxH {
                h = maxH
                w = h * normRatio
            }
        }

        let x = dx >= 0 ? a.x : max(0, a.x - w)
        let y = dy >= 0 ? a.y : max(0, a.y - h)
        return clamped(CGRect(x: x, y: y, width: w, height: h), minSize: minNormalizedSize)
    }

    /// Converts top-left UI normalized crop rect into bottom-left CoreImage pixel rect.
    nonisolated static func ciCropRect(from normalized: CGRect, extent: CGRect) -> CGRect {
        let clampedNorm = CGRect(
            x: min(max(0, normalized.minX), 1),
            y: min(max(0, normalized.minY), 1),
            width: min(max(0.01, normalized.width), 1),
            height: min(max(0.01, normalized.height), 1)
        )
        let w = extent.width
        let h = extent.height
        let ciX = (extent.minX + w * clampedNorm.minX).rounded()
        let ciY = (extent.minY + h * (1.0 - min(1.0, clampedNorm.maxY))).rounded()
        let ciW = max(1, (w * clampedNorm.width).rounded())
        let ciH = max(1, (h * clampedNorm.height).rounded())
        return CGRect(x: ciX, y: ciY, width: ciW, height: ciH).intersection(extent)
    }

    private static func resizeCorner(
        handle: Handle,
        startRect: CGRect,
        delta: CGSize,
        lockedRatio: CGFloat?,
        imageAspect: CGFloat,
        minSize: CGFloat
    ) -> CGRect {
        let movesLeft = (handle == .topLeft || handle == .bottomLeft)
        let movesTop = (handle == .topLeft || handle == .topRight)

        let anchorX = movesLeft ? startRect.maxX : startRect.minX
        let anchorY = movesTop ? startRect.maxY : startRect.minY

        let rawX = (movesLeft ? startRect.minX : startRect.maxX) + delta.width
        let rawY = (movesTop ? startRect.minY : startRect.maxY) + delta.height

        let maxW = movesLeft ? anchorX : (1.0 - anchorX)
        let maxH = movesTop ? anchorY : (1.0 - anchorY)

        var w = movesLeft ? (anchorX - rawX) : (rawX - anchorX)
        var h = movesTop ? (anchorY - rawY) : (rawY - anchorY)

        if let ratio = lockedRatio {
            let normRatio = max(0.05, ratio / max(0.05, imageAspect))
            let minW = max(minSize, minSize * normRatio)
            let minH = minW / normRatio
            w = max(minW, w)
            h = max(minH, h)
            // Drive by whichever axis changed more proportionally.
            if w / normRatio >= h {
                h = w / normRatio
            } else {
                w = h * normRatio
            }
            if w > maxW {
                w = maxW
                h = w / normRatio
            }
            if h > maxH {
                h = maxH
                w = h * normRatio
            }
        } else {
            w = min(max(minSize, w), maxW)
            h = min(max(minSize, h), maxH)
        }

        let x = movesLeft ? (anchorX - w) : anchorX
        let y = movesTop ? (anchorY - h) : anchorY
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func resizeEdge(
        handle: Handle,
        startRect: CGRect,
        delta: CGSize,
        lockedRatio: CGFloat?,
        imageAspect: CGFloat,
        minSize: CGFloat
    ) -> CGRect {
        guard let ratio = lockedRatio else {
            var left = startRect.minX
            var right = startRect.maxX
            var top = startRect.minY
            var bottom = startRect.maxY
            switch handle {
            case .left:
                left = min(max(0, startRect.minX + delta.width), right - minSize)
            case .right:
                right = max(min(1, startRect.maxX + delta.width), left + minSize)
            case .top:
                top = min(max(0, startRect.minY + delta.height), bottom - minSize)
            case .bottom:
                bottom = max(min(1, startRect.maxY + delta.height), top + minSize)
            default:
                break
            }
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }

        // Aspect-locked edge drag: keep opposite edge fixed and expand/shrink symmetrically on the perpendicular axis.
        let normRatio = max(0.05, ratio / max(0.05, imageAspect))
        let minW = max(minSize, minSize * normRatio)
        let minH = minW / normRatio

        switch handle {
        case .left, .right:
            let anchorX = (handle == .left) ? startRect.maxX : startRect.minX
            let maxW = (handle == .left) ? anchorX : (1.0 - anchorX)
            let rawW = (handle == .left) ? (startRect.width - delta.width) : (startRect.width + delta.width)
            let maxHFromCenter = min(startRect.midY, 1.0 - startRect.midY) * 2.0
            let maxWFromHeight = min(1.0, maxHFromCenter > 0 ? maxHFromCenter : 1.0) * normRatio
            var w = min(max(minW, rawW), min(maxW, maxWFromHeight))
            var h = w / normRatio
            if h > 1.0 { h = 1.0; w = h * normRatio }
            let x = (handle == .left) ? (anchorX - w) : anchorX
            let y = min(max(0, startRect.midY - h * 0.5), 1.0 - h)
            return CGRect(x: x, y: y, width: w, height: h)

        case .top, .bottom:
            let anchorY = (handle == .top) ? startRect.maxY : startRect.minY
            let maxH = (handle == .top) ? anchorY : (1.0 - anchorY)
            let rawH = (handle == .top) ? (startRect.height - delta.height) : (startRect.height + delta.height)
            let maxWFromCenter = min(startRect.midX, 1.0 - startRect.midX) * 2.0
            let maxHFromWidth = min(1.0, maxWFromCenter > 0 ? maxWFromCenter : 1.0) / normRatio
            var h = min(max(minH, rawH), min(maxH, maxHFromWidth))
            var w = h * normRatio
            if w > 1.0 { w = 1.0; h = w / normRatio }
            let y = (handle == .top) ? (anchorY - h) : anchorY
            let x = min(max(0, startRect.midX - w * 0.5), 1.0 - w)
            return CGRect(x: x, y: y, width: w, height: h)

        default:
            return startRect
        }
    }
}

/// Native AppKit interactive crop overlay covering the entire stage:
/// - `mouseDownCanMoveWindow = false` so dragging corners, edges, or the crop box NEVER moves the app window
/// - Pure GPU `CAShapeLayer` dimmed scrim, rule-of-thirds grid, L-shaped corner brackets, and mid-edge grab bars
/// - Native macOS resize/move cursors on hover and drag
/// - Dragging outside the crop box draws a brand-new crop box (like macOS Preview)
struct CropOverlayRepresentable: NSViewRepresentable {
    let imageFrame: CGRect
    @Binding var cropRect: CGRect
    let lockedRatio: CGFloat?
    let imageAspect: CGFloat

    func makeNSView(context: Context) -> CropOverlayNSView {
        let view = CropOverlayNSView()
        apply(to: view, forceUpdate: true)
        return view
    }

    func updateNSView(_ nsView: CropOverlayNSView, context: Context) {
        apply(to: nsView, forceUpdate: false)
    }

    private func apply(to view: CropOverlayNSView, forceUpdate: Bool) {
        let frameChanged = view.imageFrame != imageFrame
        view.imageFrame = imageFrame
        view.lockedRatio = lockedRatio
        view.imageAspect = imageAspect
        view.onCropChange = { newRect in
            cropRect = newRect
        }
        var rectChanged = false
        if !view.isDragging && view.cropRect != cropRect {
            view.cropRect = cropRect
            rectChanged = true
        }
        if forceUpdate || frameChanged || rectChanged {
            view.updateShapeLayers()
        }
    }

    final class CropOverlayNSView: NSView {
        var imageFrame: CGRect = .zero
        var cropRect: CGRect = CropGeometry.full
        var lockedRatio: CGFloat?
        var imageAspect: CGFloat = 1.0
        var onCropChange: ((CGRect) -> Void)?

        private(set) var isDragging = false
        private var activeHandle: CropGeometry.Handle?
        private var dragStartPoint: CGPoint = .zero
        private var dragStartRect: CGRect = CropGeometry.full
        private var newBoxAnchorNormalized: CGPoint?
        private var didNotifyModifiedDuringDrag = false
        private var hoveredHandle: CropGeometry.Handle = .outside
        private var trackingArea: NSTrackingArea?

        // 5 GPU CAShapeLayers (zero CPU backing bitmap allocation or software shadow blur on drag).
        private let scrimLayer = CAShapeLayer()
        private let thirdsLayer = CAShapeLayer()
        private let frameHaloLayer = CAShapeLayer()
        private let frameLayer = CAShapeLayer()
        private let bracketsLayer = CAShapeLayer()

        private static let disabledLayerActions: [String: CAAction] = [
            "path": NSNull(),
            "fillColor": NSNull(),
            "strokeColor": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull()
        ]

        nonisolated override var isFlipped: Bool { true }
        nonisolated override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setupLayers()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupLayers()
        }

        private var currentBackingScale: CGFloat {
            window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        }

        private func setupLayers() {
            wantsLayer = true
            layerContentsRedrawPolicy = .never

            scrimLayer.fillRule = .evenOdd
            scrimLayer.strokeColor = nil

            thirdsLayer.fillColor = nil
            thirdsLayer.lineWidth = 1.0

            frameHaloLayer.fillColor = nil
            frameHaloLayer.strokeColor = NSColor.black.withAlphaComponent(0.45).cgColor
            frameHaloLayer.lineWidth = 2.5

            frameLayer.fillColor = nil
            frameLayer.strokeColor = NSColor.white.withAlphaComponent(0.95).cgColor
            frameLayer.lineWidth = 1.25

            bracketsLayer.fillColor = nil
            bracketsLayer.strokeColor = NSColor.white.cgColor
            bracketsLayer.lineWidth = 3.0
            bracketsLayer.lineCap = .round
            bracketsLayer.lineJoin = .miter
            bracketsLayer.shadowColor = NSColor.black.withAlphaComponent(0.65).cgColor
            bracketsLayer.shadowRadius = 3
            bracketsLayer.shadowOpacity = 1
            // Core Animation shadowOffset is always bottom-up on macOS, so -1 points downward visually.
            bracketsLayer.shadowOffset = CGSize(width: 0, height: -1)

            let scale = currentBackingScale
            for shape in [scrimLayer, thirdsLayer, frameHaloLayer, frameLayer, bracketsLayer] {
                // Keep `isGeometryFlipped = false`: the flipped NSView backing layer already flips
                // sublayer geometry (`contentsAreFlipped() == true`), so flipping the child would double-flip.
                shape.actions = Self.disabledLayerActions
                shape.contentsScale = scale
                shape.isHidden = true
                layer?.addSublayer(shape)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateShapeLayers()
        }

        override func layout() {
            super.layout()
            updateShapeLayers()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseMoved(with event: NSEvent) {
            let pt = convert(event.locationInWindow, from: nil)
            let handle = CropGeometry.hitTest(point: pt, imageFrame: imageFrame, cropRect: cropRect)
            if handle != hoveredHandle {
                hoveredHandle = handle
            }
            updateCursor(for: handle, dragging: false)
        }

        override func mouseExited(with event: NSEvent) {
            hoveredHandle = .outside
            if !isDragging { NSCursor.arrow.set() }
        }

        override func mouseDown(with event: NSEvent) {
            guard imageFrame.width > 10, imageFrame.height > 10 else { return }
            let pt = convert(event.locationInWindow, from: nil)
            let handle = CropGeometry.hitTest(point: pt, imageFrame: imageFrame, cropRect: cropRect)
            activeHandle = handle
            dragStartPoint = pt
            dragStartRect = cropRect
            didNotifyModifiedDuringDrag = false
            isDragging = true
            if handle == .outside, imageFrame.insetBy(dx: -16, dy: -16).contains(pt) {
                let nx = min(max(0, (pt.x - imageFrame.minX) / imageFrame.width), 1)
                let ny = min(max(0, (pt.y - imageFrame.minY) / imageFrame.height), 1)
                newBoxAnchorNormalized = CGPoint(x: nx, y: ny)
            } else {
                newBoxAnchorNormalized = nil
            }
            updateCursor(for: handle, dragging: true)
            updateShapeLayers()
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging, let handle = activeHandle,
                  imageFrame.width > 10, imageFrame.height > 10 else { return }
            let pt = convert(event.locationInWindow, from: nil)

            // Holding Shift on a corner temporarily locks to the starting crop box's aspect ratio.
            let effectiveRatio: CGFloat? = {
                if let lockedRatio { return lockedRatio }
                if event.modifierFlags.contains(.shift), handle.isCorner {
                    return (dragStartRect.width * imageAspect) / max(0.001, dragStartRect.height)
                }
                return nil
            }()

            let next: CGRect
            if handle == .outside {
                guard let anchor = newBoxAnchorNormalized else { return }
                guard hypot(pt.x - dragStartPoint.x, pt.y - dragStartPoint.y) >= 4 else { return }
                let cur = CGPoint(
                    x: (pt.x - imageFrame.minX) / imageFrame.width,
                    y: (pt.y - imageFrame.minY) / imageFrame.height
                )
                next = CropGeometry.rectFromNewDrag(
                    anchor: anchor,
                    current: cur,
                    lockedRatio: effectiveRatio,
                    imageAspect: imageAspect
                )
            } else {
                let delta = CGSize(
                    width: (pt.x - dragStartPoint.x) / imageFrame.width,
                    height: (pt.y - dragStartPoint.y) / imageFrame.height
                )
                next = CropGeometry.applyDrag(
                    handle: handle,
                    startRect: dragStartRect,
                    deltaNormalized: delta,
                    lockedRatio: effectiveRatio,
                    imageAspect: imageAspect
                )
            }

            cropRect = next
            updateShapeLayers()
            // Avoid 60–120Hz SwiftUI LightboxView rebuilds while dragging: only notify once when
            // transitioning off the untouched full frame so Reset activates immediately; final rect commits on mouseUp.
            if !didNotifyModifiedDuringDrag && dragStartRect == CropGeometry.full && next != CropGeometry.full {
                didNotifyModifiedDuringDrag = true
                onCropChange?(next)
            }
        }

        override func mouseUp(with event: NSEvent) {
            let finalRect = cropRect
            let shouldCommit = isDragging && (finalRect != dragStartRect || didNotifyModifiedDuringDrag)
            isDragging = false
            activeHandle = nil
            newBoxAnchorNormalized = nil
            didNotifyModifiedDuringDrag = false
            let pt = convert(event.locationInWindow, from: nil)
            let handle = CropGeometry.hitTest(point: pt, imageFrame: imageFrame, cropRect: cropRect)
            hoveredHandle = handle
            updateCursor(for: handle, dragging: false)
            updateShapeLayers()
            if shouldCommit {
                onCropChange?(finalRect)
            }
        }

        private func updateCursor(for handle: CropGeometry.Handle, dragging: Bool) {
            switch handle {
            case .top, .bottom:
                NSCursor.resizeUpDown.set()
            case .left, .right:
                NSCursor.resizeLeftRight.set()
            case .topLeft:
                NSCursor.frameResize(position: .topLeft, directions: .all).set()
            case .topRight:
                NSCursor.frameResize(position: .topRight, directions: .all).set()
            case .bottomLeft:
                NSCursor.frameResize(position: .bottomLeft, directions: .all).set()
            case .bottomRight:
                NSCursor.frameResize(position: .bottomRight, directions: .all).set()
            case .inside:
                (dragging ? NSCursor.closedHand : NSCursor.openHand).set()
            case .outside:
                NSCursor.arrow.set()
            }
        }

        func updateShapeLayers() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            let allShapes = [scrimLayer, thirdsLayer, frameHaloLayer, frameLayer, bracketsLayer]
            guard imageFrame.width > 10, imageFrame.height > 10 else {
                for shape in allShapes {
                    shape.isHidden = true
                }
                return
            }

            let scale = currentBackingScale
            for shape in allShapes {
                shape.isHidden = false
                if shape.frame != bounds {
                    shape.frame = bounds
                }
                if shape.contentsScale != scale {
                    shape.contentsScale = scale
                }
            }

            let box = CropGeometry.pixelRect(for: cropRect, in: imageFrame)

            // 1. Dimmed outer scrim strictly over the cropped-out portions of the image.
            let scrimPath = CGMutablePath()
            scrimPath.addRect(imageFrame)
            scrimPath.addRect(box)
            scrimLayer.fillColor = NSColor.black.withAlphaComponent(isDragging ? 0.62 : 0.54).cgColor
            scrimLayer.path = scrimPath

            // 2. Rule-of-thirds interior hairlines (brighten subtly while dragging).
            let thirdsPath = CGMutablePath()
            for frac in [CGFloat(1.0 / 3.0), CGFloat(2.0 / 3.0)] {
                let x = (box.minX + box.width * frac).rounded() + 0.5
                thirdsPath.move(to: CGPoint(x: x, y: box.minY))
                thirdsPath.addLine(to: CGPoint(x: x, y: box.maxY))
                let y = (box.minY + box.height * frac).rounded() + 0.5
                thirdsPath.move(to: CGPoint(x: box.minX, y: y))
                thirdsPath.addLine(to: CGPoint(x: box.maxX, y: y))
            }
            thirdsLayer.strokeColor = NSColor.white.withAlphaComponent(isDragging ? 0.42 : 0.22).cgColor
            thirdsLayer.path = thirdsPath

            // 3. Crisp 1.25pt white crop frame with subtle dark outer halo so it's readable on bright whites.
            let boxPath = CGPath(rect: box, transform: nil)
            frameHaloLayer.path = boxPath
            frameLayer.path = boxPath

            // 4. Apple Photos / Lightroom L-shaped corner brackets + mid-edge grab bars.
            let arm = min(18, min(box.width, box.height) * 0.28)
            let edgeBar = min(22, min(box.width, box.height) * 0.25)
            let brackets = CGMutablePath()
            // Top-left
            brackets.move(to: CGPoint(x: box.minX - 0.5, y: box.minY + arm))
            brackets.addLine(to: CGPoint(x: box.minX - 0.5, y: box.minY - 0.5))
            brackets.addLine(to: CGPoint(x: box.minX + arm, y: box.minY - 0.5))
            // Top-right
            brackets.move(to: CGPoint(x: box.maxX - arm, y: box.minY - 0.5))
            brackets.addLine(to: CGPoint(x: box.maxX + 0.5, y: box.minY - 0.5))
            brackets.addLine(to: CGPoint(x: box.maxX + 0.5, y: box.minY + arm))
            // Bottom-left
            brackets.move(to: CGPoint(x: box.minX - 0.5, y: box.maxY - arm))
            brackets.addLine(to: CGPoint(x: box.minX - 0.5, y: box.maxY + 0.5))
            brackets.addLine(to: CGPoint(x: box.minX + arm, y: box.maxY + 0.5))
            // Bottom-right
            brackets.move(to: CGPoint(x: box.maxX - arm, y: box.maxY + 0.5))
            brackets.addLine(to: CGPoint(x: box.maxX + 0.5, y: box.maxY + 0.5))
            brackets.addLine(to: CGPoint(x: box.maxX + 0.5, y: box.maxY - arm))

            if edgeBar >= 8 {
                // Mid-edge bars
                brackets.move(to: CGPoint(x: box.midX - edgeBar * 0.5, y: box.minY - 0.5))
                brackets.addLine(to: CGPoint(x: box.midX + edgeBar * 0.5, y: box.minY - 0.5))

                brackets.move(to: CGPoint(x: box.midX - edgeBar * 0.5, y: box.maxY + 0.5))
                brackets.addLine(to: CGPoint(x: box.midX + edgeBar * 0.5, y: box.maxY + 0.5))

                brackets.move(to: CGPoint(x: box.minX - 0.5, y: box.midY - edgeBar * 0.5))
                brackets.addLine(to: CGPoint(x: box.minX - 0.5, y: box.midY + edgeBar * 0.5))

                brackets.move(to: CGPoint(x: box.maxX + 0.5, y: box.midY - edgeBar * 0.5))
                brackets.addLine(to: CGPoint(x: box.maxX + 0.5, y: box.midY + edgeBar * 0.5))
            }
            bracketsLayer.path = brackets
        }
    }
}

/// Quiet Studio Dark option button for the docked crop bar (`6pt` radius, `bgChip` + hairline border
/// when active, `bgSurfaceHover` on hover, zero shadows or nested pills).
struct CropBarOptionButton: View {
    let title: String
    let isActive: Bool
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(11.5, weight: isActive ? .medium : .regular))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(
                    isDisabled
                        ? StudioTheme.textMuted.opacity(0.8)
                        : (isActive || isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                )
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(
                            isActive
                                ? StudioTheme.bgChip
                                : ((!isDisabled && isHovered) ? StudioTheme.bgSurfaceHover : Color.clear)
                        )
                        .overlay {
                            if isActive {
                                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            }
                        }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

/// Quiet Studio Dark icon toggle for the docked crop bar (matches top-bar icon buttons in `DESIGN.md`).
struct CropBarIconButton: View {
    let systemName: String
    let isActive: Bool
    let isDisabled: Bool
    let help: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5))
                .foregroundStyle(
                    isDisabled
                        ? StudioTheme.textMuted.opacity(0.8)
                        : (isActive || isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                )
                .frame(width: 26, height: 24)
                .background {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(
                            isDisabled
                                ? Color.clear
                                : (isActive ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
                        )
                        .overlay {
                            if isActive && !isDisabled {
                                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            }
                        }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(isDisabled)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

/// Quiet secondary text button with subtle Studio Dark hover feedback.
struct CropBarTextButton: View {
    let title: String
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(11.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(
                    isDisabled
                        ? StudioTheme.textMuted.opacity(0.8)
                        : (isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                )
                .padding(.horizontal, 8)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

struct CropBarPrimaryButton: View {
    let title: String
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(11.5, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isDisabled ? StudioTheme.textMuted : StudioTheme.bgCanvas)
                .padding(.horizontal, 12)
                .frame(height: 24)
                .background(
                    isDisabled
                        ? StudioTheme.bgChip
                        : StudioTheme.textPrimary.opacity(isHovered ? 0.88 : 1.0),
                    in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

/// Shared Studio Dark docked bottom tool-bar container used by both Crop and Edit panels.
struct LightboxToolBarContainerModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .fill(StudioTheme.bgSurface)
            )
            .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .stroke(StudioTheme.borderStrong, lineWidth: 1)
            )
            .padding(.bottom, 12)
    }
}
