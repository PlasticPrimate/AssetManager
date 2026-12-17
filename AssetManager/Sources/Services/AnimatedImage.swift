import AppKit
import Foundation
import ImageIO
import Observation

/// Animated GIF / WebP / APNG support: frame-count probing, per-frame timing, an off-main frame decoder
/// with a memory cap, and a looping playback clock. Used by the grid's hover-to-play (one card at a time,
/// `AnimatedHoverController`) and the Lightbox (`AnimatedLayerPlayer`).
enum AnimatedImage {
    /// Extensions whose files may hold more than one frame. Static files of these types behave like any picture.
    static let candidateExtensions: Set<String> = ["gif", "webp", "png", "apng"]
    /// Formats re-probed once for animation on upgrade (catalogs from before animation support have no frame count).
    /// PNG is left out on purpose: re-reading every PNG on a NAS is costly and APNG is rare; new or
    /// changed PNGs are probed at scan time and the Lightbox probes lazily on open.
    static let reprobeExtensions: Set<String> = ["gif", "webp"]

    /// Browser clamp: delays under 20 ms (including 0) play at 100 ms, like Safari, Chrome and Firefox,
    /// so "as fast as possible" GIFs don't spin the CPU and play at the speed people expect.
    nonisolated static func clampedDelay(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw >= 0.0195 else { return 0.1 }
        return raw
    }

    struct Info: Sendable, Equatable {
        let frameCount: Int
        /// Per-frame display time in seconds, already clamped.
        let delays: [Double]
        let pixelWidth: Int
        let pixelHeight: Int
        var totalDuration: Double { delays.reduce(0, +) }
        var isAnimated: Bool { frameCount > 1 }
    }

    /// Frame count, per-frame delays and size. `nil` if the file can't be read. Never decodes pixels.
    nonisolated static func probe(url: URL) -> Info? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts) else { return nil }
        return probe(source: src)
    }

    nonisolated static func probe(source src: CGImageSource) -> Info? {
        let count = CGImageSourceGetCount(src)
        guard count > 0,
              let props0 = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = props0[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props0[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard count > 1 else {
            return Info(frameCount: 1, delays: [0], pixelWidth: w, pixelHeight: h)
        }
        var delays: [Double] = []
        delays.reserveCapacity(count)
        for i in 0..<count {
            let props = i == 0 ? props0 : (CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] ?? [:])
            delays.append(clampedDelay(rawDelay(props)))
        }
        return Info(frameCount: count, delays: delays, pixelWidth: w, pixelHeight: h)
    }

    /// The file's own delay for one frame (unclamped value preferred, as browsers read it).
    nonisolated private static func rawDelay(_ props: [CFString: Any]) -> Double? {
        let groups: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime)
        ]
        for (dictKey, unclamped, clamped) in groups {
            guard let dict = props[dictKey] as? [CFString: Any] else { continue }
            if let v = (dict[unclamped] as? NSNumber)?.doubleValue, v > 0 { return v }
            if let v = (dict[clamped] as? NSNumber)?.doubleValue { return v }
        }
        return nil
    }

    /// Long-side pixel size that lets a picture fill a card (aspect-fill) sharply on a `scale`x screen,
    /// never larger than the picture itself.
    nonisolated static func fillPixelSize(card: CGSize, imagePixels: CGSize, scale: CGFloat) -> Int {
        let iw = max(1, imagePixels.width), ih = max(1, imagePixels.height)
        guard card.width > 0, card.height > 0 else { return Int(max(iw, ih)) }
        let fill = max(card.width / iw, card.height / ih) * max(1, scale)
        let side = (max(iw, ih) * min(1, fill)).rounded(.up)
        return max(16, Int(side))
    }
}

/// Decodes frames off the main thread, downsampled to `maxPixelSize`. Frames are kept in RAM until
/// `memoryCapBytes` is reached; after that the rest are decoded on demand each loop (streamed), so a
/// huge or long animation never holds more than the cap.
final class AnimatedFrameDecoder: @unchecked Sendable {
    let url: URL
    let maxPixelSize: Int
    let memoryCapBytes: Int
    private let lock = NSLock()
    private var source: CGImageSource?
    private var cache: [Int: CGImage] = [:]
    private var cachedBytesValue = 0
    private var streamingValue = false

    init(url: URL, maxPixelSize: Int, memoryCapBytes: Int) {
        self.url = url
        self.maxPixelSize = max(16, maxPixelSize)
        self.memoryCapBytes = max(0, memoryCapBytes)
    }

    var cachedBytes: Int { lock.lock(); defer { lock.unlock() }; return cachedBytesValue }
    var cachedFrameCount: Int { lock.lock(); defer { lock.unlock() }; return cache.count }
    /// True once a frame didn't fit under the cap and frames started streaming.
    var isStreaming: Bool { lock.lock(); defer { lock.unlock() }; return streamingValue }

    /// Call from a background thread. Returns the (composited, downsampled) frame.
    func frame(at index: Int) -> CGImage? {
        lock.lock()
        if let hit = cache[index] { lock.unlock(); return hit }
        if source == nil {
            source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        let src = source
        lock.unlock()
        guard let src, index >= 0, index < CGImageSourceGetCount(src) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, index, opts as CFDictionary) else { return nil }
        let bytes = image.bytesPerRow * image.height
        lock.lock()
        if cache[index] == nil {
            if cachedBytesValue + bytes <= memoryCapBytes {
                cache[index] = image
                cachedBytesValue += bytes
            } else {
                streamingValue = true
            }
        }
        lock.unlock()
        return image
    }
}

/// Loops an animation at its own per-frame timing on a background task and hands each frame to
/// `onFrame` on the main actor. Cancelling (`stop`) ends it at once.
@MainActor
final class AnimatedPlaybackClock {
    private var task: Task<Void, Never>?
    private(set) var isRunning = false

    func start(
        url: URL,
        maxPixelSize: @escaping @Sendable (AnimatedImage.Info) -> Int,
        memoryCapBytes: Int,
        onFrame: @escaping @MainActor @Sendable (CGImage) -> Void,
        onStatic: (@MainActor @Sendable () -> Void)? = nil
    ) {
        stop()
        isRunning = true
        task = Task.detached(priority: .userInitiated) {
            guard let info = AnimatedImage.probe(url: url), info.isAnimated, !Task.isCancelled else {
                await MainActor.run { onStatic?() }
                return
            }
            let decoder = AnimatedFrameDecoder(
                url: url, maxPixelSize: maxPixelSize(info), memoryCapBytes: memoryCapBytes
            )
            var index = 0
            var deadline = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                guard let decoded = decoder.frame(at: index) else { return }
                if Task.isCancelled { return }
                let boxed = SendableCGImage(cgImage: decoded)
                await MainActor.run { if !Task.isCancelled { onFrame(boxed.cgImage) } }
                deadline += info.delays[index]
                let now = ProcessInfo.processInfo.systemUptime
                // Fell far behind (slow streaming decode, app nap): resync instead of racing to catch up.
                if deadline < now - 0.25 { deadline = now }
                let wait = deadline - now
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                }
                index = (index + 1) % info.frameCount
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        isRunning = false
    }
}

/// Grid hover-to-play. Only ONE card ever plays: the hovered one, after a short hover delay (so sweeping
/// across the grid never starts decodes), never while scrolling, and never with Reduce Motion on. Leaving
/// the card, scrolling, or hovering another card stops it and the card shows its still thumbnail again.
/// Only `GridAnimatedFrameView` watches `frame`, so playback never rebuilds `GridContent`.
@MainActor
@Observable
final class AnimatedHoverController {
    static let shared = AnimatedHoverController()

    /// Hover time before a card starts playing.
    nonisolated static let hoverDelay: Double = 0.2
    /// RAM for one hovered card's frames; past it frames stream.
    nonisolated static let gridMemoryCapBytes = 48 * 1024 * 1024

    private(set) var playingID: String?
    private(set) var frame: CGImage?

    @ObservationIgnored private var pendingID: String?
    /// The card under the pointer, kept so playback can resume once a scroll settles.
    @ObservationIgnored private var hoverTarget: Target?
    @ObservationIgnored private var pendingTask: Task<Void, Never>?
    @ObservationIgnored private let clock = AnimatedPlaybackClock()
    @ObservationIgnored var isScrolling: @MainActor () -> Bool = { false }
    @ObservationIgnored var reduceMotion: @MainActor () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    @ObservationIgnored var hoverDelaySeconds: Double = AnimatedHoverController.hoverDelay

    struct Target: Equatable, Sendable {
        let id: String
        let url: URL
        let pixelSize: Int
    }

    /// The hovered card changed (nil: pointer left, or hover chrome is hidden).
    func hoverChanged(to target: Target?) {
        hoverTarget = target
        if let target, target.id == playingID || target.id == pendingID { return }
        cancelPending()
        stop()
        guard let target else { return }
        arm(target)
    }

    /// Starts `target` after the hover delay, once the grid is not scrolling.
    private func arm(_ target: Target) {
        guard !reduceMotion() else { return }
        pendingID = target.id
        let delay = hoverDelaySeconds
        pendingTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            while let self, !Task.isCancelled, self.isScrolling() {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            guard let self, !Task.isCancelled, self.pendingID == target.id else { return }
            self.pendingID = nil
            self.pendingTask = nil
            self.play(target)
        }
    }

    /// Starts playing `target` right away, stopping whatever else plays.
    func play(_ target: Target) {
        stop()
        playingID = target.id
        let id = target.id
        clock.start(
            url: target.url,
            maxPixelSize: { _ in target.pixelSize },
            memoryCapBytes: Self.gridMemoryCapBytes,
            onFrame: { [weak self] image in
                guard let self, self.playingID == id else { return }
                self.frame = image
            },
            onStatic: { [weak self] in
                guard let self, self.playingID == id else { return }
                self.stop()
            }
        )
    }

    /// The grid scrolled: stop at once (cheap no-op when nothing plays). A pending start is kept, since it
    /// already waits for scrolling to end; a stopped card re-arms so the card under the pointer plays again
    /// when the scroll settles (cancelling here left it stopped until the pointer moved to another card).
    func noteScroll() {
        guard playingID != nil else { return }
        stop()
        if let hoverTarget { arm(hoverTarget) }
    }

    func stop() {
        clock.stop()
        if playingID != nil { playingID = nil }
        if frame != nil { frame = nil }
    }

    var isPlaying: Bool { playingID != nil && clock.isRunning }

    private func cancelPending() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingID = nil
    }
}

/// Lightbox playback: swaps the viewer image layer's contents frame by frame at full viewer quality
/// (≤ 3,200 px like the viewer copy), so zoom, pan and rotation keep working. Restores the still when
/// stopped (Lightbox closed, another picture, crop).
@MainActor
final class AnimatedLayerPlayer {
    nonisolated static let memoryCapBytes = 192 * 1024 * 1024
    nonisolated static let maxPixelSize = 3_200

    private let clock = AnimatedPlaybackClock()
    private(set) var url: URL?
    private weak var imageView: ClickableImageView?

    func configure(url newURL: URL?, imageView: ClickableImageView) {
        self.imageView = imageView
        guard newURL != url else { return }
        stop()
        url = newURL
        guard let newURL else { return }
        clock.start(
            url: newURL,
            maxPixelSize: { info in min(Self.maxPixelSize, max(info.pixelWidth, info.pixelHeight)) },
            memoryCapBytes: Self.memoryCapBytes,
            onFrame: { [weak self] image in
                guard let self, self.url == newURL, let view = self.imageView else { return }
                view.showAnimationFrame(image)
            }
        )
    }

    func stop() {
        clock.stop()
        if url != nil { imageView?.showAnimationFrame(nil) }
        url = nil
    }
}
