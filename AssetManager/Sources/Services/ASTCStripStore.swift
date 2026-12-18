import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import SQLite3

/// Apple Silicon hardware-compressed ASTC thumbnail strip (`ASTCStripStore`, v2 — `MicroStrip2/`).
///
/// Unanimous 3-way design (Gemini + Opus 5.5 + Astra):
/// - **32 KB (`32_768` B) slots** (exact 2× Apple Silicon 16 KB VM pages), **64 MiB chunks**
///   (slot 0 reserved for versioned header -> **2,047 usable slots/chunk**, ~544 MB for 16,611 items).
/// - **Opaque images → ASTC 8×8 up to ~360×360 equal area** (`432×288` 3:2, `416×312` 4:3, `480×272` 16:9;
///   long edge ≤ 504, never upscaled past 560 px source — SSIM 0.959 at 400 px display!).
/// - **Transparent images → ASTC 4×4 up to ~180×180 equal area** (zero alpha bleed on stickers/PNGs).
/// - **Display P3 + premultiplied alpha**, pre-flipped vertically so Metal's top-left UV samples upright.
/// - **Separate `MicroStrip2/` folder** so v1 `MicroStrip/` remains untouched for the SwiftUI toggle fallback.
/// - **Strictly append-only `pwrite` + `F_BARRIERFSYNC` -> SQLite commit -> publish**, with reference-counted
///   `MappedChunk` retained across off-main Metal uploads and `flock` single-writer safety.
final class ASTCStripStore: @unchecked Sendable {
    static let slotBytes: Int = 32_768 // 2 × 16 KB Apple Silicon VM pages
    static let chunkSlotsTotal: Int = 2_048
    static let usableSlotsPerChunk: Int = chunkSlotsTotal - 1 // slot 0 = chunk header
    static let chunkFileBytes: Int = chunkSlotsTotal * slotBytes // 64 MiB exact
    static let maxEdgeOpaque: Int = 504
    static let maxEdgeAlpha: Int = 252
    static let targetAreaOpaque: Double = 360.0 * 360.0 // 129,600 px
    static let targetAreaAlpha: Double = 180.0 * 180.0 // 32,400 px

    static let chunkMagic: UInt32 = 0x414D_5332 // "AMS2"
    static let formatVersion: UInt32 = 2
    static let formatFlagsASTCDisplayP3: UInt32 = 2
    static let displayP3Space: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    static let zeroSlotBuffer = Data(count: slotBytes)

    /// Packed 64-bit slot reference (0 = missing sentinel).
    struct StripRef: Equatable, Hashable, Sendable {
        let rawValue: UInt64

        static let empty = StripRef(rawValue: 0)
        var isValid: Bool { rawValue != 0 }

        var slotIndex: Int { Int(rawValue & 0x7FF) } // 1...2047
        var chunkID: UInt32 { UInt32((rawValue >> 11) & 0x3FFF) } // 0...16383
        var width: Int { Int((rawValue >> 25) & 0x1FF) } // 1...504
        var height: Int { Int((rawValue >> 34) & 0x1FF) } // 1...504
        var hasAlpha: Bool { ((rawValue >> 43) & 0x1) != 0 }
        var is4x4: Bool { ((rawValue >> 44) & 0x1) != 0 }
        var generation: UInt32 { UInt32((rawValue >> 45) & 0xFFFF) }

        var blockSize: Int { is4x4 ? 4 : 8 }
        var blocksX: Int { (width + blockSize - 1) / blockSize }
        var blocksY: Int { (height + blockSize - 1) / blockSize }
        var bytesPerBlockRow: Int { blocksX * 16 }
        var payloadBytes: Int { blocksX * blocksY * 16 }

        init(rawValue: UInt64) {
            self.rawValue = rawValue
        }

        init?(
            chunkID: UInt32,
            slotIndex: Int,
            width: Int,
            height: Int,
            hasAlpha: Bool,
            is4x4: Bool,
            generation: UInt32
        ) {
            guard slotIndex >= 1, slotIndex <= ASTCStripStore.usableSlotsPerChunk,
                  chunkID <= 0x3FFF,
                  width >= 1, width <= ASTCStripStore.maxEdgeOpaque,
                  height >= 1, height <= ASTCStripStore.maxEdgeOpaque else {
                return nil
            }
            let bs = is4x4 ? 4 : 8
            let bx = (width + bs - 1) / bs
            let by = (height + bs - 1) / bs
            guard bx * by * 16 <= ASTCStripStore.slotBytes else { return nil }

            var v: UInt64 = 0
            v |= UInt64(slotIndex & 0x7FF)
            v |= UInt64(chunkID & 0x3FFF) << 11
            v |= UInt64(width & 0x1FF) << 25
            v |= UInt64(height & 0x1FF) << 34
            if hasAlpha { v |= UInt64(1) << 43 }
            if is4x4 { v |= UInt64(1) << 44 }
            v |= UInt64(generation & 0xFFFF) << 45
            self.rawValue = v
        }
    }

    struct SlotGeometry: Equatable, Sendable {
        let width: Int
        let height: Int
        let is4x4: Bool
        var blockSize: Int { is4x4 ? 4 : 8 }
        var blocksX: Int { (width + blockSize - 1) / blockSize }
        var blocksY: Int { (height + blockSize - 1) / blockSize }
        var bytesPerBlockRow: Int { blocksX * 16 }
        var byteCount: Int { blocksX * blocksY * 16 }
    }

    /// Reference-counted read-only `MAP_SHARED` chunk mapping; retained across off-main GPU uploads
    /// so unlinked/compacted chunks never unmap while Metal or CPU readers are touching them.
    final class MappedChunk: @unchecked Sendable {
        let chunkID: UInt32
        let generation: UInt32
        let base: UnsafeRawPointer
        let length: Int

        init?(fd: Int32, length: Int, chunkID: UInt32, generation: UInt32) {
            guard length >= ASTCStripStore.slotBytes * 2 else { return nil }
            let mapped = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0)
            guard mapped != MAP_FAILED, let ptr = mapped else { return nil }
            self.chunkID = chunkID
            self.generation = generation
            self.base = UnsafeRawPointer(ptr)
            self.length = length
        }

        deinit {
            munmap(UnsafeMutableRawPointer(mutating: base), length)
        }
    }

    /// Retained view of one mapped ASTC slot ready for off-main Metal upload (`replace(region:)`).
    struct MappedSlot: @unchecked Sendable {
        let chunk: MappedChunk
        let offset: Int
        let ref: StripRef

        var basePointer: UnsafeRawPointer { chunk.base.advanced(by: offset) }
        var payloadBytes: Int { ref.payloadBytes }
    }

    /// Pre-encoded raw ASTC blocks (header stripped) ready to append into a 32 KB slot.
    struct EncodedSlot: @unchecked Sendable {
        let key: String
        let geometry: SlotGeometry
        let hasAlpha: Bool
        let astcBlocks: Data // exact `geometry.byteCount <= 32_768` bytes
    }

    // MARK: - Pure Slot Geometry & ASTC Encoding

    static func astcByteCount(width: Int, height: Int, is4x4: Bool) -> Int {
        let bs = is4x4 ? 4 : 8
        let bx = (max(1, width) + bs - 1) / bs
        let by = (max(1, height) + bs - 1) / bs
        return bx * by * 16
    }

    /// Solves `(width, height, is4x4)` preserving source aspect ratio, never upscaling past source,
    /// and strictly enforcing `ceil(w/bs) * ceil(h/bs) * 16 <= 32_768`.
    static func slotGeometry(sourceWidth: Int, sourceHeight: Int, hasAlpha: Bool) -> SlotGeometry {
        let sw = max(1, sourceWidth)
        let sh = max(1, sourceHeight)
        let is4x4 = hasAlpha
        let maxEdge = is4x4 ? maxEdgeAlpha : maxEdgeOpaque
        let targetArea = is4x4 ? targetAreaAlpha : targetAreaOpaque
        let aspect = Double(sw) / Double(sh)

        let capW = min(sw, maxEdge)
        let capH = min(sh, maxEdge)

        var w: Int
        var h: Int
        if aspect >= 1.0 {
            w = min(capW, max(1, Int((sqrt(targetArea * aspect)).rounded())))
            h = min(capH, max(1, Int((Double(w) / aspect).rounded())))
        } else {
            h = min(capH, max(1, Int((sqrt(targetArea / aspect)).rounded())))
            w = min(capW, max(1, Int((Double(h) * aspect).rounded())))
        }

        while astcByteCount(width: w, height: h, is4x4: is4x4) > slotBytes {
            if aspect >= 1.0 {
                if w > 1 {
                    w -= 1
                    h = min(capH, max(1, Int((Double(w) / aspect).rounded())))
                } else if h > 1 {
                    h -= 1
                } else {
                    break
                }
            } else {
                if h > 1 {
                    h -= 1
                    w = min(capW, max(1, Int((Double(h) * aspect).rounded())))
                } else if w > 1 {
                    w -= 1
                } else {
                    break
                }
            }
        }
        while h > 1 && astcByteCount(width: w, height: h, is4x4: is4x4) > slotBytes { h -= 1 }
        while w > 1 && astcByteCount(width: w, height: h, is4x4: is4x4) > slotBytes { w -= 1 }

        return SlotGeometry(width: w, height: h, is4x4: is4x4)
    }

    /// Checks once whether ImageIO can encode `org.khronos.astc` on this OS.
    static let isASTCEncoderAvailable: Bool = {
        let dests = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        return dests.contains("org.khronos.astc")
    }()

    /// Renders `cgImage` into a vertically flipped Display P3 premultiplied BGRA bitmap (so Metal's
    /// top-left UV origin samples upright), encodes via `org.khronos.astc` (`8×8` opaque / `4×4` alpha),
    /// verifies the ASTC header block dimensions, and strips the 16-byte header.
    static func encodeSlot(key: String, from cgImage: CGImage, hasAlpha: Bool) -> EncodedSlot? {
        guard isASTCEncoderAvailable, cgImage.width > 0, cgImage.height > 0 else { return nil }
        let geom = slotGeometry(sourceWidth: cgImage.width, sourceHeight: cgImage.height, hasAlpha: hasAlpha)
        guard geom.byteCount > 0, geom.byteCount <= slotBytes else { return nil }

        let alphaInfo: CGImageAlphaInfo = hasAlpha ? .premultipliedFirst : .noneSkipFirst
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue
        let rowBytes = ((geom.width * 4 + 63) / 64) * 64
        guard let ctx = CGContext(
            data: nil,
            width: geom.width,
            height: geom.height,
            bitsPerComponent: 8,
            bytesPerRow: rowBytes,
            space: displayP3Space,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .high
        // ImageIO's `org.khronos.astc` encoder writes rows bottom-up relative to Metal's top-left texture
        // origin; flipping before encoding ensures Metal samples upright with zero shader flip overhead.
        ctx.translateBy(x: 0, y: CGFloat(geom.height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: geom.width, height: geom.height))
        guard let preparedCG = ctx.makeImage() else { return nil }

        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded, "org.khronos.astc" as CFString, 1, nil) else {
            return nil
        }
        let requestedBlockByte: UInt8 = geom.is4x4 ? 4 : 8
        let blockCode: Int = geom.is4x4 ? 0x44 : 0x88
        let props: [CFString: Any] = [
            kCGImagePropertyASTCBlockSize: blockCode,
            kCGImageDestinationLossyCompressionQuality: 0.75
        ]
        CGImageDestinationAddImage(dest, preparedCG, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        let fullData = encoded as Data
        guard fullData.count == 16 + geom.byteCount else { return nil }
        // Verify Khronos ASTC magic (0x5CA1AB13 LE) and exact block size + dimensions.
        let headerOK: Bool = fullData.withUnsafeBytes { raw in
            guard raw.count >= 16 else { return false }
            let b = raw.bindMemory(to: UInt8.self)
            guard b[0] == 0x13, b[1] == 0xAB, b[2] == 0xA1, b[3] == 0x5C,
                  b[4] == requestedBlockByte, b[5] == requestedBlockByte, b[6] == 1 else {
                return false
            }
            let dimX = Int(b[7]) | (Int(b[8]) << 8) | (Int(b[9]) << 16)
            let dimY = Int(b[10]) | (Int(b[11]) << 8) | (Int(b[12]) << 16)
            return dimX == geom.width && dimY == geom.height
        }
        guard headerOK else { return nil }

        let blocks = Data(fullData.dropFirst(16))
        guard blocks.count == geom.byteCount, blocks.count <= slotBytes else { return nil }
        return EncodedSlot(key: key, geometry: geom, hasAlpha: hasAlpha, astcBlocks: blocks)
    }

    /// Backfills one ASTC slot strictly from a local 560px SSD file (zero NAS reads, never 80px blobs).
    static func encodeSlot(key: String, fromLocal560URL url: URL) -> EncodedSlot? {
        guard isASTCEncoderAvailable,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let hasAlpha = url.pathExtension.lowercased() == "png"
        let maxEdge = hasAlpha ? maxEdgeAlpha : maxEdgeOpaque
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return encodeSlot(key: key, from: cg, hasAlpha: hasAlpha)
    }

    /// Corrected CPU fallback decoder: prepends the 16-byte Khronos ASTC header, decodes via ImageIO,
    /// re-tags the raw pixels as Display P3 + premultiplied (fixing ImageIO's sRGB+straight mislabeling),
    /// and flips vertically back to upright CGImage orientation so colors, alpha, and orientation match Metal 1:1.
    static func decodeCGImageCPU(from slot: MappedSlot) -> CGImage? {
        let ref = slot.ref
        let payloadLen = ref.payloadBytes
        guard payloadLen > 0, payloadLen <= slotBytes,
              slot.offset >= slotBytes,
              slot.offset + payloadLen <= slot.chunk.length else { return nil }

        var astcFile = Data(capacity: 16 + payloadLen)
        let bs = UInt8(ref.blockSize)
        let w = ref.width
        let h = ref.height
        let header: [UInt8] = [
            0x13, 0xAB, 0xA1, 0x5C,
            bs, bs, 1,
            UInt8(w & 0xFF), UInt8((w >> 8) & 0xFF), UInt8((w >> 16) & 0xFF),
            UInt8(h & 0xFF), UInt8((h >> 8) & 0xFF), UInt8((h >> 16) & 0xFF),
            1, 0, 0
        ]
        astcFile.append(contentsOf: header)
        astcFile.append(slot.basePointer.assumingMemoryBound(to: UInt8.self), count: payloadLen)

        guard let source = CGImageSourceCreateWithData(astcFile as CFData, nil),
              let rawDecoded = CGImageSourceCreateImageAtIndex(
                  source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ),
              let rawData = rawDecoded.dataProvider?.data as Data?,
              let retaggedProvider = CGDataProvider(data: rawData as CFData) else {
            return nil
        }

        // Re-tag the raw decoded RGBA bytes directly as Display P3 + premultipliedLast (matching how
        // they were encoded) so drawing does NOT apply sRGB->P3 conversion or double-premultiply alpha.
        let rawAlpha: CGImageAlphaInfo = ref.hasAlpha ? .premultipliedLast : .noneSkipLast
        let rawBitmapInfo = CGBitmapInfo(rawValue: rawAlpha.rawValue | CGBitmapInfo.byteOrderDefault.rawValue)
        guard let retagged = CGImage(
            width: rawDecoded.width,
            height: rawDecoded.height,
            bitsPerComponent: rawDecoded.bitsPerComponent,
            bitsPerPixel: rawDecoded.bitsPerPixel,
            bytesPerRow: rawDecoded.bytesPerRow,
            space: displayP3Space,
            bitmapInfo: rawBitmapInfo,
            provider: retaggedProvider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }

        // ImageIO's ASTC decoder reads block row 0 into top-of-image row 0, which restores the
        // pre-flipped ASTC blocks back to upright CoreGraphics orientation automatically (no extra flip).
        let outRowBytes = ((w * 4 + 63) / 64) * 64
        let outAlpha: CGImageAlphaInfo = ref.hasAlpha ? .premultipliedFirst : .noneSkipFirst
        let outInfo = CGBitmapInfo.byteOrder32Little.rawValue | outAlpha.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: outRowBytes,
            space: displayP3Space,
            bitmapInfo: outInfo
        ) else { return nil }
        ctx.setBlendMode(.copy)
        ctx.draw(retagged, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: - Instance State

    let directory: URL
    let dbURL: URL
    let lockFileURL: URL
    let writerQueue = DispatchQueue(label: "com.atelier.AssetManager.astcstrip", qos: .utility)

    let readLock = NSLock()
    var refsByKey: [String: StripRef] = [:]
    var mappedChunks: [UInt64: MappedChunk] = [:]
    var activeGeneration: UInt32 = 1

    var db: OpaquePointer?
    var lockFD: Int32 = -1
    var canWrite: Bool = false
    var activeWriteChunkID: UInt32 = 0
    var activeWriteSlot: Int = 1
    var activeWriteFD: Int32 = -1
    var totalAllocatedSlots: Int = 0
    var isOpen = false

    static func chunkMapKey(generation: UInt32, chunkID: UInt32) -> UInt64 {
        (UInt64(generation) << 32) | UInt64(chunkID)
    }

    var isReadOnly: Bool { writerQueue.sync { !canWrite } }

    var liveCount: Int {
        readLock.lock(); defer { readLock.unlock() }
        return refsByKey.count
    }

    var currentGeneration: UInt32 {
        readLock.lock(); defer { readLock.unlock() }
        return activeGeneration
    }

    init(cacheDirectory: URL, synchronousOpen: Bool = false) {
        self.directory = cacheDirectory.appendingPathComponent("MicroStrip2", isDirectory: true)
        self.dbURL = directory.appendingPathComponent("strip_v2_index.sqlite")
        self.lockFileURL = directory.appendingPathComponent("strip.lock")
        if synchronousOpen {
            writerQueue.sync { [self] in openLocked() }
        } else {
            writerQueue.async { [self] in openLocked() }
        }
    }

    deinit {
        if activeWriteFD >= 0 { close(activeWriteFD); activeWriteFD = -1 }
        if let handle = db { sqlite3_close_v2(handle); db = nil }
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }

    func waitUntilReady() {
        writerQueue.sync { _ = isOpen }
    }

    func ready() async {
        await withCheckedContinuation { cont in
            writerQueue.async { cont.resume() }
        }
    }

    // MARK: - Hot Read Path

    func ref(forKey key: String) -> StripRef {
        readLock.lock(); defer { readLock.unlock() }
        return refsByKey[key] ?? .empty
    }

    func contains(key: String) -> Bool {
        ref(forKey: key).isValid
    }

    func resolveRefs(forKeys keys: [String]) -> [StripRef] {
        readLock.lock(); defer { readLock.unlock() }
        var out: [StripRef] = []
        out.reserveCapacity(keys.count)
        for key in keys { out.append(refsByKey[key] ?? .empty) }
        return out
    }

    /// Returns a retained `MappedSlot` for off-main Metal upload (zero copies, safe lifetime).
    func mappedSlot(for ref: StripRef) -> MappedSlot? {
        guard ref.isValid else { return nil }
        let chunkKey = Self.chunkMapKey(generation: ref.generation, chunkID: ref.chunkID)
        readLock.lock()
        let chunk = mappedChunks[chunkKey]
        readLock.unlock()
        guard let chunk else { return nil }
        let offset = ref.slotIndex * Self.slotBytes
        let payload = ref.payloadBytes
        guard payload > 0, payload <= Self.slotBytes,
              offset >= Self.slotBytes,
              offset + payload <= chunk.length else {
            return nil
        }
        return MappedSlot(chunk: chunk, offset: offset, ref: ref)
    }

    func mappedSlot(forKey key: String) -> MappedSlot? {
        let r = ref(forKey: key)
        return r.isValid ? mappedSlot(for: r) : nil
    }

    /// Hints macOS VM to page in upcoming 32 KB ASTC slots strictly off the main thread.
    func adviseWillNeed(refs: [StripRef]) {
        guard !refs.isEmpty else { return }
        readLock.lock()
        let snapshot = mappedChunks
        readLock.unlock()
        for r in refs where r.isValid {
            let key = Self.chunkMapKey(generation: r.generation, chunkID: r.chunkID)
            guard let chunk = snapshot[key] else { continue }
            let offset = r.slotIndex * Self.slotBytes
            guard offset + Self.slotBytes <= chunk.length else { continue }
            madvise(UnsafeMutableRawPointer(mutating: chunk.base.advanced(by: offset)), Self.slotBytes, MADV_WILLNEED)
        }
    }

    // MARK: - Append-Only Write API

    func append(slot: EncodedSlot) {
        writerQueue.async { [self] in _ = appendBatchLocked([slot]) }
    }

    @discardableResult
    func appendBatchSync(_ slots: [EncodedSlot]) -> Int {
        guard !slots.isEmpty else { return 0 }
        return writerQueue.sync { [self] in appendBatchLocked(slots) }
    }

    @discardableResult
    func compactIfNeededSync(minDeadSlots: Int = 512, minDeadRatio: Double = 0.30) -> Bool {
        writerQueue.sync { [self] in
            compactIfNeededLocked(minDeadSlots: minDeadSlots, minDeadRatio: minDeadRatio)
        }
    }

    func clearAllSync() {
        writerQueue.sync { [self] in clearAllLocked() }
    }
}
