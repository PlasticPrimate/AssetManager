import AppKit
import PDFKit

/// Standalone 1-pixel Display P3 edge strips for a rendered PDF page (left, right, bottom, top).
/// Each strip owns its own tiny backing buffer (~2–6 KB) so caching strips never retains a full-page
/// bitmap in RAM. Drawn into PDFKit's hidden 2px tile padding in a single blit (no extra `page.draw`).
struct PDFPageEdgeStrips: Sendable {
    let rotation: Int
    let left: CGImage    // 1 × H (top-to-bottom)
    let right: CGImage   // 1 × H (top-to-bottom)
    let top: CGImage     // W × 1 (left-to-right)
    let bottom: CGImage  // W × 1 (left-to-right)
}

/// Single shared PDF page rasterizer used across grid thumbnails, HeroZoom covers, sidebar previews,
/// the background page cache, and the reader's transition curtain so every surface shares one color
/// space (standard Display P3 with sRGB fallback), identical cropBox orientation math, and edge-to-edge
/// white-paper rendering.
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

    /// Renders `page` edge-to-edge onto opaque white paper and optionally extracts standalone 1px
    /// edge strips straight from the rasterized pixel buffer in the same single pass.
    nonisolated static func renderCGImageWithEdgeStrips(
        page: PDFPage,
        pixelWidth: Int,
        pixelHeight: Int,
        maxDimension: Int = 2400,
        colorSpace: CGColorSpace = PDFPageRenderer.colorSpace
    ) -> (image: CGImage, strips: PDFPageEdgeStrips?)? {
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
            bytesPerRow: pw * 4,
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

        let rotation = ((page.rotation % 360) + 360) % 360
        let strips = extractEdgeStrips(from: ctx, width: pw, height: ph, rotation: rotation, colorSpace: colorSpace)
        guard let image = ctx.makeImage() else { return nil }
        return (image, strips)
    }

    /// Extracts four tiny standalone 1px `CGImage` strips straight from `ctx`'s memory buffer
    /// (row 0 = top, row `height - 1` = bottom, col 0 = left, col `width - 1` = right).
    nonisolated private static func extractEdgeStrips(
        from ctx: CGContext,
        width: Int,
        height: Int,
        rotation: Int,
        colorSpace: CGColorSpace
    ) -> PDFPageEdgeStrips? {
        guard width >= 1, height >= 1, let raw = ctx.data else { return nil }
        let src = raw.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow
        let info = CGImageAlphaInfo.noneSkipLast.rawValue

        func makeStripImage(bytes: Data, w: Int, h: Int) -> CGImage? {
            guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
            return CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }

        let topData = Data(bytes: src, count: width * 4)
        let bottomData = Data(bytes: src.advanced(by: (height - 1) * bpr), count: width * 4)

        var leftData = Data(count: height * 4)
        var rightData = Data(count: height * 4)
        let rightOffset = (width - 1) * 4
        leftData.withUnsafeMutableBytes { lBuf in
            rightData.withUnsafeMutableBytes { rBuf in
                guard let lPtr = lBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let rPtr = rBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<height {
                    let row = src.advanced(by: y * bpr)
                    let dstOff = y * 4
                    lPtr[dstOff]     = row[0]
                    lPtr[dstOff + 1] = row[1]
                    lPtr[dstOff + 2] = row[2]
                    lPtr[dstOff + 3] = row[3]

                    rPtr[dstOff]     = row[rightOffset]
                    rPtr[dstOff + 1] = row[rightOffset + 1]
                    rPtr[dstOff + 2] = row[rightOffset + 2]
                    rPtr[dstOff + 3] = row[rightOffset + 3]
                }
            }
        }

        guard let left = makeStripImage(bytes: leftData, w: 1, h: height),
              let right = makeStripImage(bytes: rightData, w: 1, h: height),
              let top = makeStripImage(bytes: topData, w: width, h: 1),
              let bottom = makeStripImage(bytes: bottomData, w: width, h: 1) else {
            return nil
        }
        return PDFPageEdgeStrips(rotation: rotation, left: left, right: right, top: top, bottom: bottom)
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
        renderCGImageWithEdgeStrips(
            page: page,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            maxDimension: maxDimension,
            colorSpace: colorSpace
        )?.image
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
