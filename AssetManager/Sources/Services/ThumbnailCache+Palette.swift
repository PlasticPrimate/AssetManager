import AppKit
import Foundation
import ImageIO
import SwiftUI

extension ThumbnailCache {
    /// Extracts perceptual OKLCH `ColorSortKey`s in parallel using **only local RAM and SSD caches**
    /// (micro-thumbnails -> compressed micro blobs -> cached 560px RAM/SSD previews, zero NAS reads).
    nonisolated func extractColorKeys(for items: [AssetItem]) async -> [String: UInt32] {
        guard !items.isEmpty else { return [:] }
        // Guarantee launch-time micro-thumbnail blobs are loaded before Color Sort runs (zero NAS reads).
        await microInitialLoadTask.value
        let smallTier = Self.smallTier
        let diskDir = diskCacheDir
        let prefix = Self.cacheFilePrefix

        // Lazily scan `Thumbnails/` only if an item misses both `microMemoryCache` and `microBlobs`.
        final class LazyDiskNames: @unchecked Sendable {
            private let lock = NSLock()
            private var cached: Set<String>?
            private let load: @Sendable () -> Set<String>
            init(load: @escaping @Sendable () -> Set<String>) { self.load = load }
            func names() -> Set<String> {
                lock.lock(); defer { lock.unlock() }
                if let cached { return cached }
                let loaded = load()
                cached = loaded
                return loaded
            }
        }
        let lazyDiskNames = LazyDiskNames { [self] in self.savedDiskFilenames() }

        let work: [(id: String, key: String)] = items.map { ($0.id, cacheKey(for: $0, size: smallTier)) }

        func localCGImage(for key: String) -> CGImage? {
            if let stripCG = microStrip.cgImage(forKey: key) {
                return stripCG
            }
            if let micro = microMemoryCache.object(forKey: key),
               let cg = micro.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return cg
            }
            if let blob = microBlobs.data(forKey: key),
               let micro = MicroThumbnailStore.decodeBlob(blob) {
                microMemoryCache.setObject(micro, forKey: key)
                if let cg = micro.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    return cg
                }
            }
            if let small = smallMemoryCache.object(forKey: key),
               let cg = small.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return cg
            }
            let existingFiles = lazyDiskNames.names()
            let jpgName = "\(prefix)\(key).jpg"
            let pngName = "\(prefix)\(key).png"
            let url: URL?
            if existingFiles.contains(jpgName) {
                url = diskDir.appendingPathComponent(jpgName)
            } else if existingFiles.contains(pngName) {
                url = diskDir.appendingPathComponent(pngName)
            } else {
                url = nil
            }
            guard let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 64,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        }

        return await withTaskGroup(of: (String, UInt32)?.self, returning: [String: UInt32].self) { group in
            var results: [String: UInt32] = [:]
            results.reserveCapacity(work.count)
            var next = 0
            let concurrency = min(8, work.count)
            for _ in 0..<concurrency {
                let entry = work[next]; next += 1
                group.addTask {
                    guard let cg = localCGImage(for: entry.key),
                          let key = ColorSortKey.extract(from: cg) else { return nil }
                    return (entry.id, key.packed)
                }
            }
            while let pair = await group.next() {
                if let pair {
                    results[pair.0] = pair.1
                }
                if Task.isCancelled { group.cancelAll(); break }
                if next < work.count {
                    let entry = work[next]; next += 1
                    group.addTask {
                        guard let cg = localCGImage(for: entry.key),
                              let key = ColorSortKey.extract(from: cg) else { return nil }
                        return (entry.id, key.packed)
                    }
                }
            }
            return results
        }
    }

    /// Extracts dominant colors by reusing the saved `smallTier` copy (never generating a separate tiny file).
    func dominantPalette(for item: AssetItem) async -> [Color] {
        let key = "pal_\(item.id)_\(item.dateModified.timeIntervalSince1970)"
        if let cached = paletteCache.object(forKey: key) {
            return cached.map { Color(nsColor: $0) }
        }
        guard let thumb = await thumbnail(for: item, maxPixelSize: CGFloat(Self.smallTier), lane: .viewer)?.nsImage,
              let cgImage = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }

        let colors = extractPalette(from: cgImage, count: 5)
        paletteCache.setObject(colors, forKey: key)
        return colors.map { Color(nsColor: $0) }
    }

    private func extractPalette(from cgImage: CGImage, count: Int) -> [NSColor] {
        Self.extractPaletteColors(from: cgImage, count: count)
    }

    nonisolated static func extractPaletteColors(from cgImage: CGImage, count: Int) -> [NSColor] {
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
            let alpha = Int(pixels[i + 3])
            if alpha < 32 { continue } // ignore transparent pixels on stickers/PNGs
            // Un-premultiply RGB so semi-transparent pixels don't darken swatches toward black/gray.
            let r = min(255, Int(pixels[i]) * 255 / alpha)
            let g = min(255, Int(pixels[i + 1]) * 255 / alpha)
            let b = min(255, Int(pixels[i + 2]) * 255 / alpha)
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
