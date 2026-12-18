import AppKit
import CoreGraphics
import Darwin
import Foundation
import SQLite3

/// Apple Photos–style pre-decoded, memory-mapped micro-thumbnail strip (`MicroStripStore`).
///
/// Design invariants (agreed across Gemini, Opus, and Astra):
/// - **Exact 16 KB Apple Silicon VM page per slot** (`slotBytes = 16_384`), 64-byte aligned `rowBytes`,
///   enforcing `alignedRowBytes(width) * height <= 16_384` so no slot ever overflows or straddles two pages.
/// - **Page 0 reserved for versioned chunk header**, leaving 4,095 usable slots per 64 MiB chunk file.
/// - **Color-managed Display P3**, 32-bit little-endian (`noneSkipFirst` BGRX for opaque,
///   `premultipliedFirst` BGRA for alpha) so Core Animation blits with zero color shift or format conversion.
/// - **Strictly append-only writes** via `pwrite` + `fcntl(F_BARRIERFSYNC)` BEFORE SQLite `strip_slots`
///   commit — never writes through the read-only `MAP_SHARED` mapping and never overwrites a live slot.
/// - **Reference-counted `MappedChunk` lifetime** retained inside `CGDataProvider`'s release callback so
///   compacted or cleared chunks unmap automatically once the last live `CGImage` releases (zero dangling pointers,
///   zero session-long leaks, safe unlink without truncation).
/// - **Single-writer `flock`:** if a second app instance opens the same directory, it runs safely read-only.
final class MicroStripStore: @unchecked Sendable {
    static let slotBytes: Int = 16_384
    static let rowAlignment: Int = 64
    static let chunkSlotsTotal: Int = 4_096
    static let usableSlotsPerChunk: Int = chunkSlotsTotal - 1 // slot 0 = chunk header page
    static let chunkFileBytes: Int = chunkSlotsTotal * slotBytes // 64 MiB exact
    static let maxEdgePixels: Int = 80

    static let chunkMagic: UInt32 = 0x414D_5354 // "AMST"
    static let formatVersion: UInt32 = 1
    static let formatFlagsDisplayP3BGRA: UInt32 = 1
    static let displayP3Space: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    static let zeroSlotBuffer = Data(count: slotBytes)

    /// Packed 64-bit slot reference (0 = missing sentinel).
    struct StripRef: Equatable, Hashable, Sendable {
        let rawValue: UInt64

        static let empty = StripRef(rawValue: 0)
        var isValid: Bool { rawValue != 0 }

        var slotIndex: Int { Int(rawValue & 0xFFF) }
        var chunkID: UInt32 { UInt32((rawValue >> 12) & 0x3FFF) }
        var width: Int { Int((rawValue >> 26) & 0x1FF) }
        var height: Int { Int((rawValue >> 35) & 0x1FF) }
        var hasAlpha: Bool { ((rawValue >> 44) & 0x1) != 0 }
        var generation: UInt32 { UInt32((rawValue >> 45) & 0xFFFF) }

        init(rawValue: UInt64) {
            self.rawValue = rawValue
        }

        init?(chunkID: UInt32, slotIndex: Int, width: Int, height: Int, hasAlpha: Bool, generation: UInt32) {
            guard slotIndex >= 1, slotIndex <= MicroStripStore.usableSlotsPerChunk,
                  chunkID <= 0x3FFF,
                  width >= 1, width <= 511,
                  height >= 1, height <= 511 else {
                return nil
            }
            var v: UInt64 = 0
            v |= UInt64(slotIndex & 0xFFF)
            v |= UInt64(chunkID & 0x3FFF) << 12
            v |= UInt64(width & 0x1FF) << 26
            v |= UInt64(height & 0x1FF) << 35
            if hasAlpha { v |= UInt64(1) << 44 }
            v |= UInt64(generation & 0xFFFF) << 45
            self.rawValue = v
        }
    }

    struct SlotGeometry: Equatable, Sendable {
        let width: Int
        let height: Int
        let rowBytes: Int
        var byteCount: Int { rowBytes * height }
    }

    /// Reference-counted owner of one read-only `MAP_SHARED` chunk mapping.
    /// Retained by the store's active chunk table AND by every live `CGDataProvider` created from it,
    /// guaranteeing `munmap` only runs once zero `CGImage`s still reference its bytes.
    final class MappedChunk: @unchecked Sendable {
        let chunkID: UInt32
        let generation: UInt32
        let base: UnsafeRawPointer
        let length: Int

        init?(fd: Int32, length: Int, chunkID: UInt32, generation: UInt32) {
            guard length >= MicroStripStore.slotBytes * 2 else { return nil }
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

    /// Pre-rendered Display P3 BGRA/BGRX payload ready to append into a 16 KB strip slot.
    struct RenderedSlot: @unchecked Sendable {
        let key: String
        let geometry: SlotGeometry
        let hasAlpha: Bool
        let pixels: Data // exact `geometry.byteCount <= 16_384` bytes
    }

    // MARK: - Pure Slot Geometry & Rendering

    static func alignedRowBytes(width: Int) -> Int {
        ((max(1, width) * 4 + (rowAlignment - 1)) / rowAlignment) * rowAlignment
    }

    /// Solves `(width, height, rowBytes)` preserving source aspect ratio while strictly enforcing
    /// `alignedRowBytes(width) * height <= 16_384` and `max(width, height) <= 80` for any input shape.
    static func slotGeometry(sourceWidth: Int, sourceHeight: Int) -> SlotGeometry {
        let sw = max(1, sourceWidth)
        let sh = max(1, sourceHeight)
        let aspect = Double(sw) / Double(sh)

        // Start from pixel area ~4,096 clamped to maxEdgePixels, then refine to fit 64-byte row alignment.
        var w: Int
        var h: Int
        if aspect >= 1.0 {
            w = min(maxEdgePixels, max(1, Int((sqrt(4096.0 * aspect)).rounded())))
            h = max(1, Int((Double(w) / aspect).rounded()))
        } else {
            h = min(maxEdgePixels, max(1, Int((sqrt(4096.0 / aspect)).rounded())))
            w = max(1, Int((Double(h) * aspect).rounded()))
        }

        // Enforce strict 16 KB aligned-row bound (e.g. 85x48 would align to 384*48 = 18,432 > 16,384).
        while alignedRowBytes(width: w) * h > slotBytes {
            if aspect >= 1.0 {
                if w > 1 {
                    w -= 1
                    h = max(1, min(maxEdgePixels, Int((Double(w) / aspect).rounded())))
                } else if h > 1 {
                    h -= 1
                } else {
                    break
                }
            } else {
                if h > 1 {
                    h -= 1
                    w = max(1, min(maxEdgePixels, Int((Double(h) * aspect).rounded())))
                } else if w > 1 {
                    w -= 1
                } else {
                    break
                }
            }
        }
        // Final safety clamp if rounding pushed `h` slightly over after stepping `w`.
        while h > 1 && alignedRowBytes(width: w) * h > slotBytes {
            h -= 1
        }
        while w > 1 && alignedRowBytes(width: w) * h > slotBytes {
            w -= 1
        }
        return SlotGeometry(width: w, height: h, rowBytes: alignedRowBytes(width: w))
    }

    /// Renders any `CGImage` into a Display P3 little-endian 32-bit BGRA/BGRX buffer fitting one 16 KB slot.
    static func renderSlot(key: String, from cgImage: CGImage, hasAlpha: Bool) -> RenderedSlot? {
        guard cgImage.width > 0, cgImage.height > 0 else { return nil }
        let geom = slotGeometry(sourceWidth: cgImage.width, sourceHeight: cgImage.height)
        guard geom.byteCount > 0, geom.byteCount <= slotBytes else { return nil }

        var data = Data(count: geom.byteCount)
        let alphaInfo: CGImageAlphaInfo = hasAlpha ? .premultipliedFirst : .noneSkipFirst
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue

        let ok: Bool = data.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: geom.width,
                      height: geom.height,
                      bitsPerComponent: 8,
                      bytesPerRow: geom.rowBytes,
                      space: displayP3Space,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: geom.width, height: geom.height))
            return true
        }
        guard ok else { return nil }
        return RenderedSlot(key: key, geometry: geom, hasAlpha: hasAlpha, pixels: data)
    }

    /// Fast local-SSD decode + Display P3 BGRA render from an existing 560px JPEG/PNG file (zero NAS reads).
    static func renderSlot(key: String, fromLocalPreviewURL url: URL) -> RenderedSlot? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdgePixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let hasAlpha = url.pathExtension.lowercased() == "png"
        return renderSlot(key: key, from: cg, hasAlpha: hasAlpha)
    }

    /// Decodes an existing compressed micro-thumbnail blob into a Display P3 BGRA strip slot.
    static func renderSlot(key: String, fromCompressedBlob blob: Data) -> RenderedSlot? {
        guard let source = CGImageSourceCreateWithData(blob as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(
                  source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else {
            return nil
        }
        let hasAlpha: Bool = {
            switch cg.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return false
            default: return true
            }
        }()
        return renderSlot(key: key, from: cg, hasAlpha: hasAlpha)
    }

    // MARK: - Instance State

    let directory: URL
    let dbURL: URL
    let lockFileURL: URL
    let writerQueue = DispatchQueue(label: "com.atelier.AssetManager.microstrip", qos: .utility)

    /// Lock protecting the hot read-path index and active mapped chunks (never held during disk I/O).
    let readLock = NSLock()
    var refsByKey: [String: StripRef] = [:]
    var mappedChunks: [UInt64: MappedChunk] = [:] // keyed by (generation << 32) | chunkID
    var activeGeneration: UInt32 = 1

    // Writer-only state (accessed strictly on `writerQueue`)
    var db: OpaquePointer?
    var lockFD: Int32 = -1
    var canWrite: Bool = false
    var activeWriteChunkID: UInt32 = 0
    var activeWriteSlot: Int = 1 // next free slot in `activeWriteChunkID` (1...usableSlotsPerChunk)
    var activeWriteFD: Int32 = -1
    var totalAllocatedSlots: Int = 0
    var isOpen = false

    static func chunkMapKey(generation: UInt32, chunkID: UInt32) -> UInt64 {
        (UInt64(generation) << 32) | UInt64(chunkID)
    }

    var isReadOnly: Bool {
        writerQueue.sync { !canWrite }
    }

    var liveCount: Int {
        readLock.lock(); defer { readLock.unlock() }
        return refsByKey.count
    }

    var currentGeneration: UInt32 {
        readLock.lock(); defer { readLock.unlock() }
        return activeGeneration
    }

    init(cacheDirectory: URL, synchronousOpen: Bool = false) {
        self.directory = cacheDirectory.appendingPathComponent("MicroStrip", isDirectory: true)
        self.dbURL = directory.appendingPathComponent("strip_index.sqlite")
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

    /// Blocks until startup open/index load completes (used by launch migration & tests).
    func waitUntilReady() {
        writerQueue.sync { _ = isOpen }
    }

    /// Async-friendly wait for startup index load.
    func ready() async {
        await withCheckedContinuation { cont in
            writerQueue.async {
                cont.resume()
            }
        }
    }

    // MARK: - Hot Read Path (0ms, zero JPEG decode, zero SQLite, zero disk open)

    func ref(forKey key: String) -> StripRef {
        readLock.lock(); defer { readLock.unlock() }
        return refsByKey[key] ?? .empty
    }

    func contains(key: String) -> Bool {
        ref(forKey: key).isValid
    }

    /// Builds a flat `[StripRef]` array aligned to `keys` off the main thread for hash-free O(1) lookups.
    func resolveRefs(forKeys keys: [String]) -> [StripRef] {
        readLock.lock(); defer { readLock.unlock() }
        var out: [StripRef] = []
        out.reserveCapacity(keys.count)
        for key in keys {
            out.append(refsByKey[key] ?? .empty)
        }
        return out
    }

    /// Wraps the mapped 16 KB slot in a zero-copy `CGImage` (~2–5 µs) retaining its `MappedChunk`.
    func cgImage(for ref: StripRef) -> CGImage? {
        guard ref.isValid else { return nil }
        let chunkKey = Self.chunkMapKey(generation: ref.generation, chunkID: ref.chunkID)
        let chunk: MappedChunk?
        readLock.lock()
        chunk = mappedChunks[chunkKey]
        readLock.unlock()
        guard let chunk else { return nil }

        let slotOffset = ref.slotIndex * Self.slotBytes
        let rowBytes = Self.alignedRowBytes(width: ref.width)
        let byteCount = rowBytes * ref.height
        guard byteCount > 0, byteCount <= Self.slotBytes,
              slotOffset >= Self.slotBytes,
              slotOffset + byteCount <= chunk.length else {
            return nil
        }

        let retained = Unmanaged.passRetained(chunk).toOpaque()
        guard let provider = CGDataProvider(
            dataInfo: retained,
            data: chunk.base.advanced(by: slotOffset),
            size: byteCount,
            releaseData: { info, _, _ in
                if let info {
                    Unmanaged<MappedChunk>.fromOpaque(info).release()
                }
            }
        ) else {
            Unmanaged<MappedChunk>.fromOpaque(retained).release()
            return nil
        }

        let alphaInfo: CGImageAlphaInfo = ref.hasAlpha ? .premultipliedFirst : .noneSkipFirst
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue)
        return CGImage(
            width: ref.width,
            height: ref.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: Self.displayP3Space,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    func cgImage(forKey key: String) -> CGImage? {
        let r = ref(forKey: key)
        return r.isValid ? cgImage(for: r) : nil
    }

    func nsImage(forKey key: String) -> NSImage? {
        guard let cg = cgImage(forKey: key) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Hints macOS VM to page in upcoming strip slots strictly off the main thread (`MADV_WILLNEED`).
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

    // MARK: - Append-Only Write API (pwrite + F_BARRIERFSYNC -> SQLite -> publish)

    func append(slot: RenderedSlot) {
        writerQueue.async { [self] in
            _ = appendBatchLocked([slot])
        }
    }

    @discardableResult
    func appendBatchSync(_ slots: [RenderedSlot]) -> Int {
        guard !slots.isEmpty else { return 0 }
        return writerQueue.sync { [self] in
            appendBatchLocked(slots)
        }
    }

    func appendBatch(_ slots: [RenderedSlot]) {
        guard !slots.isEmpty else { return }
        writerQueue.async { [self] in
            _ = appendBatchLocked(slots)
        }
    }

    /// Compacts dead slots (revisions / overwritten keys) into fresh chunk files when dead ratio > 30%.
    @discardableResult
    func compactIfNeededSync(minDeadSlots: Int = 512, minDeadRatio: Double = 0.30) -> Bool {
        writerQueue.sync { [self] in
            compactIfNeededLocked(minDeadSlots: minDeadSlots, minDeadRatio: minDeadRatio)
        }
    }

    /// Generation-safe cache clear: bumps generation, clears active index, and unlinks old chunk files
    /// without truncating so any live `CGImage` retains its `MappedChunk` safely until released.
    func clearAllSync() {
        writerQueue.sync { [self] in
            clearAllLocked()
        }
    }
}
