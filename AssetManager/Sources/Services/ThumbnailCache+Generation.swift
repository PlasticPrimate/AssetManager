import AppKit
import AVFoundation
import Foundation
import ImageIO
import PDFKit
import QuickLookThumbnailing

extension ThumbnailCache {
    // MARK: - Generation

    /// Per-format dispatch: picks the decoder for each media type (new formats plug in here).
    nonisolated static func generate(for item: AssetItem, maxPixelSize: CGFloat) async -> NSImage? {
        if item.isSVG {
            // Native vector render (crisp at any tier, transparency kept); QuickLook if macOS can't draw it.
            if let svg = await SVGRenderer.renderThumbnail(url: item.url, maxPixelSize: maxPixelSize) { return svg }
            if Task.isCancelled { return nil }
            return await generateQuickLookThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        }
        switch item.mediaType {
        case .image:
            return generateImageThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        case .video:
            return await generateVideoThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        case .design, .other:
            if item.isPDFCompatible {
                if Task.isCancelled { return nil }
                if let pdfThumb = generatePDFThumbnail(url: item.url, maxPixelSize: maxPixelSize) {
                    return pdfThumb
                }
            }
            return await generateQuickLookThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        }
    }

    nonisolated static func generatePDFThumbnail(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard maxPixelSize > 0,
              let doc = PDFDocument(url: url),
              !doc.isLocked,
              doc.pageCount > 0,
              let page = doc.page(at: 0) else {
            return nil
        }
        let box = page.bounds(for: .cropBox)
        let rot = abs(page.rotation) % 180
        let effW = abs(rot == 90 ? box.height : box.width)
        let effH = abs(rot == 90 ? box.width : box.height)
        guard maxPixelSize.isFinite,
              effW.isFinite, effH.isFinite,
              effW > 0, effH > 0,
              effW < 1_000_000, effH < 1_000_000 else { return nil }

        let scale = maxPixelSize / max(effW, effH)
        let dstW = max(1, Int((effW * scale).rounded()))
        let dstH = max(1, Int((effH * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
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
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: dstW, height: dstH))

        ctx.saveGState()
        // `PDFPage.draw(with: .cropBox, to:)` already applies `page.transform(for: .cropBox)`
        // (mapping cropBox origin to (0, 0) and rotating into (0..effW, 0..effH)), so we only scale to fit.
        ctx.scaleBy(x: CGFloat(dstW) / effW, y: CGFloat(dstH) / effH)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: dstW, height: dstH))
    }

    nonisolated static func generateImageThumbnail(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSUserCancelledError { return true }
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return true }
        return false
    }

    private nonisolated static func generateVideoThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        if Task.isCancelled { return nil }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTime(seconds: 1.0, preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: time)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        } catch {
            if Task.isCancelled || isCancellationError(error) { return nil }
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            } catch {
                if Task.isCancelled || isCancellationError(error) { return nil }
                return await Self.generateQuickLookThumbnail(url: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    private struct SendableQLRequest: @unchecked Sendable {
        let value: QLThumbnailGenerator.Request
    }

    private nonisolated static func generateQuickLookThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        if Task.isCancelled { return nil }
        // `maxPixelSize` is already in pixels, so use `scale: 1.0` (2.0 rendered 4x pixel area & 4x RAM/SSD).
        let reqBox = SendableQLRequest(value: QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 1.0,
            representationTypes: .thumbnail
        ))
        let result: SendableImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                QLThumbnailGenerator.shared.generateBestRepresentation(for: reqBox.value) { rep, _ in
                    if let img = rep?.nsImage {
                        continuation.resume(returning: SendableImage(nsImage: img))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(reqBox.value)
        }
        return result?.nsImage
    }

    nonisolated static func decodedImage(at url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Downsamples an already-decoded image in memory without upscaling (preserves Display P3 / alpha).
    nonisolated static func downsample(_ image: NSImage, maxPixelSize: Int) -> NSImage? {
        guard maxPixelSize > 0,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let maxDim = max(cg.width, cg.height)
        guard maxDim > 0 else { return nil }
        if maxDim <= maxPixelSize { return image }
        let scale = Double(maxPixelSize) / Double(maxDim)
        let newW = max(1, Int((Double(cg.width) * scale).rounded()))
        let newH = max(1, Int((Double(cg.height) * scale).rounded()))
        let cs: CGColorSpace = {
            if let src = cg.colorSpace, src.model == .rgb { return src }
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        }()
        let isOpaqueSource: Bool = {
            switch cg.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return true
            default: return false
            }
        }()
        let alphaInfo: CGImageAlphaInfo = isOpaqueSource ? .noneSkipLast : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: alphaInfo.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: newW, height: newH))
    }

    /// True decoded RGBA RAM footprint based on backing pixel dimensions (never DPI-scaled points).
    nonisolated static func cost(of image: NSImage) -> Int {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cg.width * cg.height * 4)
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }
}
