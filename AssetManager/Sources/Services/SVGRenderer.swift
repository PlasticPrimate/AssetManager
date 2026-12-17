import AppKit
import Foundation

/// First-class vector SVG support (v0.5.310+): reads the root `<svg>` size cheaply for the scanner and
/// rasterizes through macOS's native SVG renderer (`NSImage` → `_NSSVGImageRep`; ImageIO can't read SVG).
/// Every parse/render runs under a size cap and a timeout so a huge or hostile file can never hang a decode lane.
enum SVGRenderer {
    /// Files bigger than this skip native rendering (QuickLook fallback renders out of process).
    static let maxFileBytes: Int64 = 24 * 1024 * 1024
    /// Only the head of the file is read to find the root `<svg …>` tag.
    static let headerBytes = 64 * 1024
    /// Wall-clock budget for one parse or render before the caller gives up and moves on.
    static let timeoutSeconds: Double = 4
    /// Long-side pixel cap for a zoomed Lightbox re-render (keeps one bitmap ≤ ~256 MB worst case).
    static let zoomPixelCap = 8192

    struct Header: Equatable, Sendable {
        var viewBox: CGSize?
        var width: CGFloat?
        var height: CGFloat?
        var hasEntityDeclarations = false
    }

    static func isSVG(_ url: URL) -> Bool { url.pathExtension.lowercased() == "svg" }

    // MARK: - Header & intrinsic size

    static func readHeader(url: URL) -> Header? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: headerBytes), !data.isEmpty else { return nil }
        return parseHeader(String(decoding: data, as: UTF8.self))
    }

    /// Finds the root `<svg …>` start tag and reads `viewBox`, `width` and `height` (quote-aware).
    static func parseHeader(_ text: String) -> Header? {
        let hasEntities = text.range(of: "<!ENTITY", options: .caseInsensitive) != nil
        let chars = Array(text.utf8)
        let n = chars.count
        var i = 0
        var tagStart = -1
        while i + 4 < n {
            if chars[i] == UInt8(ascii: "<"),
               chars[i + 1] | 0x20 == UInt8(ascii: "s"),
               chars[i + 2] | 0x20 == UInt8(ascii: "v"),
               chars[i + 3] | 0x20 == UInt8(ascii: "g") {
                let next = chars[i + 4]
                if next == UInt8(ascii: " ") || next == UInt8(ascii: "\n") || next == UInt8(ascii: "\t")
                    || next == UInt8(ascii: "\r") || next == UInt8(ascii: ">") || next == UInt8(ascii: "/") {
                    tagStart = i + 4
                    break
                }
            }
            i += 1
        }
        guard tagStart >= 0 else { return nil }
        var j = tagStart
        var quote: UInt8 = 0
        while j < n {
            let c = chars[j]
            if quote != 0 {
                if c == quote { quote = 0 }
            } else if c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") {
                quote = c
            } else if c == UInt8(ascii: ">") {
                break
            }
            j += 1
        }
        guard j < n else { return nil }
        let attrs = parseAttributes(String(decoding: chars[tagStart..<j], as: UTF8.self))

        var header = Header(hasEntityDeclarations: hasEntities)
        if let vb = attrs["viewbox"] {
            let parts = vb.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" || $0 == "\t" || $0 == "\r" })
                .compactMap { Double($0) }
            if parts.count == 4, parts[2].isFinite, parts[3].isFinite, parts[2] > 0, parts[3] > 0 {
                header.viewBox = CGSize(width: parts[2], height: parts[3])
            }
        }
        header.width = attrs["width"].flatMap(parseLength)
        header.height = attrs["height"].flatMap(parseLength)
        return header
    }

    private static func parseAttributes(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        let chars = Array(s)
        var i = 0
        let n = chars.count
        while i < n {
            while i < n, chars[i].isWhitespace { i += 1 }
            let nameStart = i
            while i < n, !chars[i].isWhitespace, chars[i] != "=" { i += 1 }
            let name = String(chars[nameStart..<i]).lowercased()
            while i < n, chars[i].isWhitespace { i += 1 }
            guard i < n, chars[i] == "=" else { i += 1; continue }
            i += 1
            while i < n, chars[i].isWhitespace { i += 1 }
            guard i < n, chars[i] == "\"" || chars[i] == "'" else { continue }
            let q = chars[i]
            i += 1
            let valueStart = i
            while i < n, chars[i] != q { i += 1 }
            if !name.isEmpty { out[name] = String(chars[valueStart..<min(i, n)]) }
            i += 1
        }
        return out
    }

    /// Absolute CSS length in px (96 dpi). Percentages and font-relative units return nil.
    static func parseLength(_ raw: String) -> CGFloat? {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let units: [(String, Double)] = [("px", 1), ("pt", 96.0 / 72.0), ("pc", 16), ("mm", 96.0 / 25.4),
                                         ("cm", 96.0 / 2.54), ("in", 96)]
        var number = s
        var factor = 1.0
        if s.hasSuffix("%") || s.hasSuffix("em") || s.hasSuffix("ex") { return nil }
        for (suffix, f) in units where s.hasSuffix(suffix) {
            number = String(s.dropLast(suffix.count))
            factor = f
            break
        }
        guard let v = Double(number.trimmingCharacters(in: .whitespaces)), v.isFinite, v > 0 else { return nil }
        return CGFloat(v * factor)
    }

    /// Sides outside this range (or a shape thinner than 1:10,000) are treated as unreadable, so later
    /// scaling can never overflow to infinity (e.g. `viewBox="0 0 1e-306 1e-306"`).
    static let minSide: CGFloat = 1e-4
    static let maxSide: CGFloat = 1e7
    static let maxAspect: CGFloat = 1e4

    static func isSaneSize(_ size: CGSize) -> Bool {
        guard size.width.isFinite, size.height.isFinite,
              size.width >= minSide, size.height >= minSide,
              size.width <= maxSide, size.height <= maxSide else { return false }
        let aspect = size.width / size.height
        return aspect.isFinite && aspect <= maxAspect && aspect >= 1 / maxAspect
    }

    /// `Int(v)` traps on infinity/NaN/huge values: every SVG pixel/size conversion goes through this.
    static func safeInt(_ v: CGFloat, max upper: Int = 100_000_000) -> Int? {
        guard v.isFinite, v >= 0, v <= CGFloat(upper) else { return nil }
        return Int(v)
    }

    /// Intrinsic drawing size: `width`×`height` when both are absolute, else the `viewBox` size.
    static func intrinsicSize(_ header: Header) -> CGSize? {
        var size: CGSize?
        if let w = header.width, let h = header.height, w > 0, h > 0 {
            size = CGSize(width: w, height: h)
        } else if let vb = header.viewBox, isSaneSize(vb) {
            let aspect = vb.width / vb.height
            if let w = header.width {
                size = CGSize(width: w, height: w / aspect)
            } else if let h = header.height {
                size = CGSize(width: h * aspect, height: h)
            } else {
                size = vb
            }
        }
        guard let size, isSaneSize(size) else { return nil }
        return size
    }

    /// Whole-number size stored on the asset: the viewBox (shown in the Inspector) when its shape matches
    /// the drawing, otherwise the drawing's intrinsic size; tiny/fractional boxes are scaled up so rounding
    /// never distorts the card's aspect ratio.
    static func storedDimensions(_ header: Header) -> (width: Int, height: Int)? {
        guard let intrinsic = intrinsicSize(header) else { return nil }
        var size = intrinsic
        if let vb = header.viewBox, isSaneSize(vb),
           abs(vb.width / vb.height - intrinsic.width / intrinsic.height) < 0.01 {
            size = vb
        }
        guard isSaneSize(size) else { return nil }
        let aspect = size.width / size.height
        var w = size.width.rounded()
        var h = size.height.rounded()
        if w < 1 || h < 1 || abs(w / h - aspect) / aspect > 0.01 {
            // Rebuild from the aspect alone (never multiply a tiny side by a huge scale).
            w = aspect >= 1 ? 1000 : max(1, (1000 * aspect).rounded())
            h = aspect >= 1 ? max(1, (1000 / aspect).rounded()) : 1000
        }
        guard let iw = safeInt(w), let ih = safeInt(h), iw > 0, ih > 0 else { return nil }
        return (iw, ih)
    }

    static func dimensions(url: URL) -> (width: Int, height: Int)? {
        readHeader(url: url).flatMap(storedDimensions)
    }

    // MARK: - Native document & rasterization

    /// A parsed SVG drawing that can be rasterized repeatedly (draws are serialized by a lock).
    final class Document: @unchecked Sendable {
        let image: NSImage
        /// The native SVG representation, drawn directly so memory stays bounded by the output canvas.
        let rep: NSImageRep
        let size: CGSize
        private let lock = NSLock()

        init(image: NSImage, rep: NSImageRep, size: CGSize) {
            self.image = image
            self.rep = rep
            self.size = size
        }

        /// Draws the whole drawing scaled into `drawRect` of a fresh `pixelWidth`×`pixelHeight` transparent canvas.
        /// `drawRect` may be far larger than the canvas (zoomed region): the vector rep is drawn through a
        /// translate+scale transform, so only canvas pixels are allocated. (`NSImage.draw(in:)` instead cached a
        /// bitmap of the whole `drawRect`: +243 MB for a 9,600 px zoom target vs +2.6 MB this way.)
        func rasterize(pixelWidth: Int, pixelHeight: Int, drawRect: CGRect) -> CGImage? {
            let repSize = rep.size
            guard pixelWidth > 0, pixelHeight > 0,
                  pixelWidth <= SVGRenderer.zoomPixelCap, pixelHeight <= SVGRenderer.zoomPixelCap,
                  drawRect.minX.isFinite, drawRect.minY.isFinite,
                  drawRect.width.isFinite, drawRect.height.isFinite, drawRect.width > 0, drawRect.height > 0,
                  SVGRenderer.isSaneSize(repSize),
                  let ctx = CGContext(
                    data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            ctx.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
            ctx.interpolationQuality = .high
            ctx.setShouldAntialias(true)
            lock.lock()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            ctx.translateBy(x: drawRect.minX, y: drawRect.minY)
            ctx.scaleBy(x: drawRect.width / repSize.width, y: drawRect.height / repSize.height)
            _ = rep.draw(in: NSRect(origin: .zero, size: repSize))
            NSGraphicsContext.restoreGraphicsState()
            lock.unlock()
            return ctx.makeImage()
        }
    }

    /// Parses the file natively. Returns nil for oversized files, entity declarations (billion-laughs guard),
    /// or anything macOS can't render.
    static func loadDocument(url: URL) -> Document? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0, size <= maxFileBytes else { return nil }
        let header = readHeader(url: url)
        guard header?.hasEntityDeclarations != true,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let image = NSImage(data: data),
              let rep = image.representations.first(where: { String(describing: type(of: $0)).contains("SVG") }),
              isSaneSize(rep.size) else {
            return nil
        }
        var drawing = image.size
        if !isSaneSize(drawing), let fallback = header.flatMap(intrinsicSize) {
            drawing = fallback
        }
        guard isSaneSize(drawing) else { return nil }
        return Document(image: image, rep: rep, size: drawing)
    }

    /// Pixel size of a whole-drawing render whose long side is exactly `maxPixelSize` (vectors scale up crisply).
    static func fittedPixelSize(for drawing: CGSize, maxPixelSize: CGFloat) -> (width: Int, height: Int)? {
        guard isSaneSize(drawing), maxPixelSize.isFinite, maxPixelSize > 0 else { return nil }
        let longSide = max(1, min(maxPixelSize, CGFloat(zoomPixelCap))).rounded()
        let aspect = drawing.width / drawing.height
        let w = aspect >= 1 ? longSide : max(1, (longSide * aspect).rounded())
        let h = aspect >= 1 ? max(1, (longSide / aspect).rounded()) : longSide
        guard let iw = safeInt(w, max: zoomPixelCap), let ih = safeInt(h, max: zoomPixelCap) else { return nil }
        return (iw, ih)
    }

    /// Synchronous whole-drawing raster (call off the main thread; prefer `renderThumbnail` which adds a timeout).
    static func rasterizeWhole(_ doc: Document, maxPixelSize: CGFloat) -> NSImage? {
        guard let px = fittedPixelSize(for: doc.size, maxPixelSize: maxPixelSize),
              let cg = doc.rasterize(
            pixelWidth: px.width, pixelHeight: px.height,
            drawRect: CGRect(x: 0, y: 0, width: px.width, height: px.height)
        ) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Crisp transparent thumbnail at the requested tier; nil (→ QuickLook fallback) on failure or timeout.
    static func renderThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        guard maxPixelSize.isFinite, maxPixelSize > 0 else { return nil }
        let result = await runWithTimeout(timeoutSeconds) { () -> SendableImage? in
            guard let doc = loadDocument(url: url),
                  let image = rasterizeWhole(doc, maxPixelSize: maxPixelSize) else { return nil }
            return SendableImage(nsImage: image)
        }
        return result?.nsImage
    }

    /// Loads a reusable document for Lightbox zoom re-renders (timeout-guarded).
    static func loadDocumentAsync(url: URL) async -> Document? {
        await runWithTimeout(timeoutSeconds) { loadDocument(url: url) }
    }

    // MARK: - Zoomed region re-render

    struct RegionPlan: Equatable, Sendable {
        let pixelWidth: Int
        let pixelHeight: Int
        /// Where the whole drawing lands in the region bitmap's pixel space.
        let drawRect: CGRect
    }

    /// Plans a sharp re-render of `visible` (document-view points) of a drawing aspect-fitted into
    /// `contentSize`, at `pointScale` pixels per point, capped at `zoomPixelCap` on the long side.
    static func regionPlan(contentSize: CGSize, drawing: CGSize, visible: CGRect, pointScale: CGFloat) -> RegionPlan? {
        guard isSaneSize(contentSize), isSaneSize(drawing),
              visible.minX.isFinite, visible.minY.isFinite, visible.width.isFinite, visible.height.isFinite,
              visible.width >= 1, visible.height >= 1, pointScale.isFinite, pointScale > 0 else { return nil }
        let fit = min(contentSize.width / drawing.width, contentSize.height / drawing.height)
        let fitted = CGRect(
            x: (contentSize.width - drawing.width * fit) / 2,
            y: (contentSize.height - drawing.height * fit) / 2,
            width: drawing.width * fit, height: drawing.height * fit
        )
        var scale = pointScale
        let longPoints = max(visible.width, visible.height)
        if longPoints * scale > CGFloat(zoomPixelCap) { scale = CGFloat(zoomPixelCap) / longPoints }
        guard let rawW = safeInt(min(CGFloat(zoomPixelCap), (visible.width * scale).rounded(.down))),
              let rawH = safeInt(min(CGFloat(zoomPixelCap), (visible.height * scale).rounded(.down))) else { return nil }
        let pw = max(1, rawW)
        let ph = max(1, rawH)
        let sx = CGFloat(pw) / visible.width
        let sy = CGFloat(ph) / visible.height
        let draw = CGRect(
            x: (fitted.minX - visible.minX) * sx, y: (fitted.minY - visible.minY) * sy,
            width: fitted.width * sx, height: fitted.height * sy
        )
        guard draw.minX.isFinite, draw.minY.isFinite, draw.width.isFinite, draw.height.isFinite else { return nil }
        return RegionPlan(pixelWidth: pw, pixelHeight: ph, drawRect: draw)
    }

    // MARK: - Timeout

    private final class OnceBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let continuation: CheckedContinuation<T?, Never>
        init(_ c: CheckedContinuation<T?, Never>) { continuation = c }
        func resume(_ value: T?) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { continuation.resume(returning: value) }
        }
    }

    /// Runs blocking `work` on a utility thread and returns nil if it hasn't finished within `seconds`
    /// (the caller's lane is freed; the stray parse finishes in the background and is discarded).
    static func runWithTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () -> T?) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let box = OnceBox<T>(cont)
            DispatchQueue.global(qos: .utility).async { box.resume(work()) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { box.resume(nil) }
        }
    }
}
