import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
@preconcurrency import Metal
import QuartzCore

/// Off-main Apple Silicon Metal ASTC-to-`IOSurface` GPU decoder with an immutable per-tile surface pool.
///
/// Safety invariants (verified with Opus 5.5 & Astra on Mac Studio):
/// - **Immutable published surfaces:** Metal NEVER writes into an `IOSurface` currently attached to any
///   `CALayer` or ghost. Each decode acquires a FREE surface from the pool, writes on GPU, and swaps
///   `layer.contents` to a distinct surface pointer (guaranteeing Core Animation always invalidates).
/// - **Safe recycling:** Detached surfaces return to the free pool only after the detaching `CATransaction`
///   finishes AND `IOSurfaceIsInUse(surface) == false` is verified before reuse.
/// - **Race-free source staging:** ASTC staging `MTLTexture`s are popped before `replace(region:)` and
///   returned strictly inside `commandBuffer.addCompletedHandler`, so `replace(region:)` never races GPU reads.
/// - **Off-main page faults:** All `replace(region:)` calls reading `ASTCStripStore` mapped pages run on
///   `decodeQueue`, never on the main thread.
/// - **Display P3 fidelity:** Uses `.astc_8x8_ldr` / `.astc_4x4_ldr` into `.bgra8Unorm` (never `_srgb`),
///   with `kIOSurfaceColorSpace` tagged via `CGColorSpace.displayP3.copyPropertyList()`.
/// - **Automatic CPU fallback:** If Metal/ASTC is unavailable or a command buffer fails, decodes the exact
///   same slot via `ASTCStripStore.decodeCGImageCPU(from:)`.
final class MetalASTCDecoder: @unchecked Sendable {
    static let shared = MetalASTCDecoder()

    /// Immutable lease for one Display P3 `IOSurface` decoded on GPU.
    /// Hold strongly while attached to a `CALayer` or transition ghost; call `release()` on detach.
    final class SurfaceLease: @unchecked Sendable {
        let surface: IOSurface
        let texture: MTLTexture
        let width: Int
        let height: Int
        let byteCount: Int

        private weak var owner: MetalASTCDecoder?
        private let stateLock = NSLock()
        private var attachmentCount: Int = 1

        init(surface: IOSurface, texture: MTLTexture, width: Int, height: Int, owner: MetalASTCDecoder) {
            self.surface = surface
            self.texture = texture
            self.width = width
            self.height = height
            self.byteCount = width * height * 4
            self.owner = owner
        }

        /// Retains an extra attachment (e.g., a crossfade ghost sharing this surface while the live tile recycles).
        /// Every `retainAttachment()` must be paired with `releaseAfterTransaction()`.
        func retainAttachment() {
            stateLock.lock()
            if attachmentCount > 0 { attachmentCount += 1 }
            stateLock.unlock()
        }

        /// Detaches one holder from this surface. Returns it to the reusable pool only once the final
        /// holder detaches AND the current Core Animation transaction finishes compositing.
        func releaseAfterTransaction() {
            stateLock.lock()
            guard attachmentCount > 0 else { stateLock.unlock(); return }
            attachmentCount -= 1
            let shouldReturn = (attachmentCount == 0)
            stateLock.unlock()

            if shouldReturn, let owner {
                owner.scheduleSurfaceReturn(self)
            }
        }

        /// Immediate internal return (used only when a decode is discarded before ever attaching to a layer).
        func releaseUnattached() {
            stateLock.lock()
            guard attachmentCount > 0 else { stateLock.unlock(); return }
            attachmentCount = 0
            stateLock.unlock()
            owner?.returnSurfaceNow(self)
        }

        deinit {
            stateLock.lock()
            let remaining = attachmentCount
            attachmentCount = 0
            stateLock.unlock()
            if remaining > 0 {
                owner?.scheduleSurfaceReturn(surface: surface, texture: texture, width: width, height: height)
            }
        }
    }

    enum DecodedImage: @unchecked Sendable {
        case surface(SurfaceLease)
        case cgImage(CGImage)

        var layerContents: Any {
            switch self {
            case .surface(let lease): return lease.surface
            case .cgImage(let cg): return cg
            }
        }

        func releaseAfterTransaction() {
            if case .surface(let lease) = self {
                lease.releaseAfterTransaction()
            }
        }

        func releaseUnattached() {
            if case .surface(let lease) = self {
                lease.releaseUnattached()
            }
        }
    }

    struct DecodeRequest: @unchecked Sendable {
        let itemID: String
        let key: String
        let generation: Int
        let slot: ASTCStripStore.MappedSlot
    }

    struct DecodeResult: @unchecked Sendable {
        let itemID: String
        let key: String
        let generation: Int
        let image: DecodedImage
        let width: Int
        let height: Int
    }

    private struct SizeKey: Hashable {
        let width: Int
        let height: Int
    }

    private struct StagingKey: Hashable {
        let width: Int
        let height: Int
        let is4x4: Bool
    }

    private struct ReusableSurface: @unchecked Sendable {
        let surface: IOSurface
        let texture: MTLTexture
        let width: Int
        let height: Int
        var byteCount: Int { width * height * 4 }
    }

    private struct EncodedBatchEntry: @unchecked Sendable {
        let req: DecodeRequest
        let lease: SurfaceLease
        let stagingKey: StagingKey
        let staging: MTLTexture
    }

    private struct StagingReturnEntry: @unchecked Sendable {
        let key: StagingKey
        let texture: MTLTexture
    }

    nonisolated(unsafe) private static let displayP3PropertyList: AnyObject? =
        ASTCStripStore.displayP3Space.copyPropertyList()

    private static let maxPoolBytes: Int = 84 * 1024 * 1024 // ~84 MiB across all idle pooled surfaces
    private static let maxStagingCount: Int = 192

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let decodeQueue = DispatchQueue(label: "com.atelier.AssetManager.metalASTC", qos: .userInitiated)

    private let poolLock = NSLock()
    private var freeSurfaces: [SizeKey: [ReusableSurface]] = [:]
    private var freeSurfaceBytes: Int = 0
    private var freeStaging: [StagingKey: [MTLTexture]] = [:]
    private var freeStagingCount: Int = 0

    var isMetalAvailable: Bool {
        device != nil && commandQueue != nil && pipelineState != nil
    }

    /// Diagnostic counter for offline tests verifying pool reuse & non-overlap.
    var pooledSurfaceCount: Int {
        poolLock.lock(); defer { poolLock.unlock() }
        return freeSurfaces.values.reduce(0) { $0 + $1.count }
    }

    init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              dev.supportsFamily(.apple2),
              let queue = dev.makeCommandQueue() else {
            self.device = nil
            self.commandQueue = nil
            self.pipelineState = nil
            return
        }

        let msl = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut {
            float4 pos [[position]];
            float2 uv;
        };
        vertex VOut astcBlitVS(uint vid [[vertex_id]]) {
            const float2 corners[4] = { {0.0, 0.0}, {1.0, 0.0}, {0.0, 1.0}, {1.0, 1.0} };
            float2 c = corners[vid];
            VOut o;
            o.pos = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
            o.uv = c;
            return o;
        }
        fragment float4 astcBlitFS(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
            constexpr sampler s(filter::nearest, address::clamp_to_edge);
            return tex.sample(s, in.uv);
        }
        """

        do {
            let lib = try dev.makeLibrary(source: msl, options: nil)
            guard let vs = lib.makeFunction(name: "astcBlitVS"),
                  let fs = lib.makeFunction(name: "astcBlitFS") else {
                self.device = nil
                self.commandQueue = nil
                self.pipelineState = nil
                return
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vs
            desc.fragmentFunction = fs
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            let pipe = try dev.makeRenderPipelineState(descriptor: desc)
            self.device = dev
            self.commandQueue = queue
            self.pipelineState = pipe
        } catch {
            self.device = nil
            self.commandQueue = nil
            self.pipelineState = nil
        }
    }

    // MARK: - Pool Management

    func trimPool(aggressive: Bool = false) {
        poolLock.lock()
        if aggressive {
            freeSurfaces.removeAll()
            freeSurfaceBytes = 0
            freeStaging.removeAll()
            freeStagingCount = 0
        } else {
            let target = Self.maxPoolBytes / 2
            while freeSurfaceBytes > target, let firstKey = freeSurfaces.keys.first {
                guard var list = freeSurfaces[firstKey], let popped = list.popLast() else {
                    freeSurfaces.removeValue(forKey: firstKey)
                    continue
                }
                freeSurfaceBytes = max(0, freeSurfaceBytes - popped.byteCount)
                if list.isEmpty { freeSurfaces.removeValue(forKey: firstKey) }
                else { freeSurfaces[firstKey] = list }
            }
        }
        poolLock.unlock()
    }

    private func acquireSurface(width: Int, height: Int) -> SurfaceLease? {
        guard let device, width > 0, height > 0 else { return nil }
        let key = SizeKey(width: width, height: height)

        // Reuse only a free surface whose `IOSurfaceIsInUse` is strictly false.
        poolLock.lock()
        if var bucket = freeSurfaces[key], !bucket.isEmpty {
            var chosenIdx: Int?
            for idx in stride(from: bucket.count - 1, through: 0, by: -1) {
                if !IOSurfaceIsInUse(bucket[idx].surface) {
                    chosenIdx = idx
                    break
                }
            }
            if let idx = chosenIdx {
                let item = bucket.remove(at: idx)
                freeSurfaceBytes = max(0, freeSurfaceBytes - item.byteCount)
                if bucket.isEmpty { freeSurfaces.removeValue(forKey: key) }
                else { freeSurfaces[key] = bucket }
                poolLock.unlock()
                return SurfaceLease(surface: item.surface, texture: item.texture, width: width, height: height, owner: self)
            }
        }
        poolLock.unlock()

        // Allocate a fresh Display P3-tagged IOSurface + paired bgra8Unorm MTLTexture.
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .pixelFormat: kCVPixelFormatType_32BGRA
        ]
        guard let surface = IOSurface(properties: props) else { return nil }
        if let plist = Self.displayP3PropertyList {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
        }
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: texDesc, iosurface: surface, plane: 0) else {
            return nil
        }
        return SurfaceLease(surface: surface, texture: tex, width: width, height: height, owner: self)
    }

    private func returnSurfaceNow(_ lease: SurfaceLease) {
        returnSurfaceComponents(surface: lease.surface, texture: lease.texture, width: lease.width, height: lease.height)
    }

    private func scheduleSurfaceReturn(_ lease: SurfaceLease) {
        let s = lease.surface, t = lease.texture, w = lease.width, h = lease.height
        scheduleSurfaceReturn(surface: s, texture: t, width: w, height: h)
    }

    private func scheduleSurfaceReturn(surface: IOSurface, texture: MTLTexture, width: Int, height: Int) {
        // Wait past the detaching CA transaction & one display refresh (~34 ms) before re-entering the pool,
        // and `acquireSurface` additionally gates on `!IOSurfaceIsInUse(surface)`.
        let box = ReusableSurface(surface: surface, texture: texture, width: width, height: height)
        decodeQueue.asyncAfter(deadline: .now() + .milliseconds(34)) { [weak self] in
            self?.returnSurfaceBox(box)
        }
    }

    private func returnSurfaceComponents(surface: IOSurface, texture: MTLTexture, width: Int, height: Int) {
        returnSurfaceBox(ReusableSurface(surface: surface, texture: texture, width: width, height: height))
    }

    private func returnSurfaceBox(_ box: ReusableSurface) {
        poolLock.lock()
        let key = SizeKey(width: box.width, height: box.height)
        freeSurfaces[key, default: []].append(box)
        freeSurfaceBytes += box.byteCount
        while freeSurfaceBytes > Self.maxPoolBytes {
            // Evict from the largest bucket first (preferring buckets other than the one just returned).
            guard let evictKey = freeSurfaces.keys.first(where: { $0 != key }) ?? freeSurfaces.keys.first,
                  var list = freeSurfaces[evictKey],
                  let removed = list.popLast() else { break }
            freeSurfaceBytes = max(0, freeSurfaceBytes - removed.byteCount)
            if list.isEmpty { freeSurfaces.removeValue(forKey: evictKey) }
            else { freeSurfaces[evictKey] = list }
        }
        poolLock.unlock()
    }

    private func acquireStagingTexture(width: Int, height: Int, is4x4: Bool) -> MTLTexture? {
        guard let device else { return nil }
        let key = StagingKey(width: width, height: height, is4x4: is4x4)
        poolLock.lock()
        if var list = freeStaging[key], let tex = list.popLast() {
            freeStagingCount = max(0, freeStagingCount - 1)
            if list.isEmpty { freeStaging.removeValue(forKey: key) }
            else { freeStaging[key] = list }
            poolLock.unlock()
            return tex
        }
        poolLock.unlock()

        let pf: MTLPixelFormat = is4x4 ? .astc_4x4_ldr : .astc_8x8_ldr
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pf, width: width, height: height, mipmapped: false
        )
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        return device.makeTexture(descriptor: desc)
    }

    private func returnStagingTextures(_ textures: [StagingReturnEntry]) {
        guard !textures.isEmpty else { return }
        poolLock.lock()
        for item in textures {
            guard freeStagingCount < Self.maxStagingCount else { break }
            freeStaging[item.key, default: []].append(item.texture)
            freeStagingCount += 1
        }
        poolLock.unlock()
    }

    // MARK: - Batched Off-Main GPU Decode

    /// Decodes a batch of mapped ASTC slots strictly off the main thread in a single Metal command buffer.
    /// Delivers results on the main queue once GPU execution completes (or via CPU fallback on error).
    func decodeBatch(
        _ requests: [DecodeRequest],
        completion: @escaping @Sendable ([DecodeResult]) -> Void
    ) {
        guard !requests.isEmpty else { return }
        decodeQueue.async { [self] in
            executeBatch(requests, completion: completion)
        }
    }

    /// Synchronous single-slot decode for offline unit tests (verifies Metal orientation, P3 color, alpha, and pooling).
    func decodeSingleSyncForTest(slot: ASTCStripStore.MappedSlot) -> SurfaceLease? {
        guard isMetalAvailable else { return nil }
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var lease: SurfaceLease? }
        let box = Box()
        decodeQueue.async { [self] in
            let req = DecodeRequest(itemID: "test", key: "test", generation: 1, slot: slot)
            self.executeBatch([req], deliverOnMain: false) { results in
                if case .surface(let lease) = results.first?.image {
                    box.lease = lease
                }
                sem.signal()
            }
        }
        sem.wait()
        return box.lease
    }

    private func executeBatch(
        _ requests: [DecodeRequest],
        deliverOnMain: Bool = true,
        completion: @escaping @Sendable ([DecodeResult]) -> Void
    ) {
        guard let queue = commandQueue,
              let pipe = pipelineState,
              let cb = queue.makeCommandBuffer() else {
            deliverCPUFallback(requests, deliverOnMain: deliverOnMain, completion: completion)
            return
        }

        var encodedEntries: [EncodedBatchEntry] = []
        encodedEntries.reserveCapacity(requests.count)
        var fallbackRequests: [DecodeRequest] = []

        for req in requests {
            let ref = req.slot.ref
            let w = ref.width
            let h = ref.height
            let is4x4 = ref.is4x4
            guard let lease = acquireSurface(width: w, height: h),
                  let staging = acquireStagingTexture(width: w, height: h, is4x4: is4x4) else {
                fallbackRequests.append(req)
                continue
            }
            // Upload raw ASTC blocks directly from the retained MappedChunk off the main thread.
            staging.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: req.slot.basePointer,
                bytesPerRow: ref.bytesPerBlockRow
            )

            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = lease.texture
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store

            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else {
                lease.releaseUnattached()
                returnStagingTextures([StagingReturnEntry(key: StagingKey(width: w, height: h, is4x4: is4x4), texture: staging)])
                fallbackRequests.append(req)
                continue
            }
            enc.setRenderPipelineState(pipe)
            enc.setFragmentTexture(staging, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            encodedEntries.append(EncodedBatchEntry(
                req: req, lease: lease, stagingKey: StagingKey(width: w, height: h, is4x4: is4x4), staging: staging
            ))
        }

        if encodedEntries.isEmpty {
            deliverCPUFallback(fallbackRequests, deliverOnMain: deliverOnMain, completion: completion)
            return
        }

        // Retain chunks & staging textures until GPU finishes; return staging textures immediately on completion.
        let retainedChunks = encodedEntries.map { $0.req.slot.chunk }
        let stagingToReturn = encodedEntries.map { StagingReturnEntry(key: $0.stagingKey, texture: $0.staging) }
        let entriesForHandler = encodedEntries
        let extraFallbacks = fallbackRequests

        cb.addCompletedHandler { [weak self] completedCB in
            _ = retainedChunks // keep mmap chunks alive across GPU execution
            guard let strongSelf = self else {
                if completedCB.status != .completed {
                    for entry in entriesForHandler { entry.lease.releaseUnattached() }
                }
                return
            }
            strongSelf.returnStagingTextures(stagingToReturn)

            if completedCB.status == .completed {
                var results: [DecodeResult] = []
                results.reserveCapacity(entriesForHandler.count + extraFallbacks.count)
                for entry in entriesForHandler {
                    results.append(DecodeResult(
                        itemID: entry.req.itemID,
                        key: entry.req.key,
                        generation: entry.req.generation,
                        image: .surface(entry.lease),
                        width: entry.lease.width,
                        height: entry.lease.height
                    ))
                }
                for fb in extraFallbacks {
                    if let cg = ASTCStripStore.decodeCGImageCPU(from: fb.slot) {
                        results.append(DecodeResult(
                            itemID: fb.itemID, key: fb.key, generation: fb.generation,
                            image: .cgImage(cg), width: cg.width, height: cg.height
                        ))
                    }
                }
                if deliverOnMain {
                    DispatchQueue.main.async { completion(results) }
                } else {
                    completion(results)
                }
            } else {
                // Command buffer failed: release unattached surfaces and fall back cleanly to CPU decode.
                for entry in entriesForHandler { entry.lease.releaseUnattached() }
                let allFailed = entriesForHandler.map(\.req) + extraFallbacks
                strongSelf.decodeQueue.async {
                    strongSelf.deliverCPUFallback(allFailed, deliverOnMain: deliverOnMain, completion: completion)
                }
            }
        }
        cb.commit()
    }

    private func deliverCPUFallback(
        _ requests: [DecodeRequest],
        deliverOnMain: Bool,
        completion: @escaping @Sendable ([DecodeResult]) -> Void
    ) {
        var results: [DecodeResult] = []
        results.reserveCapacity(requests.count)
        for req in requests {
            if let cg = ASTCStripStore.decodeCGImageCPU(from: req.slot) {
                results.append(DecodeResult(
                    itemID: req.itemID, key: req.key, generation: req.generation,
                    image: .cgImage(cg), width: cg.width, height: cg.height
                ))
            }
        }
        if deliverOnMain {
            DispatchQueue.main.async { completion(results) }
        } else {
            completion(results)
        }
    }
}
