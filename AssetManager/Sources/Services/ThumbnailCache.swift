import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct SendableImage: @unchecked Sendable {
    let nsImage: NSImage
}

/// Thread-safe `NSCache` wrapper for Swift 6 strict concurrency (NSCache is thread-safe per Foundation docs).
private final class SendableImageCache: @unchecked Sendable {
    private let cache = NSCache<NSString, NSImage>()

    init(countLimit: Int, totalCostLimit: Int) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    func object(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func setObject(_ image: NSImage, forKey key: String, cost: Int? = nil) {
        if let cost {
            cache.setObject(image, forKey: key as NSString, cost: cost)
        } else {
            cache.setObject(image, forKey: key as NSString)
        }
    }
}

/// Memory + disk cache of picture previews, so browsing NAS shares feels instant.
///
/// Memory and the Mac's saved copies are checked straight away, outside any queue. Only slow work
/// (reading the original file) goes through `PreviewLoader`, a few at a time, so one slow NAS file
/// never holds up pictures that are already saved on the Mac.
actor ThumbnailCache {
    static let shared = ThumbnailCache()

    private nonisolated let memoryCache = SendableImageCache(countLimit: 600, totalCostLimit: 400 * 1024 * 1024)

    /// Grid preview sizes (longest side, pixels). A card uses the smallest one that covers it on screen.
    nonisolated static let gridTiers = [560, 1024, 1600, 2400]

    /// Smallest grid tier that fills a card of `size` points at `scale` (Retina = 2) without stretching.
    nonisolated static func gridTier(forCard size: CGSize, aspectRatio: CGFloat, scale: CGFloat) -> Int {
        let r = max(0.05, aspectRatio)
        let w = size.width * scale, h = size.height * scale
        // The cap applies to the image's longest side; work out what that side must be for the card to be covered.
        let needed = r >= 1 ? max(w, h * r) : max(h, w / r)
        return gridTiers.first { CGFloat($0) >= needed } ?? gridTiers.last!
    }

    /// Instant RAM lookup: the sharpest grid preview already decoded, up to `tier`.
    nonisolated func cachedGridThumbnail(for item: AssetItem, upTo tier: Int) -> NSImage? {
        for size in Self.gridTiers.reversed() where size <= tier {
            if let mem = memoryCache.object(forKey: cacheKey(for: item, size: size)) { return mem }
        }
        return nil
    }
    private nonisolated let fullImageCache = SendableImageCache(countLimit: 14, totalCostLimit: 180 * 1024 * 1024)
    private nonisolated let diskCacheDir: URL
    private let paletteCache = NSCache<NSString, NSArray>()

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        diskCacheDir = caches.appendingPathComponent("com.atelier.AssetManager/Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskCacheDir, withIntermediateDirectories: true)
    }

    /// Synchronous 0ms RAM lookup for an already-decoded full-res image (safe from MainActor, NSCache is thread-safe).
    nonisolated func syncFullImage(for item: AssetItem) -> NSImage? {
        let key = cacheKey(for: item, size: 3200)
        return fullImageCache.object(forKey: key)
    }

    /// Synchronous 0ms RAM lookup for the best already-cached preview thumbnail (grid sizes, largest first, then the 180px filmstrip).
    nonisolated func syncPreviewImage(for item: AssetItem) -> NSImage? {
        if let full = syncFullImage(for: item) {
            return full
        }
        for size in Self.gridTiers.reversed() + [180] {
            let key = cacheKey(for: item, size: size)
            if let mem = memoryCache.object(forKey: key) {
                return mem
            }
        }
        return nil
    }

    /// Returns the best already-cached preview image (memory first, then local disk cache) for instant Lightbox blur-up.
    nonisolated func cachedPreview(for item: AssetItem) async -> SendableImage? {
        if let mem = syncPreviewImage(for: item) {
            return SendableImage(nsImage: mem)
        }
        for size in Self.gridTiers.reversed() + [180] {
            let key = cacheKey(for: item, size: size)
            let diskURL = diskCacheDir.appendingPathComponent("\(key).jpg")
            if let diskImage = Self.decodedImage(at: diskURL) {
                memoryCache.setObject(diskImage, forKey: key, cost: Self.cost(of: diskImage))
                return SendableImage(nsImage: diskImage)
            }
        }
        return nil
    }

    /// Decodes a crisp full-screen image off the main thread and keeps it in memory.
    nonisolated func fullImage(
        for item: AssetItem,
        maxPixelSize: Int = 3200,
        lane: PreviewLoader.Lane = .viewer
    ) async -> SendableImage? {
        let key = cacheKey(for: item, size: maxPixelSize)
        if let mem = fullImageCache.object(forKey: key) {
            return SendableImage(nsImage: mem)
        }
        return await PreviewLoader.shared.load(key: "full|" + key, lane: lane) { [self] in
            if let mem = fullImageCache.object(forKey: key) { return SendableImage(nsImage: mem) }
            // Decode with EXIF orientation applied so drawing on the main thread never stutters.
            if let decoded = Self.generateImageThumbnail(url: item.url, maxPixelSize: CGFloat(maxPixelSize)) {
                fullImageCache.setObject(decoded, forKey: key, cost: Self.cost(of: decoded))
                return SendableImage(nsImage: decoded)
            }
            if let fallback = NSImage(contentsOf: item.url) {
                fullImageCache.setObject(fallback, forKey: key)
                return SendableImage(nsImage: fallback)
            }
            return nil
        }
    }

    nonisolated func fullImage(for url: URL) async -> SendableImage? {
        guard let img = NSImage(contentsOf: url) else { return nil }
        return SendableImage(nsImage: img)
    }

    /// A preview of `item` whose longest side is `maxPixelSize`: from memory, then the Mac's saved
    /// copy, then (in `lane`, a few at a time) made from the original file and saved for next time.
    nonisolated func thumbnail(
        for item: AssetItem,
        maxPixelSize: CGFloat = 560,
        lane: PreviewLoader.Lane = .grid,
        generate: Bool = true
    ) async -> SendableImage? {
        let key = cacheKey(for: item, size: Int(maxPixelSize))
        if let mem = memoryCache.object(forKey: key) {
            return SendableImage(nsImage: mem)
        }

        let diskURL = diskCacheDir.appendingPathComponent("\(key).jpg")
        if let diskImage = Self.decodedImage(at: diskURL) {
            memoryCache.setObject(diskImage, forKey: key, cost: Self.cost(of: diskImage))
            return SendableImage(nsImage: diskImage)
        }
        // `generate: false` only uses copies already saved on the Mac (no slow read of the original).
        if Task.isCancelled || !generate { return nil }

        return await PreviewLoader.shared.load(key: key, lane: lane) { [self] in
            // Another load may have finished while this one waited.
            if let mem = memoryCache.object(forKey: key) { return SendableImage(nsImage: mem) }
            guard let generated = await Self.generate(for: item, maxPixelSize: maxPixelSize) else { return nil }
            memoryCache.setObject(generated, forKey: key, cost: Self.cost(of: generated))
            Self.saveToDisk(image: generated, at: diskURL)
            return SendableImage(nsImage: generated)
        }
    }

    /// True if a copy of this size is already saved on the Mac.
    nonisolated func hasSavedCopy(for item: AssetItem, size: Int) -> Bool {
        let key = cacheKey(for: item, size: size)
        return FileManager.default.fileExists(atPath: diskCacheDir.appendingPathComponent("\(key).jpg").path)
    }

    /// Makes and saves a copy ahead of time (when pictures are added), in the background lane so it
    /// never slows what's on screen. Not kept in memory: thousands at once would push out what you're viewing.
    nonisolated func prepareSavedCopy(for item: AssetItem, size: Int, lane: PreviewLoader.Lane = .background) async {
        let key = cacheKey(for: item, size: size)
        let diskURL = diskCacheDir.appendingPathComponent("\(key).jpg")
        guard !FileManager.default.fileExists(atPath: diskURL.path) else { return }
        _ = await PreviewLoader.shared.load(key: "prep|" + key, lane: lane) {
            guard !FileManager.default.fileExists(atPath: diskURL.path),
                  let generated = await Self.generate(for: item, maxPixelSize: CGFloat(size)) else { return nil }
            Self.saveToDisk(image: generated, at: diskURL)
            return nil
        }
    }

    /// Makes a copy from the original file (the slow part, especially on the NAS).
    private nonisolated static func generate(for item: AssetItem, maxPixelSize: CGFloat) async -> NSImage? {
        switch item.mediaType {
        case .image:
            return generateImageThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        case .video:
            return await generateVideoThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        case .design, .other:
            return await generateQuickLookThumbnail(url: item.url, maxPixelSize: maxPixelSize)
        }
    }

    func dominantPalette(for item: AssetItem) async -> [Color] {
        let key = "pal_\(item.url.path)_\(item.dateModified.timeIntervalSince1970)" as NSString
        if let cached = paletteCache.object(forKey: key) as? [NSColor] {
            return cached.map { Color(nsColor: $0) }
        }
        guard let thumb = await thumbnail(for: item, maxPixelSize: 160)?.nsImage,
              let cgImage = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }

        let colors = extractPalette(from: cgImage, count: 5)
        paletteCache.setObject(colors as NSArray, forKey: key)
        return colors.map { Color(nsColor: $0) }
    }

    private nonisolated func cacheKey(for item: AssetItem, size: Int) -> String {
        // "q90": previews are saved at 90% quality; older 78% ones are regenerated once.
        let raw = "\(item.url.path)|\(item.fileSize)|\(Int(item.dateModified.timeIntervalSince1970))|\(size)|q90"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func generateImageThumbnail(url: URL, maxPixelSize: CGFloat) -> NSImage? {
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

    private nonisolated static func generateVideoThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTime(seconds: 1.0, preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: time)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        } catch {
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            } catch {
                return await Self.generateQuickLookThumbnail(url: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    private nonisolated static func generateQuickLookThumbnail(url: URL, maxPixelSize: CGFloat) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        let result: SendableImage? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
                if let img = rep?.nsImage {
                    continuation.resume(returning: SendableImage(nsImage: img))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        return result?.nsImage
    }

    /// Reads a saved preview and unpacks it right away, off the main thread. (`NSImage(contentsOf:)` would
    /// postpone the unpacking until the picture is first drawn, on the main thread, which stutters scrolling.)
    private nonisolated static func decodedImage(at url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private nonisolated static func cost(of image: NSImage) -> Int {
        max(1, Int(image.size.width * image.size.height * 4))
    }

    /// Encodes the copy straight to JPEG with ImageIO (Apple's standard image writer), instead of first
    /// making a full-size uncompressed TIFF in memory just to convert it.
    private nonisolated static func saveToDisk(image: NSImage, at url: URL) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        try? (data as Data).write(to: url, options: .atomic)
    }

    private func extractPalette(from cgImage: CGImage, count: Int) -> [NSColor] {
        let sampleW = 24
        let sampleH = 24
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var buckets: [UInt32: (r: Int, g: Int, b: Int, n: Int)] = [:]
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])
            let qr = UInt32(r / 32)
            let qg = UInt32(g / 32)
            let qb = UInt32(b / 32)
            let key = (qr << 10) | (qg << 5) | qb
            if var existing = buckets[key] {
                existing.r += r
                existing.g += g
                existing.b += b
                existing.n += 1
                buckets[key] = existing
            } else {
                buckets[key] = (r, g, b, 1)
            }
        }

        let sorted = buckets.values.sorted { $0.n > $1.n }.prefix(count)
        return sorted.map { b in
            NSColor(
                srgbRed: CGFloat(b.r) / CGFloat(b.n) / 255.0,
                green: CGFloat(b.g) / CGFloat(b.n) / 255.0,
                blue: CGFloat(b.b) / CGFloat(b.n) / 255.0,
                alpha: 1.0
            )
        }
    }
}
