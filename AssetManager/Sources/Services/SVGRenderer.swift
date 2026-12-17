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

    /// Intrinsic drawing size: `width`×`height` when both are absolute, else the `viewBox` size.
    static func intrinsicSize(_ header: Header) -> CGSize? {
        if let w = header.width, let h = header.height, w > 0, h > 0 { return CGSize(width: w, height: h) }
        if let vb = header.viewBox {
            if let w = header.width { return CGSize(width: w, height: w * vb.height / vb.width) }
            if let h = header.height { return CGSize(width: h * vb.width / vb.height, height: h) }
            return vb
        }
        return nil
    }

    /// Whole-number size stored on the asset: the viewBox (shown in the Inspector) when its shape matches
    /// the drawing, otherwise the drawing's intrinsic size; tiny/fractional boxes are scaled up so rounding
    /// never distorts the card's aspect ratio.
    static func storedDimensions(_ header: Header) -> (width: Int, height: Int)? {
        guard let intrinsic = intrinsicSize(header) else { return nil }
        var size = intrinsic
        if let vb = header.viewBox, abs(vb.width / vb.height - intrinsic.width / intrinsic.height) < 0.01 {
            size = vb
        }
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              size.width < 10_000_000, size.height < 10_000_000 else { return nil }
        var w = Int(size.width.rounded())
        var h = Int(size.height.rounded())
        let aspect = size.width / size.height
        if w < 1 || h < 1 || abs(CGFloat(w) / CGFloat(max(h, 1)) - aspect) / aspect > 0.01 {
            let scale = 1000 / max(size.width, size.height)
            w = max(1, Int((size.width * scale).rounded()))
            h = max(1, Int((size.height * scale).rounded()))
        }
        return (w, h)
    }

    static func dimensions(url: URL) -> (width: Int, height: Int)? {
        readHeader(url: url).flatMap(storedDimensions)
    }

    // MARK: - Native document & rasterization

    /// A parsed SVG drawing that can be rasterized repeatedly (draws are serialized by a lock).
    final class Document: @unchecked Sendable {
        let image: NSImage
        let size: CGSize
        private let lock = NSLock()

        init(image: NSImage, size: CGSize) {
            self.image = image
            self.size = size
        }

        /// Draws the whole drawing scaled into `drawRect` of a fresh `pixelWidth`×`pixelHeight` transparent canvas.
        func rasterize(pixelWidth: Int, pixelHeight: Int, drawRect: CGRect) -> CGImage? {
            guard pixelWidth > 0, pixelHeight > 0,
                  pixelWidth <= SVGRenderer.zoomPixelCap, pixelHeight <= SVGRenderer.zoomPixelCap,
                  drawRect.width.isFinite, drawRect.height.isFinite,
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
            image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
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
              image.representations.contains(where: { String(describing: type(of: $0)).contains("SVG") }) else {
            return nil
        }
        var drawing = image.size
        if !(drawing.width.isFinite && drawing.height.isFinite && drawing.width > 0 && drawing.height > 0),
           let fallback = header.flatMap(intrinsicSize) {
            drawing = fallback
        }
        guard drawing.width > 0, drawing.height > 0, drawing.width.isFinite, drawing.height.isFinite else { return nil }
        return Document(image: image, size: drawing)
    }

    /// Pixel size of a whole-drawing render whose long side is exactly `maxPixelSize` (vectors scale up crisply).
    static func fittedPixelSize(for drawing: CGSize, maxPixelSize: CGFloat) -> (width: Int, height: Int) {
        let longSide = max(1, min(maxPixelSize, CGFloat(zoomPixelCap)))
        let scale = longSide / max(drawing.width, drawing.height)
        return (max(1, Int((drawing.width * scale).rounded())), max(1, Int((drawing.height * scale).rounded())))
    }

    /// Synchronous whole-drawing raster (call off the main thread; prefer `renderThumbnail` which adds a timeout).
    static func rasterizeWhole(_ doc: Document, maxPixelSize: CGFloat) -> NSImage? {
        let px = fittedPixelSize(for: doc.size, maxPixelSize: maxPixelSize)
        guard let cg = doc.rasterize(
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
        guard contentSize.width > 0, contentSize.height > 0, drawing.width > 0, drawing.height > 0,
              visible.width > 0, visible.height > 0, pointScale.isFinite, pointScale > 0 else { return nil }
        let fit = min(contentSize.width / drawing.width, contentSize.height / drawing.height)
        let fitted = CGRect(
            x: (contentSize.width - drawing.width * fit) / 2,
            y: (contentSize.height - drawing.height * fit) / 2,
            width: drawing.width * fit, height: drawing.height * fit
        )
        var scale = pointScale
        let longPoints = max(visible.width, visible.height)
        if longPoints * scale > CGFloat(zoomPixelCap) { scale = CGFloat(zoomPixelCap) / longPoints }
        let pw = min(zoomPixelCap, max(1, Int((visible.width * scale).rounded(.down))))
        let ph = min(zoomPixelCap, max(1, Int((visible.height * scale).rounded(.down))))
        let sx = CGFloat(pw) / visible.width
        let sy = CGFloat(ph) / visible.height
        let draw = CGRect(
            x: (fitted.minX - visible.minX) * sx, y: (fitted.minY - visible.minY) * sy,
            width: fitted.width * sx, height: fitted.height * sy
        )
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
