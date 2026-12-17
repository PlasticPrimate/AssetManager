import AppKit
import Foundation
import ImageIO
import Observation

/// Animated GIF / WebP / APNG support: frame-count probing, per-frame timing, an off-main sequential
/// lookahead frame decoder with a rolling ring-buffer memory cap, and a looping playback clock.
/// Used by the grid's hover-to-play (one card at a time, `AnimatedHoverController`) and the Lightbox
/// (`AnimatedLayerPlayer`).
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

    struct OpenedSource: @unchecked Sendable {
        let info: Info
        let source: CGImageSource
        let isInMemory: Bool
    }

    /// Frame count, per-frame delays and size. `nil` if the file can't be read. Never decodes pixels.
    nonisolated static func probe(url: URL) -> Info? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts) else { return nil }
        return probe(source: src)
    }

    /// Probes headers first without reading static PNGs into memory; for confirmed multi-frame
    /// animations <= `maxSourceBytes`, loads immutable bytes once into RAM so playback and looping
    /// never stall on repeated NAS/disk reads. Returns the single shared `CGImageSource` for decoding.
    nonisolated static func openSource(url: URL, maxSourceBytes: Int) -> OpenedSource? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let urlSource = CGImageSourceCreateWithURL(url as CFURL, opts),
              let info = probe(source: urlSource) else { return nil }
        guard info.isAnimated else {
            return OpenedSource(info: info, source: urlSource, isInMemory: false)
        }
        if maxSourceBytes > 0,
           let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > 0, size <= maxSourceBytes,
           let data = try? Data(contentsOf: url),
           let memSource = CGImageSourceCreateWithData(data as CFData, opts) {
            return OpenedSource(info: info, source: memSource, isInMemory: true)
        }
        return OpenedSource(info: info, source: urlSource, isInMemory: false)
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

/// Decodes animation frames strictly sequentially off the main thread, downsampled to `maxPixelSize`.
/// - When the full animation fits inside `memoryCapBytes`, every decoded frame is retained in RAM so
///   loop 2+ requires zero re-decoding.
/// - When the animation exceeds `memoryCapBytes`, switches seamlessly to a rolling cyclic ring buffer
///   around `playheadIndex` (evicting frames farthest in the future behind the playhead instead of
///   freezing a prefix and stalling on the uncached tail across loop boundaries).
final class AnimatedFrameDecoder: @unchecked Sendable {
    nonisolated static let defaultLookaheadCount = 6

    let url: URL
    let maxPixelSize: Int
    let memoryCapBytes: Int
    let isInMemorySource: Bool

    /// Lock ordering invariant: `sourceLock` may acquire `stateLock`, NEVER the reverse.
    private let sourceLock = NSLock()
    private let stateLock = NSLock()
    private var source: CGImageSource?
    private var frameCountValue: Int = 0
    private var cache: [Int: (image: CGImage, bytes: Int)] = [:]
    private var cachedBytesValue = 0
    private var streamingValue = false
    private var playheadIndex = 0
    private var playheadVersion: UInt64 = 0
    private var cancelled = false

    private var producerWakeContinuation: CheckedContinuation<Void, Never>?

    init(
        url: URL,
        maxPixelSize: Int,
        memoryCapBytes: Int,
        source: CGImageSource? = nil,
        frameCount: Int? = nil,
        isInMemorySource: Bool = false
    ) {
        self.url = url
        self.maxPixelSize = max(16, maxPixelSize)
        self.memoryCapBytes = max(0, memoryCapBytes)
        self.source = source
        self.frameCountValue = max(0, frameCount ?? (source.map(CGImageSourceGetCount) ?? 0))
        self.isInMemorySource = isInMemorySource
    }

    var cachedBytes: Int { stateLock.lock(); defer { stateLock.unlock() }; return cachedBytesValue }
    var cachedFrameCount: Int { stateLock.lock(); defer { stateLock.unlock() }; return cache.count }
    /// True once a frame didn't fit under the cap and rolling ring-buffer eviction started.
    var isStreaming: Bool { stateLock.lock(); defer { stateLock.unlock() }; return streamingValue }

    func isFrameCached(_ index: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cache[index] != nil
    }

    func advancePlayhead(to index: Int) {
        let wakeup: CheckedContinuation<Void, Never>?
        stateLock.lock()
        playheadIndex = max(0, index)
        playheadVersion &+= 1
        wakeup = producerWakeContinuation
        producerWakeContinuation = nil
        stateLock.unlock()
        wakeup?.resume()
    }

    func cancel() {
        let wakeup: CheckedContinuation<Void, Never>?
        stateLock.lock()
        cancelled = true
        wakeup = producerWakeContinuation
        producerWakeContinuation = nil
        stateLock.unlock()
        wakeup?.resume()
    }

    /// Call from a background thread. Returns the (composited, downsampled) frame, hitting RAM in 0ms
    /// when pre-decoded by the sequential lookahead producer or decoding sequentially on demand.
    func frame(at index: Int) -> CGImage? {
        stateLock.lock()
        if let hit = cache[index] {
            stateLock.unlock()
            return hit.image
        }
        stateLock.unlock()
        return decodeAndStore(at: index, protectPlayhead: true)
    }

    /// Single sequential lookahead loop that stays up to `lookaheadCount` frames ahead of `playheadIndex`
    /// while the playback clock sleeps between frames. Exits cleanly once the entire animation fits in RAM
    /// or when cancelled.
    func runSequentialLookahead(lookaheadCount: Int = AnimatedFrameDecoder.defaultLookaheadCount) async {
        while !Task.isCancelled {
            let nextAction = nextLookaheadIndex(lookaheadCount: lookaheadCount)
            switch nextAction {
            case .done:
                return
            case .decode(let idx):
                _ = autoreleasepool {
                    decodeAndStore(at: idx, protectPlayhead: true)
                }
                await Task.yield()
            case .wait(let observedVersion):
                await waitForPlayheadAdvance(since: observedVersion)
            }
        }
    }

    private enum LookaheadAction {
        case decode(Int)
        case wait(UInt64)
        case done
    }

    private func nextLookaheadIndex(lookaheadCount: Int) -> LookaheadAction {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !cancelled, frameCountValue > 1 else { return .done }
        let count = frameCountValue

        // Entire animation is already cached in RAM -> zero further work on all subsequent loops!
        if cache.count >= count {
            return .done
        }

        // Estimate how many frames can safely coexist in the ring buffer (keeping at least 1 slot for playhead).
        let avgFrameBytes = cache.isEmpty ? 0 : max(1, cachedBytesValue / cache.count)
        let wholeAnimationFits = !streamingValue && avgFrameBytes > 0 && (avgFrameBytes * count <= memoryCapBytes)
        let maxRingSlots: Int = {
            if memoryCapBytes <= 0 { return 0 }
            if wholeAnimationFits { return count }
            if avgFrameBytes <= 0 { return min(lookaheadCount, count - 1) }
            let capacity = memoryCapBytes / avgFrameBytes
            if capacity <= 1 { return 0 }
            return min(lookaheadCount, min(count - 1, capacity - 1))
        }()
        guard maxRingSlots >= 1 else { return .wait(playheadVersion) }

        // Keep frames strictly in forward sequential cyclic order ahead of `playheadIndex`
        // (and when the entire animation fits under `memoryCapBytes`, warm all frames cleanly then exit).
        if wholeAnimationFits {
            for step in 0..<count {
                let idx = (playheadIndex + step) % count
                if cache[idx] == nil {
                    return .decode(idx)
                }
            }
            return .done
        }
        for step in 1...maxRingSlots {
            let idx = (playheadIndex + step) % count
            if cache[idx] == nil {
                return .decode(idx)
            }
        }
        return .wait(playheadVersion)
    }

    private func waitForPlayheadAdvance(since observedVersion: UInt64) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                stateLock.lock()
                if cancelled || playheadVersion != observedVersion || Task.isCancelled {
                    stateLock.unlock()
                    cont.resume()
                    return
                }
                producerWakeContinuation = cont
                stateLock.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func decodeAndStore(at index: Int, protectPlayhead: Bool) -> CGImage? {
        sourceLock.lock()
        defer { sourceLock.unlock() }

        // Re-check cache after acquiring sourceLock (in case lookahead/consumer raced for the same index).
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            return nil
        }
        if let hit = cache[index] {
            stateLock.unlock()
            return hit.image
        }
        stateLock.unlock()

        if source == nil {
            source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            if let src = source {
                let cnt = CGImageSourceGetCount(src)
                stateLock.lock()
                frameCountValue = cnt
                stateLock.unlock()
            }
        }
        guard let src = source else { return nil }
        let count = CGImageSourceGetCount(src)
        guard index >= 0, index < count else { return nil }

        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, index, opts as CFDictionary) else { return nil }
        let bytes = image.bytesPerRow * image.height

        stateLock.lock()
        if frameCountValue == 0 { frameCountValue = count }
        if cache[index] == nil {
            if cachedBytesValue + bytes <= memoryCapBytes {
                cache[index] = (image, bytes)
                cachedBytesValue += bytes
            } else {
                streamingValue = true
                // Rolling cyclic ring-buffer eviction: free frames behind the playhead (largest
                // cyclic forward distance from `playheadIndex`) so upcoming frames stay hot across loops.
                let head = playheadIndex
                if bytes <= memoryCapBytes {
                    while cachedBytesValue + bytes > memoryCapBytes {
                        guard let victim = farthestCyclicKeyLocked(from: head, count: count, excluding: index, protectPlayhead: protectPlayhead),
                              let removed = cache.removeValue(forKey: victim) else { break }
                        cachedBytesValue = max(0, cachedBytesValue - removed.bytes)
                    }
                    if cachedBytesValue + bytes <= memoryCapBytes {
                        cache[index] = (image, bytes)
                        cachedBytesValue += bytes
                    }
                }
            }
        }
        stateLock.unlock()
        return image
    }

    private func farthestCyclicKeyLocked(from head: Int, count: Int, excluding target: Int, protectPlayhead: Bool) -> Int? {
        guard count > 0 else { return nil }
        var bestKey: Int?
        var bestAhead = -1
        for key in cache.keys {
            if key == target { continue }
            if protectPlayhead && key == head { continue }
            // Frames just displayed behind `head` have ahead distance near `count - 1` (evicted first);
            // upcoming frames `(head + 1)...(head + 6)` have tiny ahead distances (kept hot!).
            let ahead = ((key - head) % count + count) % count
            if ahead > bestAhead {
                bestAhead = ahead
                bestKey = key
            }
        }
        return bestKey
    }
}

/// Loops an animation at its own per-frame timing on a background task paired with a single sequential
/// lookahead producer, handing each frame to `onFrame` on the main actor with generation gating.
/// Cancelling (`stop`) ends both producer and consumer immediately.
@MainActor
final class AnimatedPlaybackClock {
    private var task: Task<Void, Never>?
    private var producerTask: Task<Void, Never>?
    private var activeDecoder: AnimatedFrameDecoder?
    private var generation: UInt64 = 0
    private(set) var isRunning = false

    func start(
        url: URL,
        maxPixelSize: @escaping @Sendable (AnimatedImage.Info) -> Int,
        memoryCapBytes: Int,
        maxSourceBytes: Int = 0,
        onFrame: @escaping @MainActor @Sendable (CGImage) -> Void,
        onStatic: (@MainActor @Sendable () -> Void)? = nil
    ) {
        stop()
        generation &+= 1
        let expectedGen = generation
        isRunning = true
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let weakClock = WeakAnimatedClockBox(value: self)
            guard let opened = AnimatedImage.openSource(url: url, maxSourceBytes: maxSourceBytes),
                  opened.info.isAnimated,
                  !Task.isCancelled else {
                await MainActor.run {
                    guard let clock = weakClock.value, clock.generation == expectedGen else { return }
                    onStatic?()
                }
                return
            }
            let info = opened.info
            let decoder = AnimatedFrameDecoder(
                url: url,
                maxPixelSize: maxPixelSize(info),
                memoryCapBytes: memoryCapBytes,
                source: opened.source,
                frameCount: info.frameCount,
                isInMemorySource: opened.isInMemory
            )
            let producer = Task.detached(priority: .userInitiated) {
                await decoder.runSequentialLookahead()
            }
            let attached: Bool = await MainActor.run {
                guard let clock = weakClock.value, clock.generation == expectedGen else { return false }
                clock.activeDecoder = decoder
                clock.producerTask = producer
                return true
            }
            guard attached else {
                decoder.cancel()
                producer.cancel()
                return
            }
            defer {
                decoder.cancel()
                producer.cancel()
            }

            var index = 0
            var deadline = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                guard let decoded = decoder.frame(at: index) else { return }
                if Task.isCancelled { return }
                decoder.advancePlayhead(to: index)
                let boxed = SendableCGImage(cgImage: decoded)
                let delivered: Bool = await MainActor.run {
                    guard let clock = weakClock.value, clock.generation == expectedGen, !Task.isCancelled else { return false }
                    onFrame(boxed.cgImage)
                    return true
                }
                guard delivered else { return }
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

    private struct WeakAnimatedClockBox: @unchecked Sendable {
        weak var value: AnimatedPlaybackClock?
    }

    func stop() {
        generation &+= 1
        activeDecoder?.cancel()
        activeDecoder = nil
        producerTask?.cancel()
        producerTask = nil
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
    /// RAM for one hovered card's frames; past it frames roll in a cyclic ring buffer.
    nonisolated static let gridMemoryCapBytes = 48 * 1024 * 1024
    /// Optional source-bytes RAM cap for grid hover (keeps NAS hover smooth without loading giant files).
    nonisolated static let gridSourceByteCap = 24 * 1024 * 1024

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
            maxSourceBytes: Self.gridSourceByteCap,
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
    nonisolated static let lightboxSourceByteCap = 64 * 1024 * 1024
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
            maxSourceBytes: Self.lightboxSourceByteCap,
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
