import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Renders `CardFormatBadge` pills (`PDF`, `GIF`, `4:12`, etc.) into Retina `CGImage`s once per unique string,
/// avoiding per-card SwiftUI views or blurry `CATextLayer` rasterization.
@MainActor
final class NativeGridBadgeCache {
    static let shared = NativeGridBadgeCache()

    struct Entry {
        let image: CGImage
        let size: CGSize
    }

    private var cache: [String: Entry] = [:]

    func badge(for text: String, scale: CGFloat) -> Entry? {
        let s = max(1, min(3, scale.rounded()))
        let key = "\(text)@\(Int(s))"
        if let hit = cache[key] { return hit }

        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        let fg = NSColor(srgbRed: 0xF4 / 255.0, green: 0xF4 / 255.0, blue: 0xF6 / 255.0, alpha: 1.0)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textBounds = attrStr.size()

        let padH: CGFloat = 8
        let padV: CGFloat = 2
        let w = ceil(textBounds.width) + padH * 2
        let h = ceil(textBounds.height) + padV * 2
        let pxW = max(1, Int(ceil(w * s)))
        let pxH = max(1, Int(ceil(h * s)))

        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }

        ctx.scaleBy(x: s, y: s)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let bgPath = CGPath(roundedRect: rect.insetBy(dx: 0.375, dy: 0.375), cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        ctx.fillPath()

        ctx.addPath(bgPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokePath()

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        attrStr.draw(at: NSPoint(x: padH, y: floor((h - textBounds.height) * 0.5)))
        NSGraphicsContext.restoreGraphicsState()

        guard let cg = ctx.makeImage() else { return nil }
        let entry = Entry(image: cg, size: CGSize(width: w, height: h))
        if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
        cache[key] = entry
        return entry
    }
}

/// Renders the selected-card bottom scrim + filename bar into a cached Retina `CGImage` (LRU-bounded),
/// matching `AssetTileView`'s exact gradient stops, typography, shadow, and middle truncation.
@MainActor
final class NativeGridNameBarCache {
    static let shared = NativeGridNameBarCache()

    static let barHeight: CGFloat = 40 // 18pt top fade + ~14pt text + 8pt bottom pad

    private struct Key: Hashable {
        let name: String
        let widthBucket: Int
        let scale: Int
    }

    private var cache: [Key: CGImage] = [:]
    private var order: [Key] = []
    private let maxEntries = 128

    func barImage(name: String, cardWidth: CGFloat, scale: CGFloat) -> CGImage? {
        let bucket = max(48, Int((cardWidth / 8.0).rounded()) * 8)
        let s = max(1, min(3, Int(scale.rounded())))
        let key = Key(name: name, widthBucket: bucket, scale: s)
        if let hit = cache[key] { return hit }

        let w = CGFloat(bucket)
        let h = Self.barHeight
        let pxW = max(1, Int(w) * s)
        let pxH = max(1, Int(h) * s)
        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }

        ctx.scaleBy(x: CGFloat(s), y: CGFloat(s))

        // 3-stop vertical scrim matching `AssetTileView` (0 @ top -> 0.56 @ 52% -> 0.84 @ bottom).
        // CGContext origin is bottom-left: y=0 is bottom (0.84), y=h is top (0.0).
        let colors = [
            NSColor.black.withAlphaComponent(0.84).cgColor,
            NSColor.black.withAlphaComponent(0.56).cgColor,
            NSColor.black.withAlphaComponent(0.0).cgColor
        ] as CFArray
        let locs: [CGFloat] = [0.0, 0.48, 1.0]
        if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: locs) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
        }

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        let fg = NSColor(srgbRed: 0xF4 / 255.0, green: 0xF4 / 255.0, blue: 0xF6 / 255.0, alpha: 1.0)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: fg,
            .paragraphStyle: para,
            .shadow: shadow
        ]
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let textRect = CGRect(x: 8, y: 7, width: max(8, w - 16), height: 15)
        (name as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        guard let cg = ctx.makeImage() else { return nil }
        cache[key] = cg
        order.append(key)
        if order.count > maxEntries {
            let evicted = order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        return cg
    }
}

/// Recycled GPU `CALayer` representing one asset card inside `NativeGridDocumentView`.
///
/// Layer structure (exact visual parity with `AssetTileView`):
/// - `self` (unmasked container, `zPosition = isSelected ? 2 : 0`)
///   - `imageLayer` (`cornerRadius = 6`, `masksToBounds = true`, `contentsGravity = .resize` + aspect-fill `contentsRect`)
///     - `placeholderLayer` (centered subtle SF Symbol, hidden once any preview loads)
///     - `selectedBarLayer` (bottom scrim + filename, visible only when `isSelected`)
///     - `badgeLayer` (top-right format/duration pill, cached Retina `CGImage`)
///   - `borderLayer` (straddles card edge outside `imageLayer` so 2pt focus ring matches SwiftUI `.stroke`)
@MainActor
final class NativeGridTileLayer: CALayer {
    static let noActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "contentsRect": NSNull(),
        "contentsScale": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull(),
        "cornerRadius": NSNull(),
        "zPosition": NSNull(),
        "transform": NSNull()
    ]

    static let bgSurfaceCG: CGColor = NSColor(
        srgbRed: 0x18 / 255.0, green: 0x18 / 255.0, blue: 0x1C / 255.0, alpha: 1.0
    ).cgColor
    static let focusRingCG: CGColor = NSColor(
        srgbRed: 0xE8 / 255.0, green: 0xE8 / 255.0, blue: 0xEE / 255.0, alpha: 1.0
    ).cgColor
    static let borderStrongCG: CGColor = NSColor(
        srgbRed: 0x38 / 255.0, green: 0x38 / 255.0, blue: 0x42 / 255.0, alpha: 1.0
    ).cgColor
    static let hairlineCG: CGColor = NSColor.white.withAlphaComponent(0.06).cgColor

    private static let photoIconCG: CGImage? = renderSymbol("photo")
    private static let filmIconCG: CGImage? = renderSymbol("film")

    private static func renderSymbol(_ name: String) -> CGImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 18, weight: .light)
        guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
            return nil
        }
        let size = NSSize(width: 28, height: 24)
        let s: CGFloat = 2
        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: Int(size.width * s), height: Int(size.height * s),
            bitsPerComponent: 8, bytesPerRow: Int(size.width * s) * 4, space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        ctx.scaleBy(x: s, y: s)
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let tint = NSColor(srgbRed: 0x5F / 255.0, green: 0x5F / 255.0, blue: 0x6B / 255.0, alpha: 0.5)
        let drawSize = sym.size
        let rect = NSRect(
            x: (size.width - drawSize.width) * 0.5,
            y: (size.height - drawSize.height) * 0.5,
            width: drawSize.width,
            height: drawSize.height
        )
        sym.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(tint.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    // MARK: - Sublayers

    let imageLayer = CALayer()
    private let placeholderLayer = CALayer()
    private let selectedBarLayer = CALayer()
    private let badgeLayer = CALayer()
    private let borderLayer = CALayer()

    // MARK: - Tile State

    var itemID: String = ""
    var revisionKey: String = ""
    var tileGeneration: Int = 0
    /// 0 = empty, 80 = v1 micro strip, 360 = ASTC GPU surface, 560 = small SSD, 1600 = large.
    var loadedTier: Int = 0
    var requestedTier: Int = ThumbnailCache.smallTier
    var isInViewport: Bool = false
    var itemAspectRatio: CGFloat = 1.0
    var isSelectedCard: Bool = false
    var isHiddenCard: Bool = false
    var currentBadgeText: String? = nil
    var currentDisplayName: String = ""
    var isVideoItem: Bool = false
    var lastLaidOutSize: CGSize = .zero
    var activeSurfaceLease: MetalASTCDecoder.SurfaceLease?
    var loadTask: Task<Void, Never>?

    override init() {
        super.init()
        MainActor.assumeIsolated { setupSublayers() }
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupSublayers() {
        actions = Self.noActions
        masksToBounds = false

        imageLayer.actions = Self.noActions
        imageLayer.masksToBounds = true
        imageLayer.cornerRadius = StudioTheme.radiusCard
        imageLayer.backgroundColor = Self.bgSurfaceCG
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        imageLayer.contentsScale = 2.0
        addSublayer(imageLayer)

        placeholderLayer.actions = Self.noActions
        placeholderLayer.contentsGravity = .center
        placeholderLayer.contentsScale = 2.0
        imageLayer.addSublayer(placeholderLayer)

        selectedBarLayer.actions = Self.noActions
        selectedBarLayer.contentsGravity = .resize
        selectedBarLayer.contentsScale = 2.0
        selectedBarLayer.isHidden = true
        imageLayer.addSublayer(selectedBarLayer)

        badgeLayer.actions = Self.noActions
        badgeLayer.contentsGravity = .resize
        badgeLayer.contentsScale = 2.0
        badgeLayer.isHidden = true
        imageLayer.addSublayer(badgeLayer)

        borderLayer.actions = Self.noActions
        borderLayer.masksToBounds = false
        borderLayer.cornerRadius = StudioTheme.radiusCard
        borderLayer.borderColor = Self.hairlineCG
        borderLayer.borderWidth = 1.0
        addSublayer(borderLayer)
    }

    /// Computes normalized `contentsRect` for exact `.resizeAspectFill` cropping using the asset's
    /// true aspect ratio (`itemAspect`), guaranteeing zero crop shift when swapping ASTC -> 560px -> 1,600px.
    nonisolated static func aspectFillContentsRect(itemAspect: CGFloat, cardSize: CGSize) -> CGRect {
        guard cardSize.width > 0.5, cardSize.height > 0.5, itemAspect.isFinite, itemAspect > 0.01 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let tileAspect = cardSize.width / cardSize.height
        if itemAspect > tileAspect + 0.001 {
            let w = min(1, max(0.01, tileAspect / itemAspect))
            return CGRect(x: (1 - w) * 0.5, y: 0, width: w, height: 1)
        } else if tileAspect > itemAspect + 0.001 {
            let h = min(1, max(0.01, itemAspect / tileAspect))
            return CGRect(x: 0, y: (1 - h) * 0.5, width: 1, height: h)
        }
        return CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    /// Configures sublayer geometry for `cardFrame` (in `tilesContainerLayer` coordinates).
    func applyLayout(frame cardFrame: CGRect, scale: CGFloat) {
        let sizeChanged = abs(cardFrame.width - lastLaidOutSize.width) > 0.25
            || abs(cardFrame.height - lastLaidOutSize.height) > 0.25
        if frame != cardFrame {
            frame = cardFrame
        }
        guard sizeChanged else { return }
        lastLaidOutSize = cardFrame.size

        let b = CGRect(origin: .zero, size: cardFrame.size)
        imageLayer.frame = b
        imageLayer.contentsScale = scale
        imageLayer.contentsRect = Self.aspectFillContentsRect(itemAspect: itemAspectRatio, cardSize: cardFrame.size)

        placeholderLayer.frame = CGRect(
            x: (b.width - 28) * 0.5,
            y: (b.height - 24) * 0.5,
            width: 28,
            height: 24
        )
        updateBorderGeometry(cardBounds: b)
        updateBadgeGeometry(cardBounds: b, scale: scale)
        updateSelectedBar(cardBounds: b, scale: scale)
    }

    func updateChrome(
        isSelected: Bool,
        isHiddenCard: Bool,
        badgeText: String?,
        displayName: String,
        isVideo: Bool,
        scale: CGFloat
    ) {
        let selChanged = isSelected != isSelectedCard
        let badgeChanged = badgeText != currentBadgeText
        let nameChanged = displayName != currentDisplayName
        let vidChanged = isVideo != isVideoItem

        isSelectedCard = isSelected
        self.isHiddenCard = isHiddenCard
        currentBadgeText = badgeText
        currentDisplayName = displayName
        isVideoItem = isVideo

        let targetOpacity: Float = isHiddenCard ? 0 : 1
        if opacity != targetOpacity { opacity = targetOpacity }
        let targetZ: CGFloat = isSelected ? 2 : 0
        if zPosition != targetZ { zPosition = targetZ }

        if selChanged {
            borderLayer.borderColor = isSelected ? Self.focusRingCG : Self.hairlineCG
            borderLayer.borderWidth = isSelected ? 2.0 : 1.0
            updateBorderGeometry(cardBounds: CGRect(origin: .zero, size: bounds.size))
            updateSelectedBar(cardBounds: CGRect(origin: .zero, size: bounds.size), scale: scale)
        } else if nameChanged && isSelected {
            updateSelectedBar(cardBounds: CGRect(origin: .zero, size: bounds.size), scale: scale)
        }

        if badgeChanged {
            updateBadgeGeometry(cardBounds: CGRect(origin: .zero, size: bounds.size), scale: scale)
        }
        if vidChanged && loadedTier == 0 {
            placeholderLayer.contents = isVideo ? Self.filmIconCG : Self.photoIconCG
        }
    }

    /// Publishes a GPU-decoded `IOSurface` (ASTC tier = 360) without mutating any attached surface.
    func setDecodedSurface(_ lease: MetalASTCDecoder.SurfaceLease, tier: Int) {
        let previous = activeSurfaceLease
        activeSurfaceLease = lease
        loadedTier = tier
        imageLayer.contents = lease.surface
        imageLayer.contentsRect = Self.aspectFillContentsRect(itemAspect: itemAspectRatio, cardSize: bounds.size)
        placeholderLayer.isHidden = true
        previous?.releaseAfterTransaction()
    }

    /// Publishes a `CGImage` (micro v1 = 80, CPU ASTC fallback = 360, small = 560, large = 1,600).
    func setCGImage(_ cg: CGImage, tier: Int) {
        let previous = activeSurfaceLease
        activeSurfaceLease = nil
        loadedTier = tier
        imageLayer.contents = cg
        imageLayer.contentsRect = Self.aspectFillContentsRect(itemAspect: itemAspectRatio, cardSize: bounds.size)
        placeholderLayer.isHidden = true
        previous?.releaseAfterTransaction()
    }

    /// Clears the tile before recycling into the spare pool.
    func prepareForReuse() {
        loadTask?.cancel()
        loadTask = nil
        tileGeneration &+= 1
        itemID = ""
        revisionKey = ""
        loadedTier = 0
        requestedTier = ThumbnailCache.smallTier
        isInViewport = false
        isSelectedCard = false
        isHiddenCard = false
        currentBadgeText = nil
        currentDisplayName = ""
        lastLaidOutSize = .zero

        let previous = activeSurfaceLease
        activeSurfaceLease = nil
        imageLayer.contents = nil
        placeholderLayer.isHidden = false
        selectedBarLayer.isHidden = true
        selectedBarLayer.contents = nil
        badgeLayer.isHidden = true
        badgeLayer.contents = nil
        borderLayer.borderColor = Self.hairlineCG
        borderLayer.borderWidth = 1.0
        opacity = 1
        zPosition = 0
        removeAllAnimations()
        imageLayer.removeAllAnimations()
        previous?.releaseAfterTransaction()
    }

    /// Shows the placeholder symbol when no cached image is immediately available on Frame 1.
    func showPlaceholder(isVideo: Bool) {
        let previous = activeSurfaceLease
        activeSurfaceLease = nil
        loadedTier = 0
        imageLayer.contents = nil
        placeholderLayer.contents = isVideo ? Self.filmIconCG : Self.photoIconCG
        placeholderLayer.isHidden = false
        previous?.releaseAfterTransaction()
    }

    /// Creates a lightweight Core Animation snapshot layer sharing the tile's exact current GPU contents
    /// (retaining any active `IOSurface` lease via the returned closure so transitions never blank or race).
    func makeGhostSnapshot(frameInViewport: CGRect) -> (layer: CALayer, lease: MetalASTCDecoder.SurfaceLease?) {
        let ghost = CALayer()
        ghost.actions = Self.noActions
        ghost.frame = frameInViewport
        ghost.masksToBounds = false

        let img = CALayer()
        img.actions = Self.noActions
        img.frame = CGRect(origin: .zero, size: frameInViewport.size)
        img.masksToBounds = true
        img.cornerRadius = StudioTheme.radiusCard
        img.backgroundColor = Self.bgSurfaceCG
        img.contentsGravity = .resize
        img.contentsRect = imageLayer.contentsRect
        img.contentsScale = imageLayer.contentsScale
        img.magnificationFilter = .linear
        img.minificationFilter = .trilinear
        img.contents = imageLayer.contents
        ghost.addSublayer(img)

        let border = CALayer()
        border.actions = Self.noActions
        let inset: CGFloat = isSelectedCard ? -1.0 : -0.5
        border.frame = CGRect(origin: .zero, size: frameInViewport.size).insetBy(dx: inset, dy: inset)
        border.cornerRadius = StudioTheme.radiusCard + (isSelectedCard ? 1.0 : 0.5)
        border.borderColor = isSelectedCard ? Self.focusRingCG : Self.hairlineCG
        border.borderWidth = isSelectedCard ? 2.0 : 1.0
        ghost.addSublayer(border)

        activeSurfaceLease?.retainAttachment()
        return (ghost, activeSurfaceLease)
    }

    private func updateBorderGeometry(cardBounds b: CGRect) {
        // SwiftUI `.stroke` straddles the path edge (half inside, half outside).
        let halfStroke: CGFloat = isSelectedCard ? 1.0 : 0.5
        borderLayer.frame = b.insetBy(dx: -halfStroke, dy: -halfStroke)
        borderLayer.cornerRadius = StudioTheme.radiusCard + halfStroke
    }

    private func updateBadgeGeometry(cardBounds b: CGRect, scale: CGFloat) {
        guard let text = currentBadgeText, b.width > 24, b.height > 24,
              let entry = NativeGridBadgeCache.shared.badge(for: text, scale: scale) else {
            badgeLayer.isHidden = true
            badgeLayer.contents = nil
            return
        }
        badgeLayer.isHidden = false
        badgeLayer.contents = entry.image
        badgeLayer.contentsScale = scale
        badgeLayer.frame = CGRect(
            x: b.width - 8 - entry.size.width,
            y: 8,
            width: entry.size.width,
            height: entry.size.height
        )
    }

    private func updateSelectedBar(cardBounds b: CGRect, scale: CGFloat) {
        guard isSelectedCard, !currentDisplayName.isEmpty, b.width > 36, b.height > 44,
              let barCG = NativeGridNameBarCache.shared.barImage(name: currentDisplayName, cardWidth: b.width, scale: scale) else {
            selectedBarLayer.isHidden = true
            selectedBarLayer.contents = nil
            return
        }
        let h = min(b.height, NativeGridNameBarCache.barHeight)
        selectedBarLayer.isHidden = false
        selectedBarLayer.contents = barCG
        selectedBarLayer.contentsScale = scale
        selectedBarLayer.frame = CGRect(x: 0, y: b.height - h, width: b.width, height: h)
    }
}
