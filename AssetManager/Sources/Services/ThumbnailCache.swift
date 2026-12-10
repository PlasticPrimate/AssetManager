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

/// Thread-safe `NSCache` wrapper for Swift 6 strict concurrency (`NSCache` is thread-safe per Foundation docs).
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

/// Two-tier local preview cache (small 560px + large 1,600px, with PNG transparency preservation)
/// backed by memory + SSD so browsing NAS shares stays instant.
///
/// - Grid cards, filmstrip, Inspector, and palette share the two permanent sizes (never 10 separate sizes).
/// - Background preparation and grid cards share the exact same `PreviewLoader` key, so a file is never
///   read twice over the NAS and queued background work is promoted immediately when a card appears.
actor ThumbnailCache {
    static let shared = ThumbnailCache()

    /// Two permanent saved preview sizes (longest side, pixels), like Apple Photos.
    nonisolated static let smallTier = 560
    nonisolated static let largeTier = 1600
    nonisolated static let gridTiers = [smallTier, largeTier]
    private nonisolated static let cacheFilePrefix = "v2_"

    private nonisolated let memoryCache = SendableImageCache(countLimit: 600, totalCostLimit: 400 * 1024 * 1024)
    private nonisolated let fullImageCache = SendableImageCache(countLimit: 14, totalCostLimit: 180 * 1024 * 1024)
    private nonisolated let diskCacheDir: URL
    private let paletteCache = NSCache<NSString, NSArray>()

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        diskCacheDir = caches.appendingPathComponent("com.atelier.AssetManager/Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskCacheDir, withIntermediateDirectories: true)

        // Quietly clean up pre-v2 multi-tier cache files left on disk after upgrading.
        let dir = diskCacheDir
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(15))
            Self.cleanupLegacyFiles(in: dir)
        }
    }

    /// Smallest permanent tier that fills a card of `size` points at `scale` (Retina = 2) without stretching.
    nonisolated static func gridTier(forCard size: CGSize, aspectRatio: CGFloat, scale: CGFloat) -> Int {
        let r = max(0.05, aspectRatio)
        let w = size.width * scale, h = size.height * scale
        let needed = r >= 1 ? max(w, h * r) : max(h, w / r)
        return needed <= CGFloat(smallTier) ? smallTier : largeTier
    }

    /// Instant RAM lookup: the sharpest grid preview already decoded, up to `tier`.
    nonisolated func cachedGridThumbnail(for item: AssetItem, upTo tier: Int) -> NSImage? {
        for size in Self.gridTiers.reversed() where size <= tier {
            if let mem = memoryCache.object(forKey: cacheKey(for: item, size: size)) { return mem }
        }
        return nil
    }

    /// Instant RAM lookup for an *exact* preview tier (used by the fast-scroll debounce check).
    nonisolated func cachedExactGridThumbnail(for item: AssetItem, tier: Int) -> NSImage? {
        memoryCache.object(forKey: cacheKey(for: item, size: tier))
    }

    /// Synchronous 0ms RAM lookup for an already-decoded full-screen image (3,200px RAM-only copy).
    nonisolated func syncFullImage(for item: AssetItem) -> NSImage? {
        let key = cacheKey(for: item, size: 3200)
        return fullImageCache.object(forKey: key)
    }

    /// Synchronous 0ms RAM lookup for the best already-cached preview image (largest first).
    nonisolated func syncPreviewImage(for item: AssetItem) -> NSImage? {
        if let full = syncFullImage(for: item) {
            return full
        }
        for size in Self.gridTiers.reversed() {
            if let mem = memoryCache.object(forKey: cacheKey(for: item, size: size)) {
                return mem
            }
        }
        return nil
    }

    /// Returns the best already-cached preview image (memory first, then local disk cache) for instant blur-up.
    nonisolated func cachedPreview(for item: AssetItem) async -> SendableImage? {
        if let mem = syncPreviewImage(for: item) {
            return SendableImage(nsImage: mem)
        }
        for size in Self.gridTiers.reversed() {
            let key = cacheKey(for: item, size: size)
            if let diskImage = loadFromDisk(key: key) {
                memoryCache.setObject(diskImage, forKey: key, cost: Self.cost(of: diskImage))
                return SendableImage(nsImage: diskImage)
            }
        }
        return nil
    }

    /// Decodes a crisp full-screen viewer image (RAM-only, capped at 3,200px) off the main thread.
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
            if let decoded = Self.generateImageThumbnail(url: item.url, maxPixelSize: CGFloat(maxPixelSize)) {
                fullImageCache.setObject(decoded, forKey: key, cost: Self.cost(of: decoded))
                return SendableImage(nsImage: decoded)
            }
            if let fallback = NSImage(contentsOf: item.url) {
                fullImageCache.setObject(fallback, forKey: key, cost: Self.cost(of: fallback))
                return SendableImage(nsImage: fallback)
            }
            return nil
        }
    }

    /// A preview of `item` quantized to the two permanent tiers (`smallTier` or `largeTier`):
    /// checks RAM, then saved SSD copy, then generates through the shared `PreviewLoader`.
    nonisolated func thumbnail(
        for item: AssetItem,
        maxPixelSize: CGFloat = CGFloat(smallTier),
        lane: PreviewLoader.Lane = .grid,
        generate: Bool = true
    ) async -> SendableImage? {
        let tier = Int(maxPixelSize) <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        if let mem = memoryCache.object(forKey: key) {
            return SendableImage(nsImage: mem)
        }

        if let diskImage = loadFromDisk(key: key) {
            memoryCache.setObject(diskImage, forKey: key, cost: Self.cost(of: diskImage))
            return SendableImage(nsImage: diskImage)
        }
        if Task.isCancelled || !generate { return nil }

        let loaded = await PreviewLoader.shared.load(key: key, lane: lane) { [self] in
            if let mem = memoryCache.object(forKey: key) { return SendableImage(nsImage: mem) }
            if let diskImage = loadFromDisk(key: key) { return SendableImage(nsImage: diskImage) }
            guard let generated = await Self.generate(for: item, maxPixelSize: CGFloat(tier)) else { return nil }
            saveToDisk(image: generated, key: key)
            return SendableImage(nsImage: generated)
        }
        if let loaded {
            memoryCache.setObject(loaded.nsImage, forKey: key, cost: Self.cost(of: loaded.nsImage))
        }
        return loaded
    }

    /// True if a copy of this tier is already saved on the Mac (PNG or JPEG).
    nonisolated func hasSavedCopy(for item: AssetItem, size: Int) -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        return existingDiskURL(forKey: cacheKey(for: item, size: tier)) != nil
    }

    /// Makes and saves a copy ahead of time in the background lane without filling RAM.
    /// Shares the exact same load key as `thumbnail(...)` so a visible card promotes this job instead of
    /// reading the NAS twice.
    nonisolated func prepareSavedCopy(for item: AssetItem, size: Int, lane: PreviewLoader.Lane = .background) async {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        guard existingDiskURL(forKey: key) == nil else { return }
        _ = await PreviewLoader.shared.load(key: key, lane: lane) { [self] in
            if let existing = loadFromDisk(key: key) { return SendableImage(nsImage: existing) }
            guard let generated = await Self.generate(for: item, maxPixelSize: CGFloat(tier)) else { return nil }
            saveToDisk(image: generated, key: key)
            return SendableImage(nsImage: generated)
        }
    }

    /// Extracts dominant colors by reusing the saved `smallTier` copy (never generating a separate tiny file).
    func dominantPalette(for item: AssetItem) async -> [Color] {
        let key = "pal_\(item.url.path)_\(item.dateModified.timeIntervalSince1970)" as NSString
        if let cached = paletteCache.object(forKey: key) as? [NSColor] {
            return cached.map { Color(nsColor: $0) }
        }
        guard let thumb = await thumbnail(for: item, maxPixelSize: CGFloat(Self.smallTier), lane: .viewer)?.nsImage,
              let cgImage = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }

        let colors = extractPalette(from: cgImage, count: 5)
        paletteCache.setObject(colors as NSArray, forKey: key)
        return colors.map { Color(nsColor: $0) }
    }

    // MARK: - Disk & Transparency Helpers

    private nonisolated func cacheKey(for item: AssetItem, size: Int) -> String {
        let raw = "\(item.url.path)|\(item.fileSize)|\(Int(item.dateModified.timeIntervalSince1970))|\(size)|v2"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated func diskURL(forKey key: String, ext: String) -> URL {
        diskCacheDir.appendingPathComponent("\(Self.cacheFilePrefix)\(key).\(ext)")
    }

    private nonisolated func existingDiskURL(forKey key: String) -> URL? {
        let fm = FileManager.default
        let png = diskURL(forKey: key, ext: "png")
        if fm.fileExists(atPath: png.path) { return png }
        let jpg = diskURL(forKey: key, ext: "jpg")
        if fm.fileExists(atPath: jpg.path) { return jpg }
        return nil
    }

    private nonisolated func loadFromDisk(key: String) -> NSImage? {
        guard let url = existingDiskURL(forKey: key) else { return nil }
        return Self.decodedImage(at: url)
    }

    /// Saves transparent images as PNG (preserving see-through areas on PNGs/stickers/WebPs) and opaque
    /// images as compact 90% JPEG.
    private nonisolated func saveToDisk(image: NSImage, key: String) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let keepAlpha = Self.hasMeaningfulAlpha(cg)
        let ext = keepAlpha ? "png" : "jpg"
        let uti = keepAlpha ? UTType.png.identifier : UTType.jpeg.identifier
        let url = diskURL(forKey: key, ext: ext)

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else { return }
        let props: CFDictionary? = keepAlpha ? nil : ([kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        CGImageDestinationAddImage(dest, cg, props)
        guard CGImageDestinationFinalize(dest) else { return }
        try? (data as Data).write(to: url, options: .atomic)
    }

    /// Fast (<0.2ms) check for whether an image actually has see-through pixels, so opaque PNG screenshots
    /// stay compact JPEGs while stickers and transparent PNGs stay transparent.
    nonisolated static func hasMeaningfulAlpha(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let sampleW = min(cgImage.width, 128)
        let sampleH = min(cgImage.height, 128)
        guard sampleW > 0, sampleH > 0 else { return false }
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.interpolationQuality = .low
        ctx.setBlendMode(.copy)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        for i in stride(from: 3, to: pixels.count, by: 4) {
            if pixels[i] < 250 { return true }
        }
        return false
    }

    private nonisolated static func cleanupLegacyFiles(in dir: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where !name.hasPrefix(cacheFilePrefix) && !name.hasPrefix(".") {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Generation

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

    private nonisolated static func decodedImage(at url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private nonisolated static func cost(of image: NSImage) -> Int {
        max(1, Int(image.size.width * image.size.height * 4))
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
            let alpha = pixels[i + 3]
            if alpha < 32 { continue } // ignore transparent pixels on stickers/PNGs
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
