import AppKit
import PDFKit

/// Single shared PDF page rasterizer used across grid thumbnails, HeroZoom covers, sidebar previews,
/// and the reader's transition curtain so every surface shares one color space (standard Display P3
/// with sRGB fallback), identical cropBox orientation math, and edge-to-edge white-paper rendering.
enum PDFPageRenderer {
    /// Standard Display P3 color space (with sRGB fallback). Portable across displays while matching
    /// PDFKit's wide-gamut live rendering without baking a monitor-specific ICC profile into cached files.
    nonisolated static let colorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3)
        ?? CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    nonisolated static func rotatedPageSize(for page: PDFPage?) -> CGSize {
        guard let page else { return .zero }
        let box = page.bounds(for: .cropBox)
        return (abs(page.rotation) % 180) != 0
            ? CGSize(width: abs(box.height), height: abs(box.width))
            : CGSize(width: abs(box.width), height: abs(box.height))
    }

    /// Renders `page` edge-to-edge onto opaque white paper at an explicit pixel size (clamped to `maxDimension`).
    /// This is the sole `PDFPage.draw(with: .cropBox, to:)` call site in the app.
    nonisolated static func renderCGImage(
        page: PDFPage,
        pixelWidth: Int,
        pixelHeight: Int,
        maxDimension: Int = 2400,
        colorSpace: CGColorSpace = PDFPageRenderer.colorSpace
    ) -> CGImage? {
        let size = rotatedPageSize(for: page)
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              size.width < 1_000_000, size.height < 1_000_000,
              pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }

        let clampedMax = max(1, maxDimension)
        let largest = max(pixelWidth, pixelHeight)
        let scaleDown: CGFloat = largest > clampedMax ? (CGFloat(clampedMax) / CGFloat(largest)) : 1.0
        let pw = max(1, Int((CGFloat(pixelWidth) * scaleDown).rounded()))
        let ph = max(1, Int((CGFloat(pixelHeight) * scaleDown).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setFillColor(
            CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])
                ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        )
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))

        ctx.saveGState()
        // `PDFPage.draw(with: .cropBox, to:)` already applies `page.transform(for: .cropBox)`
        // (mapping cropBox origin to (0, 0) and rotating into (0..size.width, 0..size.height)),
        // so we scale edge-to-edge into 0..pw × 0..ph with zero sub-pixel offset.
        ctx.scaleBy(x: CGFloat(pw) / size.width, y: CGFloat(ph) / size.height)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
        return ctx.makeImage()
    }

    /// Renders `page` onto opaque white paper with its longest side sized to `maxPixelSize`.
    nonisolated static func renderImage(
        page: PDFPage,
        maxPixelSize: CGFloat,
        maxDimension: Int = 2400
    ) -> NSImage? {
        let size = rotatedPageSize(for: page)
        guard maxPixelSize.isFinite, maxPixelSize > 0,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              size.width < 1_000_000, size.height < 1_000_000 else {
            return nil
        }
        let scale = maxPixelSize / max(size.width, size.height)
        let dstW = max(1, Int((size.width * scale).rounded()))
        let dstH = max(1, Int((size.height * scale).rounded()))
        guard let cg = renderCGImage(
            page: page,
            pixelWidth: dstW,
            pixelHeight: dstH,
            maxDimension: maxDimension
        ) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
