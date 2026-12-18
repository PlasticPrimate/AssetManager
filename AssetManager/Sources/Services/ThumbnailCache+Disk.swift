import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension ThumbnailCache {
    private nonisolated static let hexTable: [UInt8] = Array("0123456789abcdef".utf8)

    /// Exact filename ownership check matching `diskURL(forKey:ext:in:)`:
    /// `v2_` + 32 lowercase hex characters + `.jpg` or `.png` (39 ASCII bytes total).
    /// Prevents cache clearing/pruning from ever matching unrelated user files like `v2_portrait.png`.
    nonisolated static func isManagedCacheFilename(_ name: String) -> Bool {
        let utf8 = name.utf8
        let expectedLen = 3 + cacheKeyHexLength + 4 // "v2_" + 32 hex + ".jpg" or ".png"
        guard utf8.count == expectedLen else { return false }
        var idx = utf8.startIndex
        guard utf8[idx] == 0x76 else { return false } // 'v'
        utf8.formIndex(after: &idx)
        guard utf8[idx] == 0x32 else { return false } // '2'
        utf8.formIndex(after: &idx)
        guard utf8[idx] == 0x5F else { return false } // '_'
        utf8.formIndex(after: &idx)
        for _ in 0..<cacheKeyHexLength {
            let b = utf8[idx]
            let isDigit = b >= 0x30 && b <= 0x39 // '0'...'9'
            let isLowerHex = b >= 0x61 && b <= 0x66 // 'a'...'f'
            if !isDigit && !isLowerHex { return false }
            utf8.formIndex(after: &idx)
        }
        guard utf8[idx] == 0x2E else { return false } // '.'
        utf8.formIndex(after: &idx)
        let e1 = utf8[idx]; utf8.formIndex(after: &idx)
        let e2 = utf8[idx]; utf8.formIndex(after: &idx)
        let e3 = utf8[idx]
        let isJpg = (e1 == 0x6A && e2 == 0x70 && e3 == 0x67) // "jpg"
        let isPng = (e1 == 0x70 && e2 == 0x6E && e3 == 0x67) // "png"
        return isJpg || isPng
    }

    /// Snapshot of all filenames currently saved in the local disk cache (one directory read instead of
    /// thousands of per-file `stat()` calls when checking which assets need background preparation).
    nonisolated func savedDiskFilenames() -> Set<String> {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: diskCacheDir.path) else {
            return []
        }
        return Set(names)
    }

    /// Fast O(1) check against a `savedDiskFilenames()` snapshot.
    nonisolated func hasSavedCopy(for item: AssetItem, size: Int, in existingFiles: Set<String>) -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        return existingFiles.contains("\(Self.cacheFilePrefix)\(key).jpg")
            || existingFiles.contains("\(Self.cacheFilePrefix)\(key).png")
    }

    /// True if a copy of this tier is already saved on the Mac (PNG or JPEG).
    nonisolated func hasSavedCopy(for item: AssetItem, size: Int) -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        return existingDiskURL(forKey: cacheKey(for: item, size: tier), tier: tier) != nil
    }

    /// Makes and saves a copy ahead of time in the background lane without filling RAM.
    /// Shares the exact same load key as `thumbnail(...)` so a visible card promotes this job instead of
    /// reading the NAS twice.
    @discardableResult
    nonisolated func prepareSavedCopy(for item: AssetItem, size: Int, lane: PreviewLoader.Lane = .background) async -> Bool {
        let tier = size <= Self.smallTier ? Self.smallTier : Self.largeTier
        let key = cacheKey(for: item, size: tier)
        if existingDiskURL(forKey: key, tier: tier) != nil { return true }
        let loaded = await PreviewLoader.shared.load(key: key, lane: lane) { [self] in
            if let existing = loadFromDisk(key: key, tier: tier) { return SendableImage(nsImage: existing) }
            guard let generated = await Self.generate(for: item, maxPixelSize: CGFloat(tier)) else { return nil }
            saveToDisk(image: generated, key: key, tier: tier, saveMicro: tier == Self.smallTier)
            return SendableImage(nsImage: generated)
        }
        return loaded != nil
    }

    // MARK: - Disk & Transparency Helpers

    nonisolated func cacheKey(for item: AssetItem, size: Int) -> String {
        let mtimeSec = Int(item.dateModified.timeIntervalSince1970)
        let lookup = CacheKeyMemo.LookupKey(
            id: item.id,
            fileSize: item.fileSize,
            mtimeSec: mtimeSec,
            size: size
        )
        if let cached = cacheKeyMemo.value(for: lookup) {
            return cached
        }
        // SVGs and PDFs carry version suffixes so older QuickLook / sRGB previews are replaced cleanly.
        let version = item.isSVG ? "v2svg" : (item.isPDFCompatible ? "v2pdfp3" : "v2")
        let raw = "\(item.id)|\(item.fileSize)|\(mtimeSec)|\(size)|\(version)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for byte in digest.prefix(16) {
            out.append(Self.hexTable[Int(byte >> 4)])
            out.append(Self.hexTable[Int(byte & 0x0F)])
        }
        let key = String(decoding: out, as: UTF8.self)
        cacheKeyMemo.insert(key, for: lookup)
        return key
    }

    private nonisolated func cacheDirectory(for tier: Int) -> URL {
        tier > Self.smallTier ? CacheRuntimeConfig.shared.activeViewerCacheDir() : diskCacheDir
    }

    private nonisolated func diskURL(forKey key: String, ext: String, in dir: URL) -> URL {
        dir.appendingPathComponent("\(Self.cacheFilePrefix)\(key).\(ext)")
    }

    nonisolated func existingDiskURL(forKey key: String, tier: Int = smallTier) -> URL? {
        let fm = FileManager.default
        let primaryDir = cacheDirectory(for: tier)
        // Most assets are opaque JPEGs; checking .jpg first cuts failed stat() syscalls nearly in half.
        let jpg = diskURL(forKey: key, ext: "jpg", in: primaryDir)
        if fm.fileExists(atPath: jpg.path) { return jpg }
        let png = diskURL(forKey: key, ext: "png", in: primaryDir)
        if fm.fileExists(atPath: png.path) { return png }
        // Backward compatibility: check legacy Thumbnails dir for pre-v0.5.182 1,600px files.
        if tier > Self.smallTier, primaryDir != diskCacheDir {
            let legacyJpg = diskURL(forKey: key, ext: "jpg", in: diskCacheDir)
            if fm.fileExists(atPath: legacyJpg.path) { return legacyJpg }
            let legacyPng = diskURL(forKey: key, ext: "png", in: diskCacheDir)
            if fm.fileExists(atPath: legacyPng.path) { return legacyPng }
        }
        return nil
    }

    nonisolated func loadFromDisk(key: String, tier: Int = smallTier) -> NSImage? {
        guard let url = existingDiskURL(forKey: key, tier: tier) else { return nil }
        if tier > Self.smallTier && markViewerKeyTouchedIfNeeded(key) {
            // Touch mtime at most once per session so LRU pruning keeps recently viewed photos
            // without hammering APFS metadata on repeat views.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return Self.decodedImage(at: url)
    }

    /// Saves transparent images as PNG (preserving see-through areas on PNGs/stickers/WebPs) and opaque
    /// images as compact 90% JPEG. For 560px previews, also saves a ~80px micro-thumbnail locally.
    nonisolated func saveToDisk(image: NSImage, key: String, tier: Int = smallTier, saveMicro: Bool = false) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let keepAlpha = Self.hasMeaningfulAlpha(cg)
        let ext = keepAlpha ? "png" : "jpg"
        let uti = keepAlpha ? UTType.png.identifier : UTType.jpeg.identifier
        let dir = cacheDirectory(for: tier)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = diskURL(forKey: key, ext: ext, in: dir)

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else { return }
        let props: CFDictionary? = keepAlpha ? nil : ([kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        CGImageDestinationAddImage(dest, cg, props)
        guard CGImageDestinationFinalize(dest) else { return }
        try? (data as Data).write(to: url, options: .atomic)

        if tier > Self.smallTier {
            CacheRuntimeConfig.shared.noteViewerCacheWrite()
        }

        if saveMicro {
            if let astcSlot = ASTCStripStore.encodeSlot(key: key, from: cg, hasAlpha: keepAlpha) {
                astcStrip.append(slot: astcSlot)
            }
            if let slot = MicroStripStore.renderSlot(key: key, from: cg, hasAlpha: keepAlpha) {
                microStrip.append(slot: slot)
            }
            if let micro = MicroThumbnailStore.encodeMicro(from: cg, preserveAlpha: keepAlpha) {
                microStore.save(key: key, data: micro.data)
            }
        }
    }

    /// Exact full-resolution check for whether an image actually has any see-through pixel, so opaque
    /// PNG screenshots stay compact JPEGs while stickers and PNGs with even tiny (e.g. 1×1 or 8×8)
    /// transparent regions preserve PNG transparency. Zero-copy direct byte scan for standard 32-bit
    /// buffers, with a bounded-memory full-resolution RGBA8 strip fallback for 16-bit/exotic formats.
    nonisolated static func hasMeaningfulAlpha(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return false }

        if cgImage.bitsPerComponent == 8 && cgImage.bitsPerPixel == 32,
           let alphaOffset = alphaByteOffset(for: cgImage.alphaInfo, bitmapInfo: cgImage.bitmapInfo),
           let cfData = cgImage.dataProvider?.data,
           let ptr = CFDataGetBytePtr(cfData) {
            let bytesPerRow = cgImage.bytesPerRow
            let totalBytes = CFDataGetLength(cfData)
            if bytesPerRow >= width * 4 && bytesPerRow * (height - 1) + width * 4 <= totalBytes {
                for y in 0..<height {
                    var idx = y * bytesPerRow + alphaOffset
                    let end = y * bytesPerRow + width * 4
                    while idx < end {
                        if ptr[idx] < 255 { return true }
                        idx += 4
                    }
                }
                return false
            }
        }

        // Exact full-resolution fallback for 16-bit/float/indexed formats, rendered in horizontal
        // RGBA8 strips so memory stays bounded even for very large images while checking every pixel.
        let stripHeight = min(height, 256)
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 255, count: bytesPerRow * stripHeight)
        let rgbSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        var stripY = 0
        while stripY < height {
            let rows = min(stripHeight, height - stripY)
            guard let slice = cgImage.cropping(to: CGRect(x: 0, y: stripY, width: width, height: rows)),
                  let ctx = CGContext(
                      data: &rgba,
                      width: width,
                      height: rows,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: rgbSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return true }
            ctx.setBlendMode(.copy)
            ctx.draw(slice, in: CGRect(x: 0, y: 0, width: width, height: rows))
            let byteCount = bytesPerRow * rows
            var idx = 3
            while idx < byteCount {
                if rgba[idx] < 255 { return true }
                idx += 4
            }
            stripY += rows
        }
        return false
    }

    private nonisolated static func alphaByteOffset(for alphaInfo: CGImageAlphaInfo, bitmapInfo: CGBitmapInfo) -> Int? {
        let order = bitmapInfo.intersection(.byteOrderMask)
        let isLittle = (order == .byteOrder32Little)
        let isBigOrDefault = (order == .byteOrder32Big || order == CGBitmapInfo(rawValue: 0))
        guard isLittle || isBigOrDefault else { return nil }
        switch alphaInfo {
        case .premultipliedLast, .last:
            return isLittle ? 0 : 3
        case .premultipliedFirst, .first:
            return isLittle ? 3 : 0
        default:
            return nil
        }
    }

    nonisolated static let legacyLargeSweepKey = "AssetManager.didSweepLegacyLargeThumbnails.v1"

    /// Removes pre-v2 files and (once per install) any leftover pre-v0.5.182 large (>560px)
    /// viewer previews that were stored inside `Thumbnails/` before `ViewerPreviews/` existed.
    @discardableResult
    nonisolated static func cleanupLegacyFiles(
        in dir: URL,
        userDefaults: UserDefaults = .standard
    ) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return 0 }
        var removed = 0
        for name in names where !name.hasPrefix(cacheFilePrefix) && !name.hasPrefix(".") {
            if (try? fm.removeItem(at: dir.appendingPathComponent(name))) != nil {
                removed += 1
            }
        }

        if !userDefaults.bool(forKey: legacyLargeSweepKey) {
            for name in names where name.hasPrefix(cacheFilePrefix) {
                let url = dir.appendingPathComponent(name)
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
                    continue
                }
                let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
                let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
                if max(w, h) > smallTier {
                    if (try? fm.removeItem(at: url)) != nil {
                        removed += 1
                    }
                }
            }
            userDefaults.set(true, forKey: legacyLargeSweepKey)
        }
        return removed
    }
}
